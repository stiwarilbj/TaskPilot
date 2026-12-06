import AppKit
import Darwin
import Foundation
import CryptoKit
import Network
import OSLog

struct OpenClawProbe: Equatable, Sendable {
    let executableURL: URL?
    let version: String
    let configured: Bool
    let detail: String

    var installed: Bool { executableURL != nil }
}

enum OpenClawAutomatedSetupEvent: Equatable {
    case progress(Double, String)
    case installed(String)
    case completed(String)
    case failed(String)
}

/// Stable ordering for independent, read-only checks that make up one local
/// readiness decision. Ordering is used only when choosing the explanation;
/// the probes themselves run concurrently.
enum LocalReadinessProbe: Int, CaseIterable, Hashable {
    case descriptor
    case privateDirectories
    case authenticatedGateway
}

enum LocalReadinessProbeOutcome: Equatable {
    case passed
    case failed(String)
    case timedOut
}

struct LocalReadinessSnapshot: Equatable {
    let outcomes: [LocalReadinessProbe: LocalReadinessProbeOutcome]
    let exceededDeadline: Bool

    var isReady: Bool {
        LocalReadinessProbe.allCases.allSatisfy { outcomes[$0] == .passed }
    }

    var failures: [(probe: LocalReadinessProbe, outcome: LocalReadinessProbeOutcome)] {
        Array(LocalReadinessProbe.allCases.lazy.compactMap { kind -> (LocalReadinessProbe, LocalReadinessProbeOutcome)? in
            guard let outcome = outcomes[kind], outcome != .passed else { return nil }
            return (kind, outcome)
        })
    }
}

/// A process-scoped epoch for authenticated Gateway connectivity. The UUID
/// prevents a prior app process's numeric epoch from being mistaken for this
/// process's path state; duplicate path notifications do not advance it.
struct NetworkPathEpochTracker {
    struct PathState: Equatable {
        let available: Bool
        let interfaces: [String]

        init(available: Bool, interfaces: [String]) {
            self.available = available
            self.interfaces = Array(Set(interfaces)).sorted()
        }
    }

    private let sessionID: String
    private(set) var revision: UInt64 = 0
    private var previous: PathState?

    init(sessionID: String = UUID().uuidString.lowercased()) {
        self.sessionID = sessionID
    }

    var token: String { "\(sessionID):\(revision)" }

    @discardableResult
    mutating func observe(_ state: PathState) -> String? {
        guard previous != state else { return nil }
        previous = state
        if revision < UInt64.max { revision += 1 }
        return token
    }

    static func isValidToken(_ value: Any?) -> Bool {
        guard let token = value as? String, token.utf8.count <= 57,
              let separator = token.firstIndex(of: ":"),
              UUID(uuidString: String(token[..<separator])) != nil,
              UInt64(token[token.index(after: separator)...]) != nil else { return false }
        return true
    }
}

/// Runs a fixed set of local read-only checks on utility workers. All workers
/// share one monotonic deadline. Late results are ignored, and the caller can
/// cancel cancellable checks (the authenticated health subprocess) once that
/// deadline expires.
enum LocalReadinessProbeCoordinator {
    typealias Probe = (_ remainingSeconds: TimeInterval) -> LocalReadinessProbeOutcome

    static func run(timeout: TimeInterval,
                    probes: [LocalReadinessProbe: Probe],
                    onDeadline: () -> Void = {}) -> LocalReadinessSnapshot {
        let limit = max(0, timeout)
        let deadline = DispatchTime.now() + limit
        let lock = NSLock()
        var outcomes: [LocalReadinessProbe: LocalReadinessProbeOutcome] = [:]
        var sealed = false
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .utility)

        for kind in LocalReadinessProbe.allCases {
            group.enter()
            queue.async {
                defer { group.leave() }
                let now = DispatchTime.now()
                let remaining = deadline.uptimeNanoseconds > now.uptimeNanoseconds
                    ? TimeInterval(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
                    : 0
                let outcome: LocalReadinessProbeOutcome
                if remaining <= 0 {
                    outcome = .timedOut
                } else if let probe = probes[kind] {
                    outcome = probe(remaining)
                } else {
                    outcome = .failed("probe_unavailable")
                }
                lock.withLock {
                    guard !sealed, DispatchTime.now().uptimeNanoseconds <= deadline.uptimeNanoseconds else { return }
                    outcomes[kind] = outcome
                }
            }
        }

        let completed = group.wait(timeout: deadline) == .success
        lock.withLock {
            sealed = true
            for kind in LocalReadinessProbe.allCases where outcomes[kind] == nil {
                outcomes[kind] = .timedOut
            }
        }
        if !completed { onDeadline() }
        return LocalReadinessSnapshot(outcomes: outcomes, exceededDeadline: !completed)
    }
}

final class OpenClawService {
    static let localReadinessDeadline: TimeInterval = 5
    static let setupArguments = ["agents", "list", "--json"]
    static let modelReadinessArguments = ["models", "status", "--json"]
    static let primaryModelArguments = ["config", "get", "agents.defaults.model.primary"]
    static let dashboardArguments = ["dashboard", "--yes"]
    static let installedWithoutKeyExitStatus: Int32 = 10
    static let installURL = URL(string: "https://docs.openclaw.ai/install")!
    static let primaryGeminiModels = [
        "google/gemini-3.5-flash-lite",
        "google/gemini-3.1-flash-lite"
    ]
    static let fallbackGeminiModels = [
        "google/gemini-3.8-flash",
        "google/gemini-3.6-flash"
    ]
    static let allGeminiModels = primaryGeminiModels + fallbackGeminiModels
    // OpenClaw's base configuration still needs one default plus fallbacks;
    // TaskPilot starts with the Lite pair and retains the first successful model.
    static let primaryGeminiModel = primaryGeminiModels[0]

    private let lifecycleLock = NSLock()
    private var inFlightProbe: Task<OpenClawProbe, Never>?
    private var probeID = UUID()
    private var setupTask: Task<Void, Never>?
    private var provisionedConfiguration: String?
    private var provisionAfter = Date.distantPast
    private var provisioningFailures = 0
    private var provisioningResourceDetail: String?
    private var provisionedCredential: String?
    private var clientFile: URL?
    private var host: SubprocessSupervisor?
    private var wakeObserver: NSObjectProtocol?
    private let networkEpochLock = NSLock()
    private let networkHealthRequestLock = NSLock()
    private var networkEpochTracker = NetworkPathEpochTracker()
    private var lastNetworkRefreshRequest: (epoch: String, uptime: TimeInterval)?
    private let network = NWPathMonitor()
    init() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.didWakeNotification,
            object:nil, queue:nil) { [weak self] _ in
                guard let self else { return }
                self.forceNetworkHealthRefresh()
            }
        network.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces.map {
                "\($0.name):\($0.index):\($0.type):\(path.usesInterfaceType($0.type))"
            }
            self?.observeNetworkPath(.init(available: path.status == .satisfied, interfaces: interfaces))
        }
        network.start(queue:DispatchQueue(label:"com.orbitagent.openclaw-network", qos:.utility))
    }
    private var currentNetworkEpoch: String {
        networkEpochLock.withLock { networkEpochTracker.token }
    }
    private func observeNetworkPath(_ state: NetworkPathEpochTracker.PathState) {
        let changedEpoch = networkEpochLock.withLock { networkEpochTracker.observe(state) }
        if let changedEpoch { requestNetworkRefresh(for: changedEpoch) }
    }
    private func requestNetworkRefresh(for epoch: String, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldRequest = networkEpochLock.withLock { () -> Bool in
            if !force, let last = lastNetworkRefreshRequest,
               last.epoch == epoch, now - last.uptime < 0.5 { return false }
            lastNetworkRefreshRequest = (epoch, now)
            return true
        }
        guard shouldRequest else { return }
        let requested = networkHealthRequestLock.withLock { () -> Bool in
            // A delayed older callback must not overwrite a request for a newer
            // path epoch. The newer observer will enqueue its own request.
            guard currentNetworkEpoch == epoch else { return true }
            return Self.requestHealthRefresh(networkEpoch: epoch)
        }
        if !requested {
            networkEpochLock.withLock {
                if lastNetworkRefreshRequest?.epoch == epoch,
                   lastNetworkRefreshRequest?.uptime == now { lastNetworkRefreshRequest = nil }
            }
        }
    }
    private func forceNetworkHealthRefresh() {
        let epoch = currentNetworkEpoch
        networkHealthRequestLock.withLock {
            guard currentNetworkEpoch == epoch else { return }
            _ = Self.requestHealthRefresh(networkEpoch: epoch)
        }
    }
    private func acknowledgeNetworkRefresh(for epoch: String) {
        networkEpochLock.withLock {
            if lastNetworkRefreshRequest?.epoch == epoch { lastNetworkRefreshRequest = nil }
        }
    }
    @discardableResult
    private static func requestHealthRefresh(networkEpoch: String) -> Bool {
        guard FileManager.default.fileExists(atPath:ManagedOpenClawDescriptor.url.path) else { return false }
        guard NetworkPathEpochTracker.isValidToken(networkEpoch),
              let data = try? JSONSerialization.data(withJSONObject: ["network_epoch": networkEpoch]) else { return false }
        do {
            try data.write(to:ManagedOpenClawDescriptor.root.appendingPathComponent("health-request.json"), options:.atomic)
            return true
        } catch { return false }
    }

    deinit {
        network.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let clientFile { try? FileManager.default.removeItem(at: clientFile) }
    }

    /// Concurrent status checks join one local operation. The host, rather than
    /// callers, owns cadence and the persisted restart circuit.
    func probe() async -> OpenClawProbe {
        let (task, id) = lifecycleLock.withLock { () -> (Task<OpenClawProbe, Never>, UUID) in
            if let inFlightProbe { return (inFlightProbe, probeID) }
            probeID = UUID()
            let task = Task.detached(priority: .utility) { self.managedProbe() }
            inFlightProbe = task
            return (task, probeID)
        }
        let result = await task.value
        lifecycleLock.withLock { if probeID == id { inFlightProbe = nil } }
        return result
    }

    private func managedProbe(force: Bool = false) -> OpenClawProbe {
        let key = (try? GeminiAPIKeyStore().load()) ?? ""
        let runtime = BundledRuntimeLocator().executableURL
        do {
            try TaskTemporaryResourceLedger.prepareStartup()
            let current = try? ManagedOpenClawDescriptor.load()
            var directoryRepair = false
            do { try current?.checkPrivateDirectories() }
            catch PrivateDirectoryPermissions.Failure.permissions { directoryRepair = true }
            if force || directoryRepair || provisionedCredential != SHA256.hash(data: Data(key.utf8)).description ||
                current == nil || provisionedConfiguration != current?.configurationFingerprint {
                guard Date() >= provisionAfter else {
                    throw ManagedOpenClawError.command(provisioningResourceDetail ?? "Private OpenClaw installation is waiting for network recovery; TaskPilot will retry automatically.")
                }
                try ManagedGatewayHost.recoverOrphanedGateway()
                let resources = Bundle.main.resourceURL!.appendingPathComponent("OpenClaw/managed")
                let result = Self.run(executable: runtime,
                    arguments: ["--managed-openclaw", "ensure", "--managed-resources", resources.path],
                    timeout: 1200, input: Data((key + "\n").utf8))
                guard result.status == 0 else {
                    provisioningFailures += 1
                    provisionAfter = Date().addingTimeInterval(min(300, 30 * pow(2, Double(min(provisioningFailures - 1, 4)))))
                    provisioningResourceDetail = ManagedGatewayHost.provisioningResourceDetail(result.output)
                    throw ManagedOpenClawError.command(provisioningResourceDetail ?? result.output)
                }
                provisioningFailures = 0; provisionAfter = .distantPast
                provisioningResourceDetail = nil
                provisionedConfiguration = try ManagedOpenClawDescriptor.load().configurationFingerprint
                provisionedCredential = SHA256.hash(data: Data(key.utf8)).description
            }
            let descriptor = try ManagedOpenClawDescriptor.load()
            try descriptor.checkPrivateDirectories()
            if clientFile == nil { clientFile = try ManagedGatewayHost.registerClient() }
            if host?.isRunning != true {
                // Let the host authenticate the first healthy result against the
                // current network path, including after provisioning a new root.
                requestNetworkRefresh(for: currentNetworkEpoch)
                let process = SubprocessSupervisor()
                process.executableURL = Bundle.main.executableURL
                process.arguments = ["--managed-openclaw-host", ManagedOpenClawDescriptor.url.path, runtime.path]
                process.environment = descriptor.environment
                try process.run(); process.markOutputDrained(); host = process
            }
            // Startup may be in progress. Return promptly; ordinary refreshes
            // neither reset the circuit nor launch a provider generation.
            let healthURL = ManagedOpenClawDescriptor.root.appendingPathComponent("health.json")
            let health = try? PrivateRuntimeMetadata.object(healthURL)
            let networkEpoch = currentNetworkEpoch
            let healthClaimsHealthy = health?["state"] as? String == "healthy"
            let connectivityEpochMatches = Self.connectivityEpoch(in: health, matching: networkEpoch) != nil
            if connectivityEpochMatches { acknowledgeNetworkRefresh(for: networkEpoch) }
            let matchesInstance = health?["instance_id"] as? String == descriptor.instanceID &&
                health?["configuration_fingerprint"] as? String == descriptor.configurationFingerprint
            let ready = (!healthClaimsHealthy || connectivityEpochMatches) &&
                (health.map { descriptor.acceptsHealth($0) } ?? false)
            let executableURL = URL(fileURLWithPath: descriptor.executable)
            guard ready else {
                if healthClaimsHealthy && !connectivityEpochMatches { requestNetworkRefresh(for: networkEpoch) }
                let detail: String
                if matchesInstance && healthClaimsHealthy && !connectivityEpochMatches {
                    detail = "Refreshing authenticated Gateway connectivity for the current network path."
                } else if matchesInstance {
                    detail = health?["detail"] as? String ?? "Starting private OpenClaw"
                } else {
                    detail = "Starting TaskPilot’s private OpenClaw Gateway"
                }
                return OpenClawProbe(executableURL: executableURL, version: descriptor.openclawVersion,
                    configured: false, detail: detail)
            }

            // Do not overlap checks with configuration repair or Gateway
            // restart. The shared permit is nonblocking and remains held for
            // the entire parallel, read-only readiness decision.
            let readiness: LocalReadinessSnapshot
            do {
                guard let permit = try? ManagedRuntimePermit(root: ManagedOpenClawDescriptor.root,
                        repairing: false, requireHealth: true) else {
                    return OpenClawProbe(executableURL: executableURL, version: descriptor.openclawVersion,
                        configured: false, detail: "TaskPilot’s private runtime is being repaired or restarted. Readiness will be checked again when it finishes.")
                }
                readiness = ManagedGatewayHost.checkLocalReadiness(descriptorURL: ManagedOpenClawDescriptor.url,
                    descriptor: descriptor, permit: permit)
            }
            guard readiness.isReady else {
                requestNetworkRefresh(for: networkEpoch, force: true)
                return OpenClawProbe(executableURL: executableURL, version: descriptor.openclawVersion,
                    configured: false, detail: ManagedGatewayHost.localReadinessDetail(readiness))
            }
            guard currentNetworkEpoch == networkEpoch else {
                requestNetworkRefresh(for: currentNetworkEpoch)
                return OpenClawProbe(executableURL: executableURL, version: descriptor.openclawVersion,
                    configured: false, detail: "Refreshing authenticated Gateway connectivity after a network-path change.")
            }
            return OpenClawProbe(executableURL: executableURL, version: descriptor.openclawVersion,
                configured: true, detail: matchesInstance ? (health?["detail"] as? String ?? "Private Gateway connected; ACP compatible") : "Private Gateway connected; ACP compatible")
        } catch {
            return OpenClawProbe(executableURL: (try? ManagedOpenClawDescriptor.load()).map { URL(fileURLWithPath:$0.executable) },
                version:"", configured:false, detail:error.localizedDescription)
        }
    }

    static func connectivityEpoch(in health: [String: Any]?, matching expected: String) -> String? {
        guard let value = health?["connectivity_epoch"] as? String,
              NetworkPathEpochTracker.isValidToken(value), value == expected else { return nil }
        return value
    }

    func takeActivationVerification() -> Bool {
        let file = ManagedOpenClawDescriptor.root.appendingPathComponent("activation-verification.json")
        let claim = file.appendingPathExtension(UUID().uuidString)
        guard rename(file.path, claim.path) == 0 else { return false }
        try? FileManager.default.removeItem(at:claim)
        return true
    }

    @MainActor
    func openInstallGuide() {
        NSWorkspace.shared.open(Self.installURL)
    }

    func startAutomatedSetup(geminiAPIKey: String, onEvent: @escaping (OpenClawAutomatedSetupEvent) -> Void) throws {
        guard setupTask == nil else { throw OpenClawServiceError.automatedSetupAlreadyRunning }
        setupTask = Task {
            onEvent(.progress(0.1, "Preparing TaskPilot’s pinned private OpenClaw runtime…"))
            // Setup and automatic readiness share the same serialized provisioning path.
            let probe = await self.probe()
            guard !Task.isCancelled else { self.setupTask = nil; return }
            if !probe.installed { onEvent(.failed(probe.detail)); self.setupTask = nil; return }
            if geminiAPIKey.isEmpty { onEvent(.installed("Private OpenClaw installed; save a Gemini API key in Settings.")); self.setupTask = nil; return }
            onEvent(.progress(0.7, "Waiting for authenticated Gateway connectivity…"))
            var ready = probe.configured
            for _ in 0..<45 where !ready && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                ready = await self.probe().configured
            }
            guard !Task.isCancelled else { self.setupTask = nil; return }
            if ready {
                let checks = await GeminiModelVerifier().verify(apiKey: geminiAPIKey, models: Self.allGeminiModels)
                if checks.contains(where: { if case .working = $0.state { return true }; return false }) {
                    onEvent(.completed("Private OpenClaw verified through TaskPilot with image input and JSON output."))
                } else { onEvent(.failed("Gateway connected, but provider verification failed. Check the reported credential, quota, or capacity condition.")) }
            } else { onEvent(.failed("Private Gateway is still recovering. TaskPilot will keep checking automatically.")) }
            self.setupTask = nil
        }
    }

    func cancelAutomatedSetup() { setupTask?.cancel(); setupTask = nil }

    @MainActor
    func openSetupTerminal() throws {
        let setupURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("OpenClaw", isDirectory: true)
            .appendingPathComponent("openclaw-setup.command")
        guard FileManager.default.isExecutableFile(atPath: setupURL.path) else {
            throw OpenClawServiceError.setupHelperMissing
        }
        NSWorkspace.shared.open(setupURL)
    }

    func openDashboard() async throws {
        guard let descriptor = try? ManagedOpenClawDescriptor.load() else {
            throw OpenClawServiceError.dashboardUnavailable
        }
        let status = await Task.detached(priority: .userInitiated) {
            Self.runDiscardingOutput(
                executable: URL(fileURLWithPath: descriptor.executable),
                arguments: Self.dashboardArguments,
                timeout: 30
            )
        }.value
        guard status == 0 else {
            throw OpenClawServiceError.dashboardLaunchFailed
        }
    }

    /// Version 1: fixed Node/locale/PATH policy; explicit proxies retain their
    /// configuration with uppercase precedence. Diagnostics contain category bits only.
    static func managedEnvironment(inherited: [String: String] = ProcessInfo.processInfo.environment,
                                   nodePath: String? = nil) -> (values: [String: String], mismatchCode: Int) {
        let stripped = ["OPENCLAW_", "NODE_", "NPM_", "npm_", "GOOGLE_", "GEMINI_"]
        var env = inherited.filter { item in !stripped.contains { item.key.hasPrefix($0) } && !item.key.hasPrefix("LC_") }
        env["LANG"] = "en_US.UTF-8"; env["LC_ALL"] = "en_US.UTF-8"; env.removeValue(forKey: "LANGUAGE")
        env["PATH"] = (nodePath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path + ":" } ?? "") + "/usr/bin:/bin:/usr/sbin:/sbin"
        for name in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"] {
            if let value = inherited[name] ?? inherited[name.lowercased()] {
                env[name] = value; env[name.lowercased()] = value
            }
        }
        env["OPENCLAW_HIDE_BANNER"] = "1"; env["OPENCLAW_SUPPRESS_NOTES"] = "1"; env["OPENCLAW_NO_RESPAWN"] = "1"
        var code = 0
        if inherited.keys.contains(where: { $0.hasPrefix("NODE_") || $0.hasPrefix("NPM_") || $0.hasPrefix("npm_") }) { code |= 1 }
        if Set(inherited.keys).union(env.keys).contains(where: {
            ($0 == "LANG" || $0 == "LANGUAGE" || $0.hasPrefix("LC_")) && inherited[$0] != env[$0]
        }) { code |= 2 }
        if ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"].contains(where: {
            inherited[$0] != env[$0] || inherited[$0.lowercased()] != env[$0.lowercased()]
        }) { code |= 4 }
        if inherited["PATH"] != env["PATH"] { code |= 8 }
        Logger(subsystem: "com.orbitagent.controller", category: "ManagedEnvironment")
            .debug("Managed environment policy 1 mismatch code \(code, privacy: .public)")
        return (env, code)
    }

    static func candidateExecutableURLs(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        guard let descriptor = try? ManagedOpenClawDescriptor.load() else { return [] }
        return [URL(fileURLWithPath: descriptor.executable)]
    }

    static func firstExecutable(
        from candidates: [URL],
        fileManager: FileManager = .default
    ) -> URL? {
        candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    // Same stable inode and flock protocol as Python configuration_transaction.
    // Never hold this lease while waiting for an explicit generation check.
    final class ConfigurationLease {
        private let lock = NSLock()
        private var descriptor: Int32?
        private let rank: BackendLockOrder.Reservation
        fileprivate init(descriptor: Int32, rank: BackendLockOrder.Reservation) {
            self.descriptor = descriptor; self.rank = rank
        }
        func release() {
            lock.withLock {
                if let descriptor { Darwin.close(descriptor); self.descriptor = nil }
                rank.release()
            }
        }
        deinit { release() }
    }

    private struct ConfigurationLockIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let owner: uid_t
    }

    private static func validateConfigurationLock(path: String, descriptor: Int32) throws -> ConfigurationLockIdentity {
        var opened = stat(), named = stat()
        guard Darwin.fstat(descriptor, &opened) == 0,
              Darwin.lstat(path, &named) == 0,
              opened.st_mode & S_IFMT == S_IFREG,
              named.st_mode & S_IFMT == S_IFREG,
              opened.st_uid == geteuid(), named.st_uid == geteuid(),
              opened.st_nlink == 1, named.st_nlink == 1 else {
            throw OpenClawServiceError.configurationLockIdentityMismatch
        }
        let openedIdentity = ConfigurationLockIdentity(device: opened.st_dev, inode: opened.st_ino,
                                                        owner: opened.st_uid)
        let namedIdentity = ConfigurationLockIdentity(device: named.st_dev, inode: named.st_ino,
                                                      owner: named.st_uid)
        guard openedIdentity == namedIdentity else {
            throw OpenClawServiceError.configurationLockIdentityMismatch
        }
        return openedIdentity
    }

    static func configurationLease(root: URL? = nil, timeout: TimeInterval = 5,
                                   order: BackendLockOrder = .current,
                                   onContention: (() -> Void)? = nil) throws -> ConfigurationLease? {
        let rank = try order.reserve(.configuration)
        var transferred = false
        var descriptor: Int32 = -1
        defer {
            if !transferred {
                if descriptor >= 0 { Darwin.close(descriptor) }
                rank.release()
            }
        }
        let directory = root ?? ProcessInfo.processInfo.environment["ORBIT_RUNTIME_STATE_DIRECTORY"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Orbit Agent", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        let lockPath = directory.appendingPathComponent("openclaw-configuration.lock").path
        descriptor = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            if errno == ELOOP { throw OpenClawServiceError.configurationLockIdentityMismatch }
            return nil
        }
        let originalIdentity = try Self.validateConfigurationLock(path: lockPath, descriptor: descriptor)
        guard Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw OpenClawServiceError.configurationLockIdentityMismatch
        }
        var announcedContention = false
        let acquired = rank.measureWait {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            repeat {
                if flock(descriptor, LOCK_SH | LOCK_NB) == 0 { return true }
                guard errno == EWOULDBLOCK || errno == EINTR else { break }
                if !announcedContention {
                    announcedContention = true
                    onContention?()
                }
                Thread.sleep(forTimeInterval: 0.025)
            } while ProcessInfo.processInfo.systemUptime < deadline
            return false
        }
        if acquired {
            let currentIdentity = try Self.validateConfigurationLock(path: lockPath, descriptor: descriptor)
            guard currentIdentity == originalIdentity else {
                throw OpenClawServiceError.configurationLockIdentityMismatch
            }
            let lease = ConfigurationLease(descriptor: descriptor, rank: rank)
            transferred = true
            return lease
        }
        return nil
    }

    struct CommandResult {
        let status: Int32
        let output: String
    }

    static func run(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval,
        outputSpillRoot: URL = FileManager.default.temporaryDirectory,
        input: Data? = nil, environment: [String: String]? = nil,
        cancellation: OpenClawCommandCancellation? = nil,
        schedulingPriority: SubprocessSupervisor.SchedulingPriority = .inherited
    ) -> CommandResult {
        let process = SubprocessSupervisor()
        do {
            if cancellation?.isCancelled == true { return CommandResult(status: -2, output: "OpenClaw check cancelled") }
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment ?? managedEnvironment().values
            process.schedulingPriority = schedulingPriority
            let pipe = try input.map { _ in try SubprocessSupervisor.makePrivatePipe() }
            if let pipe { process.standardInput = pipe }
            let exit = ProcessExitNotification(process)
            cancellation?.bind(process, exit: exit)
            defer { cancellation?.unbind() }
            defer { process.terminationHandler = nil }
            let capture = try BufferedProcessOutput(maximumBytes: 262144, combinedLimit: 1048576, merged: true, spillRoot: outputSpillRoot,
                                                   onInterruption: { exit.interrupt() })
            defer { capture.close() }
            process.standardOutput = capture.stdout
            process.standardError = capture.stderr
            try process.run()
            if cancellation?.isCancelled == true { process.beginTeardown() }
            if let pipe, let input {
                try pipe.fileHandleForWriting.write(contentsOf: input)
                try pipe.fileHandleForWriting.close()
            }
            capture.closeWriters()
            let status = waitForCommand(process, exit: exit, timeout: timeout)
            let output = try capture.finish().stdout
            process.markOutputDrained()
            if status == -2 { return CommandResult(status: status, output: "OpenClaw status check timed out") }
            guard !output.truncated else { return CommandResult(status: -1, output: "OpenClaw status output was incomplete") }
            return CommandResult(status: status,
                output: String(data: output.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        } catch {
            if process.snapshot.launched {
                process.beginTeardown()
                _ = process.waitForTree(ignoreInterrupt: true)
            }
            return CommandResult(status: -1, output: error.localizedDescription)
        }
    }

    /// Runs commands whose output may contain an authenticated local URL.
    /// Neither stdout nor stderr is captured, logged, or surfaced by TaskPilot.
    static func runDiscardingOutput(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval
    ) -> Int32 {
        let process = SubprocessSupervisor()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = managedEnvironment().values
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exit = ProcessExitNotification(process)
        defer { process.terminationHandler = nil }
        do {
            try process.run()
        } catch {
            return -1
        }

        let status = waitForCommand(process, exit: exit, timeout: timeout)
        process.markOutputDrained() // Both streams were explicitly discarded.
        return status
    }

    private static func waitForCommand(_ process: SubprocessSupervisor, exit: ProcessExitNotification, timeout: TimeInterval) -> Int32 {
        let deadline = DispatchTime.now() + timeout
        if case .exited(let status) = exit.wait(until: deadline),
           case .finished = process.waitForTree(until: deadline) { return status }
        process.beginTeardown()
        _ = process.waitForTree(ignoreInterrupt: true)
        _ = exit.waitForExit()
        return -2
    }


}

private enum OpenClawServiceError: LocalizedError {
    case setupHelperMissing
    case automatedSetupHelperMissing
    case automatedSetupAlreadyRunning
    case dashboardUnavailable
    case dashboardLaunchFailed
    case configurationLockIdentityMismatch

    var errorDescription: String? {
        switch self {
        case .setupHelperMissing:
            return "The OpenClaw setup helper is missing from this \(TaskPilotIdentity.displayName) build"
        case .automatedSetupHelperMissing:
            return "The automated OpenClaw installer is missing from this \(TaskPilotIdentity.displayName) build"
        case .automatedSetupAlreadyRunning:
            return "OpenClaw setup is already running"
        case .dashboardUnavailable:
            return "OpenClaw is not installed yet"
        case .dashboardLaunchFailed:
            return "OpenClaw could not start its authenticated dashboard. Click Recheck, then try again."
        case .configurationLockIdentityMismatch:
            return "TaskPilot could not verify its private configuration lock; no configuration changes were made."
        }
    }
}
