import Darwin
import Foundation
import CoreServices
import XCTest
@testable import OrbitAgent

final class ManagedOpenClawTests: XCTestCase {
    func testNetworkPathEpochAdvancesForAvailabilityAndInterfaceChangesOnly() throws {
        var tracker = NetworkPathEpochTracker(sessionID: "11111111-1111-4111-8111-111111111111")
        let wifi = NetworkPathEpochTracker.PathState(available: true, interfaces: ["en0:1:wifi"])
        let initial = try XCTUnwrap(tracker.observe(wifi))
        XCTAssertEqual(tracker.revision, 1)
        XCTAssertTrue(NetworkPathEpochTracker.isValidToken(initial))

        XCTAssertNil(tracker.observe(.init(available: true, interfaces: ["en0:1:wifi", "en0:1:wifi"])),
                     "Duplicate path notifications must not request another local health refresh")
        XCTAssertEqual(tracker.revision, 1)

        let interfaceSwitch = try XCTUnwrap(tracker.observe(.init(available: true, interfaces: ["en5:5:ethernet"])))
        XCTAssertNotEqual(interfaceSwitch, initial)
        let unavailable = try XCTUnwrap(tracker.observe(.init(available: false, interfaces: [])))
        XCTAssertNotEqual(unavailable, interfaceSwitch)
        XCTAssertNil(tracker.observe(.init(available: false, interfaces: [])))
        let recovered = try XCTUnwrap(tracker.observe(wifi))
        XCTAssertNotEqual(recovered, unavailable)
        XCTAssertEqual(tracker.revision, 4)

        var nextProcess = NetworkPathEpochTracker(sessionID: "22222222-2222-4222-8222-222222222222")
        _ = nextProcess.observe(wifi)
        XCTAssertNotEqual(nextProcess.token, recovered,
                          "A prior process's epoch must not validate connectivity in a new process")
    }

    func testConnectivityHealthMustMatchAValidCurrentNetworkEpoch() {
        let current = "11111111-1111-4111-8111-111111111111:3"
        let previous = "11111111-1111-4111-8111-111111111111:2"
        XCTAssertEqual(OpenClawService.connectivityEpoch(in: ["connectivity_epoch": current], matching: current), current)
        XCTAssertNil(OpenClawService.connectivityEpoch(in: ["connectivity_epoch": previous], matching: current))
        XCTAssertNil(OpenClawService.connectivityEpoch(in: ["connectivity_epoch": "3"], matching: current))
        XCTAssertNil(OpenClawService.connectivityEpoch(in: ["connectivity_epoch": true], matching: current))
        XCTAssertNil(OpenClawService.connectivityEpoch(in: nil, matching: current))
    }

    func testCLIContractMismatchStopsRepairWithFixedDetail() {
        let detail = ManagedGatewayHost.cliContractAttentionDetail(["causes":["managed_cli_contract"], "detail":"untrusted output"])
        XCTAssertTrue(detail?.contains("repair was withheld") == true)
        XCTAssertFalse(detail?.contains("untrusted") == true)
        let audits: [[String:Any]?] = [nil, [:], ["causes":["installation"]], ["causes":"managed_cli_contract"]]
        for audit in audits {
            XCTAssertNil(ManagedGatewayHost.cliContractAttentionDetail(audit))
        }
    }
    func testProvisioningResourceErrorsStaySpecificWithoutExposingChildPayloads() {
        let disk = #"{"kind":"error","error_code":"local_resource_disk_space","message":"untrusted child payload"}"#
        let unavailable = #"{"kind":"error","error_code":"local_resource_disk_space_check"}"#
        let detail = ManagedGatewayHost.provisioningResourceDetail(disk)
        XCTAssertTrue(detail?.contains("Not enough disk space") == true)
        XCTAssertFalse(detail?.contains("untrusted") == true)
        XCTAssertTrue(ManagedGatewayHost.provisioningResourceDetail(unavailable)?.contains("could not check") == true)
        for output in ["not JSON", #"{"kind":"status","error_code":"local_resource_disk_space"}"#,
                       #"{"kind":"error","error_code":"other_error"}"#] {
            XCTAssertNil(ManagedGatewayHost.provisioningResourceDetail(output))
        }
    }

    func testManagedEnvironmentMatchesSharedPolicyAndIsIdempotent() throws {
        struct Fixture: Decodable { let name: String; let inherited: [String: String]; let expected: [String: String]; let code: Int }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/managed-environment-cases.json")
        for fixture in try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: url)) {
            let result = OpenClawService.managedEnvironment(inherited: fixture.inherited, nodePath: "/private/node/bin/node")
            XCTAssertEqual(result.values, fixture.expected, fixture.name)
            XCTAssertEqual(result.mismatchCode, fixture.code, fixture.name)
            let repeated = OpenClawService.managedEnvironment(inherited: result.values, nodePath: "/private/node/bin/node")
            XCTAssertEqual(repeated.values, result.values); XCTAssertEqual(repeated.mismatchCode, 0)
        }
    }

    func testManagedEnvironmentReachesChildWithoutShellLookupOrNodeInjection() {
        let effective = OpenClawService.managedEnvironment(inherited: ["NODE_OPTIONS": "--import rejected", "PATH": "/untrusted", "LC_ALL": "custom"], nodePath: "/private/node/bin/node")
        let result = OpenClawService.run(executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: [], timeout: 2, environment: effective.values)
        XCTAssertEqual(result.status, 0)
        let lines = Set(result.output.split(separator: "\n").map(String.init))
        XCTAssertTrue(lines.contains("PATH=/private/node/bin:/usr/bin:/bin:/usr/sbin:/sbin"))
        XCTAssertTrue(lines.contains("LC_ALL=en_US.UTF-8"))
        XCTAssertFalse(lines.contains(where: { $0.hasPrefix("NODE_") }))
    }

    private func hintFixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        return root
    }
    private func waitForHints(_ hints: ManagedRuntimeFileHints, at now: TimeInterval = 0) -> ManagedRuntimeFileHints.Changes {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        repeat {
            let changes = hints.takeChanges(at:now)
            if !changes.isEmpty { return changes }
            Thread.sleep(forTimeInterval:0.01)
        } while ProcessInfo.processInfo.systemUptime < deadline
        XCTFail("Expected filesystem invalidation hint")
        return []
    }
    func testNotificationLossFlagsRequireFullAuditButOrdinaryEventsDoNot() throws {
        let root = try hintFixture(), file = root.appendingPathComponent("config")
        try Data("local".utf8).write(to: file)
        let hints = ManagedRuntimeFileHints(root: root, watchNotificationGaps: false)
        defer { hints.close() }
        hints.configure([file: .configuration])
        hints.noteEventFlags([FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified),
                              FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)])
        XCTAssertTrue(hints.takeChanges(at: 0).isEmpty)
        for (index, flag) in [kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped,
                             kFSEventStreamEventFlagKernelDropped, kFSEventStreamEventFlagEventIdsWrapped,
                             kFSEventStreamEventFlagRootChanged, kFSEventStreamEventFlagMount,
                             kFSEventStreamEventFlagUnmount].enumerated() {
            hints.noteEventFlags([FSEventStreamEventFlags(flag)])
            XCTAssertEqual(hints.takeChanges(at: Double(index * 5)), .rescanRequired)
        }
        hints.noteEventFlags([FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)])
        XCTAssertTrue(hints.takeChanges(at: 34).isEmpty)
        XCTAssertEqual(hints.takeChanges(at: 35), .rescanRequired)
        try Data("changed".utf8).write(to: file)
        hints.refresh()
        XCTAssertEqual(hints.takeChanges(at: 40), .configuration)
        hints.close()
        hints.noteEventFlags([FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)])
        XCTAssertTrue(hints.takeChanges(at: 50).isEmpty)
    }

    func testDirectoryReplacementRequiresRescanEvenWhenFileMetadataMatches() throws {
        let root = try hintFixture(), folder = root.appendingPathComponent("instance"), file = folder.appendingPathComponent("config")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("local".utf8).write(to: file)
        let hints = ManagedRuntimeFileHints(root: root, watchNotificationGaps: false, openDescriptor: { _ in -1 })
        defer { hints.close() }
        hints.configure([file: .configuration])
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("previous"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("local".utf8).write(to: file)
        hints.refresh()
        XCTAssertEqual(hints.takeChanges(at: 0), [.configuration, .rescanRequired])
    }

    func testGapAuditRequirementSurvivesFailureUntilSuccessfulFullPass() {
        var schedule = FullIntegrityAuditSchedule()
        schedule.record(at: 100, succeeded: true)
        schedule.requireFullAudit()
        XCTAssertTrue(schedule.shouldRun(at: 200))
        schedule.record(at: 200, succeeded: false)
        XCTAssertTrue(schedule.fullAuditRequired)
        XCTAssertEqual(schedule.lastSuccessfulAudit, 100)
        XCTAssertFalse(schedule.shouldRun(at: 259))
        XCTAssertTrue(schedule.shouldRun(at: 260))
        schedule.record(at: 260, succeeded: true)
        XCTAssertFalse(schedule.fullAuditRequired)
        XCTAssertFalse(schedule.shouldRun(at: 261))
    }
    func testFileHintsObserveWritesAndAtomicReplacementAndRearm() throws {
        let root = try hintFixture(), file = root.appendingPathComponent("code")
        try Data("first".utf8).write(to:file)
        let hints = ManagedRuntimeFileHints(root:root); defer { hints.close() }
        hints.configure([file:.installation])
        XCTAssertTrue(hints.takeChanges(at:0).isEmpty)
        try Data("second".utf8).write(to:file)
        XCTAssertEqual(waitForHints(hints),.installation)
        try Data("replacement".utf8).write(to:file,options:.atomic)
        XCTAssertEqual(waitForHints(hints,at:5),.installation)
        try Data("third".utf8).write(to:file)
        XCTAssertEqual(waitForHints(hints,at:10),.installation)
    }
    func testFileHintsIgnoreReadsAndDetectPermissionChanges() throws {
        let root = try hintFixture(), file = root.appendingPathComponent("code")
        let contents = Data("code".utf8)
        try contents.write(to: file)
        XCTAssertEqual(chmod(file.path, 0o640), 0)
        let hints = ManagedRuntimeFileHints(root: root, watchNotificationGaps: false)
        defer { hints.close() }
        hints.configure([file: .installation])
        XCTAssertEqual(try Data(contentsOf: file), contents)
        hints.refresh()
        XCTAssertTrue(hints.takeChanges(at: 0).isEmpty)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        XCTAssertEqual(waitForHints(hints), .installation)
    }

    func testFileHintsCoalesceAndIgnoreUnrelatedBookkeeping() throws {
        let root = try hintFixture(), file = root.appendingPathComponent("config")
        try Data("first".utf8).write(to:file)
        let hints = ManagedRuntimeFileHints(root:root); defer { hints.close() }
        hints.configure([file:.configuration])
        try Data("health".utf8).write(to:root.appendingPathComponent("health.json"),options:.atomic)
        hints.refresh()
        XCTAssertTrue(hints.takeChanges(at:0).isEmpty)
        try Data("changed".utf8).write(to:file)
        hints.refresh()
        XCTAssertEqual(hints.takeChanges(at:0),.configuration)
        try Data("changed again".utf8).write(to:file)
        hints.refresh()
        XCTAssertTrue(hints.takeChanges(at:4).isEmpty)
        XCTAssertEqual(hints.takeChanges(at:5),.configuration)
    }
    func testFileHintsDetectMissingDirectoriesAndStopWatchingOldTargets() throws {
        let root = try hintFixture(), folder = root.appendingPathComponent("instance")
        let file = folder.appendingPathComponent("config")
        let hints = ManagedRuntimeFileHints(root:root); defer { hints.close() }
        hints.configure([file:.configuration])
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try Data("created".utf8).write(to:file)
        XCTAssertEqual(waitForHints(hints),.configuration)
        let replacement = root.appendingPathComponent("other")
        try Data("other".utf8).write(to:replacement)
        hints.configure([replacement:.installation])
        try Data("old".utf8).write(to:file)
        hints.refresh()
        XCTAssertTrue(hints.takeChanges(at:10).isEmpty)
        hints.close()
        try Data("closed".utf8).write(to:replacement)
        hints.refresh()
        XCTAssertTrue(hints.takeChanges(at:20).isEmpty)
    }
    func testUnsupportedWatchesRetainTimedRefreshAndDoNotFollowOutsidePaths() throws {
        let root = try hintFixture(), file = root.appendingPathComponent("config")
        try Data("initial".utf8).write(to:file)
        let hints = ManagedRuntimeFileHints(root:root,openDescriptor:{ _ in -1 }); defer { hints.close() }
        hints.configure([file:.configuration])
        try Data("changed".utf8).write(to:file)
        XCTAssertTrue(hints.takeChanges(at:0).isEmpty)
        hints.refresh() // Existing timed audit is still a validation/rearm boundary.
        XCTAssertEqual(hints.takeChanges(at:0),.configuration)
        let outside = try hintFixture().appendingPathComponent("other")
        try Data("outside".utf8).write(to:outside)
        hints.configure([outside:.installation])
        hints.refresh()
        XCTAssertTrue(hints.takeChanges(at:10).isEmpty)
        var schedule = FullIntegrityAuditSchedule()
        schedule.record(at:100,succeeded:true)
        XCTAssertTrue(schedule.shouldRun(at:3700))
    }

    func testFullIntegrityAuditScheduleUsesMonotonicTimeAndSuccessfulPassesOnly() {
        var schedule = FullIntegrityAuditSchedule()
        XCTAssertTrue(schedule.shouldRun(at:100)) // Gateway host startup.
        schedule.record(at:100,succeeded:false)
        XCTAssertFalse(schedule.shouldRun(at:159))
        XCTAssertTrue(schedule.shouldRun(at:160))
        schedule.record(at:160,succeeded:true)
        XCTAssertFalse(schedule.shouldRun(at:3759))
        XCTAssertTrue(schedule.shouldRun(at:3760))
        XCTAssertTrue(schedule.shouldRun(at:159)) // A monotonic clock reset forces a full pass.
        schedule.reset()
        XCTAssertTrue(schedule.shouldRun(at:10))
    }

    private func descriptor(_ root: URL) throws -> ManagedOpenClawDescriptor {
        let port = 24200
        let value: [String:Any] = ["version":1,"instance_id":UUID().uuidString.lowercased(),
            "installation_fingerprint":"pin","configuration_fingerprint":"config",
            "executable":root.path+"/openclaw","node":root.path+"/installations/fixture/node/bin/node","entry":root.path+"/entry",
            "state":root.path+"/state","config":root.path+"/config","workspace":root.path+"/workspace",
            "token_file":root.path+"/token","port":port,"endpoint":"ws://127.0.0.1:\(port)",
            "openclaw_version":"fixture","node_version":"fixture"]
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try JSONSerialization.data(withJSONObject:value).write(to:root.appendingPathComponent("runtime.json"))
        return try ManagedOpenClawDescriptor.load(from:root.appendingPathComponent("runtime.json"))
    }
    func testHealthRequiresFreshMatchingFingerprintsAndBothBirthIdentities() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let instance = try descriptor(root)
        let identity = try XCTUnwrap(ManagedProcessIdentity.read(getpid()))
        let record = try JSONSerialization.jsonObject(with:JSONEncoder().encode(identity))
        let healthy: [String:Any] = ["version":1,"state":"healthy","instance_id":instance.instanceID,
            "installation_fingerprint":"pin","configuration_fingerprint":"config","checked_at":1000.0,
            "host_identity":record,"gateway_identity":record]
        XCTAssertTrue(instance.acceptsHealth(healthy,now:1001))
        for (key, value) in [("installation_fingerprint","old" as Any),("configuration_fingerprint","old"),
                             ("checked_at",900.0),("checked_at",1002.0),("gateway_identity",[:])] {
            var changed = healthy; changed[key] = value
            XCTAssertFalse(instance.acceptsHealth(changed,now:1001))
        }
        var reused = healthy
        reused["gateway_identity"] = ["pid":identity.pid,"seconds":identity.seconds+1,"microseconds":identity.microseconds]
        XCTAssertFalse(instance.acceptsHealth(reused,now:1001))
    }
    func testRepairExcludesWholeActionsAndNewDeliveryWithoutBlocking() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        var action: ManagedRuntimePermit? = try ManagedRuntimePermit(root:root,repairing:false,requireHealth:false)
        XCTAssertThrowsError(try ManagedRuntimePermit(root:root,repairing:true))
        withExtendedLifetime(action) {}; action = nil
        var repair: ManagedRuntimePermit? = try ManagedRuntimePermit(root:root,repairing:true)
        XCTAssertThrowsError(try ManagedRuntimePermit(root:root,repairing:false,requireHealth:false))
        let lease = TaskLease(); lease.managedRuntimeRoot = root
        var delivered = false
        XCTAssertThrowsError(try lease.commit { delivered = true })
        XCTAssertFalse(delivered)
        withExtendedLifetime(repair) {}; repair = nil
        XCTAssertNoThrow(try ManagedRuntimePermit(root:root,repairing:true))
    }
    func testRestartBudgetSurvivesSerializationAndHealthyRefreshDoesNotEraseAttempts() throws {
        func clock(_ time: TimeInterval) -> GatewayRecoveryClock {
            GatewayRecoveryClock(bootSession:"boot-a", wall:time, monotonic:time)
        }
        var budget = GatewayRecoveryBudget()
        XCTAssertEqual(budget.failed(at:clock(1000)),1)
        XCTAssertEqual(budget.failed(at:clock(1001)),3)
        XCTAssertEqual(budget.failed(at:clock(1004)),10)
        XCTAssertEqual(budget.failed(at:clock(1014)),60)
        XCTAssertFalse(budget.restartReserved)
        for delay in [120.0,240,300,300] { XCTAssertEqual(budget.failed(at:clock(1015)),delay) }
        budget = try JSONDecoder().decode(GatewayRecoveryBudget.self,from:JSONEncoder().encode(budget))
        budget.healthy(at:clock(1015))
        XCTAssertEqual(budget.restarts.count,3)
        XCTAssertEqual(budget.failed(at:clock(1020)),60)
        XCTAssertEqual(budget.failed(at:clock(1610)),1)
    }
    func testOldBudgetDecodesWithoutResettingSpentAttempts() throws {
        let data = Data(#"{"restarts":[1,2,3],"nextProbe":70,"circuits":1}"#.utf8)
        var budget = try JSONDecoder().decode(GatewayRecoveryBudget.self,from:data)
        XCTAssertFalse(budget.restartReserved)
        XCTAssertEqual(budget.failed(at:GatewayRecoveryClock(bootSession:"boot-a", wall:10, monotonic:10)),120)
        XCTAssertEqual(budget.restarts.count,3)
    }
    func testClientLeaseMatchesBirthIdentityAndRejectsReusedPID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let file = try ManagedGatewayHost.registerClient(root:root)
        XCTAssertTrue(ManagedGatewayHost.clientsAlive(root:root))
        let actual = try JSONDecoder().decode(ManagedProcessIdentity.self,from:Data(contentsOf:file))
        XCTAssertTrue(actual.alive)
        let stale = ManagedProcessIdentity(pid:actual.pid,seconds:actual.seconds+1,microseconds:actual.microseconds)
        try ManagedGatewayHost.write(stale,to:file)
        XCTAssertFalse(ManagedGatewayHost.clientsAlive(root:root))
        XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
        XCTAssertNotNil(ManagedProcessIdentity.read(getpid())) // No signal was sent to reused PID.
    }
    func testOccupiedPortIsNeverConsideredAvailable() throws {
        let fd = socket(AF_INET,SOCK_STREAM,0); XCTAssertGreaterThanOrEqual(fd,0); defer { close(fd) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        XCTAssertEqual(withUnsafePointer(to:&address) { $0.withMemoryRebound(to:sockaddr.self,capacity:1) { Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size)) } },0)
        XCTAssertEqual(listen(fd,1),0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to:&address) { $0.withMemoryRebound(to:sockaddr.self,capacity:1) { getsockname(fd,$0,&length) } }
        XCTAssertFalse(ManagedGatewayHost.portAvailable(Int(UInt16(bigEndian:address.sin_port))))
    }
    func testBoundedVerifierCommandCancelsAndDrainsTree() throws {
        let cancellation = OpenClawCommandCancellation()
        let completed = expectation(description:"Cancelled owned command")
        let start = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global().async {
            let result = OpenClawService.run(executable:URL(fileURLWithPath:"/bin/sleep"), arguments:["60"], timeout:90,cancellation:cancellation)
            XCTAssertEqual(result.status,-2); completed.fulfill()
        }
        DispatchQueue.global().asyncAfter(deadline:.now()+0.1) { cancellation.cancel() }
        wait(for:[completed],timeout:5)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime-start,5)
    }
    func testPreCancelledCommandDoesNotLaunch() {
        let cancellation = OpenClawCommandCancellation(); cancellation.cancel()
        let result = OpenClawService.run(executable:URL(fileURLWithPath:"/nonexistent"), arguments:[], timeout:1,cancellation:cancellation)
        XCTAssertEqual(result.status,-2)
    }
    func testFailedLaunchReturnsWithoutWaitingForUnlaunchedTree() {
        let result = OpenClawService.run(executable:URL(fileURLWithPath:"/nonexistent"), arguments:[], timeout:1)
        XCTAssertEqual(result.status,-1)
    }
    func testDescriptorChecksKnownPrivateAncestorsAndCredentialDirectories() throws {
        let root = try hintFixture(); XCTAssertEqual(chmod(root.path, 0o700), 0)
        let state = root.appendingPathComponent("instances/fixture")
        let install = root.appendingPathComponent("installations/fixture")
        for path in ["installations", "installations/fixture", "instances", "instances/fixture", "instances/fixture/workspace", "instances/fixture/agents", "instances/fixture/agents/main", "instances/fixture/agents/main/agent"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
        }
        let port = 24200
        let value: [String:Any] = ["version":1,"instance_id":UUID().uuidString.lowercased(),
            "installation_fingerprint":"fixture","configuration_fingerprint":"fixture",
            "executable":state.path+"/openclaw","node":install.path+"/node/bin/node","entry":install.path+"/openclaw.mjs",
            "state":state.path,"config":state.path+"/openclaw.json","workspace":state.path+"/workspace","token_file":state.path+"/token",
            "port":port,"endpoint":"ws://127.0.0.1:\(port)","openclaw_version":"fixture","node_version":"fixture"]
        let url = root.appendingPathComponent("runtime.json")
        try JSONSerialization.data(withJSONObject:value).write(to:url)
        let descriptor = try ManagedOpenClawDescriptor.load(from:url)
        try descriptor.checkPrivateDirectories()
        let credentialDirectory = state.appendingPathComponent("agents/main/agent")
        XCTAssertEqual(chmod(credentialDirectory.path, 0o755), 0)
        XCTAssertThrowsError(try descriptor.checkPrivateDirectories()) {
            XCTAssertEqual($0 as? PrivateDirectoryPermissions.Failure, .permissions)
        }
        try PrivateDirectoryPermissions.check(credentialDirectory, repair:true)
        try descriptor.checkPrivateDirectories()
        let workspace = state.appendingPathComponent("workspace")
        try FileManager.default.removeItem(at:workspace)
        try FileManager.default.createSymbolicLink(at:workspace, withDestinationURL:state)
        XCTAssertThrowsError(try descriptor.checkPrivateDirectories()) {
            XCTAssertEqual($0 as? PrivateDirectoryPermissions.Failure, .symlink)
        }
    }

    func testUnsafeDirectoryFaultRequiresAttentionRatherThanReinstall() {
        for cause in ["private_directory_symlink", "private_directory_ownership", "private_directory_changed", "private_directory_unavailable", "private_directory_acl", "private_directory_flags"] {
            XCTAssertEqual(ManagedGatewayHost.directoryAttentionCause(["causes":[cause]]), cause)
        }
        XCTAssertNil(ManagedGatewayHost.directoryAttentionCause(["causes":["private_directory_permissions"]]))
        XCTAssertNil(ManagedGatewayHost.directoryAttentionCause(["causes":["installation"]]))
    }

    func testGatewayWakeReceivesHealthAndConfigurationRequestsAndProcessSignals() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        try FileManager.default.createDirectory(at:root, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        try FileManager.default.createDirectory(at:root.appendingPathComponent("clients"), withIntermediateDirectories:false,
                                                attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:root) }
        let wake = ManagedGatewayWake(root:root); defer { wake.close() }
        var token = wake.token()
        try Data("{}".utf8).write(to:root.appendingPathComponent("health-request.json"), options:.atomic)
        XCTAssertTrue(wake.wait(after:token, timeout:2))
        token = wake.token()
        try Data("{}".utf8).write(to:root.appendingPathComponent("configuration-request.json"), options:.atomic)
        XCTAssertTrue(wake.wait(after:token, timeout:2))
        token = wake.token()
        let requestHandle = try FileHandle(forWritingTo:root.appendingPathComponent("health-request.json"))
        try requestHandle.truncate(atOffset:0)
        try requestHandle.write(contentsOf:Data("{\"fault\":true}".utf8))
        try requestHandle.close()
        XCTAssertTrue(wake.wait(after:token, timeout:2), "In-place request updates should wake the supervisor")
        token = wake.token()
        try Data("{}".utf8).write(to:root.appendingPathComponent("clients/client.json"), options:.atomic)
        XCTAssertTrue(wake.wait(after:token, timeout:2), "Client registration should wake the supervisor")
        token = wake.token()
        try FileManager.default.removeItem(at:root.appendingPathComponent("clients/client.json"))
        XCTAssertTrue(wake.wait(after:token, timeout:2), "Client removal should wake the supervisor")
        token = wake.token(); wake.signal()
        XCTAssertTrue(wake.wait(after:token, timeout:0.1))
    }

    func testGatewayWakeReceivesOwnedChildExitNotification() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        try FileManager.default.createDirectory(at:root, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        try FileManager.default.createDirectory(at:root.appendingPathComponent("clients"), withIntermediateDirectories:false,
                                                attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:root) }
        let wake = ManagedGatewayWake(root:root); defer { wake.close() }
        let token = wake.token()
        let process = SubprocessSupervisor(resourceSnapshot: { .init(available:100, softLimit:256) })
        process.executableURL = URL(fileURLWithPath:"/usr/bin/true")
        process.terminationHandler = { _ in wake.signal() }
        process.whenTreeExits { wake.signal() }
        try process.run()
        XCTAssertTrue(wake.wait(after:token, timeout:3), "An owned process exit should wake the Gateway loop")
        if case .finished = process.waitForTree(until:.now() + 3) { }
        else { XCTFail("The owned child tree should finish") }
    }

    func testFakeGatewayHasOneOwnerAndDrainsAfterLastClient() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:root) }
        let cli = root.appendingPathComponent("openclaw")
        let script = """
        #!/bin/sh
        case "$1" in
          config) exit 0 ;;
          health) printf '{"ok":true}\\n'; exit 0 ;;
          gateway) printf 'launch\\n' >> "\(root.appendingPathComponent("launches").path)"; /bin/sleep 60 & wait ;;
        esac
        """
        try script.write(to:cli,atomically:true,encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:cli.path)
        let url = root.appendingPathComponent("runtime.json")
        let port = (30000..<40000).first(where:ManagedGatewayHost.portAvailable)!
        let value: [String:Any] = ["version":1,"instance_id":UUID().uuidString.lowercased(),
            "installation_fingerprint":"fixture","configuration_fingerprint":"fixture",
            "executable":cli.path,"node":root.path+"/installations/fixture/node/bin/node","entry":cli.path,"state":root.path+"/state",
            "config":root.path+"/config","workspace":root.path+"/workspace","token_file":root.path+"/token",
            "port":port,"endpoint":"ws://127.0.0.1:\(port)","openclaw_version":"fixture","node_version":"fixture"]
        try JSONSerialization.data(withJSONObject:value).write(to:url)
        let client = try ManagedGatewayHost.registerClient(root:root)
        let runtime = root.appendingPathComponent("runtime")
        let runtimeCalls = root.appendingPathComponent("runtime-calls")
        try "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"\(runtimeCalls.path)\"\nprintf '{\"ok\":true}\\n'\n".write(to:runtime,atomically:true,encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:runtime.path)
        let ended = expectation(description:"Gateway descendants drained")
        DispatchQueue.global().async {
            XCTAssertEqual(ManagedGatewayHost.run(descriptorURL:url,runtimeURL:runtime),0)
            ended.fulfill()
        }
        let limit = ProcessInfo.processInfo.systemUptime + 5
        var healthy = false
        while !healthy && ProcessInfo.processInfo.systemUptime < limit {
            if let data = try? Data(contentsOf:root.appendingPathComponent("health.json")),
               let health = try? JSONSerialization.jsonObject(with:data) as? [String:Any] {
                healthy = health["state"] as? String == "healthy"
            }
            Thread.sleep(forTimeInterval:0.02)
        }
        XCTAssertTrue(healthy)

        let networkEpoch = "33333333-3333-4333-8333-333333333333:2"
        try JSONSerialization.data(withJSONObject: ["network_epoch": networkEpoch])
            .write(to: root.appendingPathComponent("health-request.json"), options: .atomic)
        let epochDeadline = ProcessInfo.processInfo.systemUptime + 3
        var echoedEpoch: String?
        while echoedEpoch != networkEpoch && ProcessInfo.processInfo.systemUptime < epochDeadline {
            if let data = try? Data(contentsOf: root.appendingPathComponent("health.json")),
               let health = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                echoedEpoch = OpenClawService.connectivityEpoch(in: health, matching: networkEpoch)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(echoedEpoch, networkEpoch,
                       "The supervisor must publish authenticated health against the requested path epoch")
        let runtimeArguments = try String(contentsOf: runtimeCalls, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(runtimeArguments.filter { $0.contains("--managed-acp-probe") }.count, 1,
                       "Refreshing local connectivity must reuse ACP compatibility and make no provider verification call")
        XCTAssertFalse(runtimeArguments.contains { $0.contains("--check-models") })
        try ManagedGatewayHost.recoverOrphanedGateway(root: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("gateway-root.json").path))
        XCTAssertEqual(ManagedGatewayHost.run(descriptorURL:url,runtimeURL:runtime),0)
        XCTAssertEqual(try String(contentsOf:root.appendingPathComponent("launches"),encoding:.utf8).split(separator:"\n").count,1)
        // Supported offline configuration updates must drain the owned tree,
        // exclude native delivery, and resume only after the requester releases.
        let request = root.appendingPathComponent("configuration-request.json")
        let id = UUID().uuidString
        let owner = try JSONSerialization.jsonObject(with:JSONEncoder().encode(ManagedProcessIdentity.read(getpid())!))
        try JSONSerialization.data(withJSONObject:["request_id":id,"owner":owner]).write(to:request,options:.atomic)
        let acknowledged = root.appendingPathComponent("configuration-ack.json")
        let drainDeadline = ProcessInfo.processInfo.systemUptime + 5
        while !FileManager.default.fileExists(atPath:acknowledged.path) && ProcessInfo.processInfo.systemUptime < drainDeadline {
            Thread.sleep(forTimeInterval:0.02)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath:acknowledged.path))
        XCTAssertThrowsError(try ManagedRuntimePermit(root:root,repairing:false,requireHealth:false))
        try FileManager.default.removeItem(at:request)
        try FileManager.default.removeItem(at:client)
        wait(for:[ended],timeout:5)
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("gateway-processes.json").path))
    }

    func testOrphanRecoveryDrainsRecordedGatewayBeforeProvisioning() throws {
        let root = try hintFixture()
        XCTAssertEqual(chmod(root.path, 0o700), 0)
        let journal = root.appendingPathComponent("gateway-root.json")
        let gateway = SubprocessSupervisor()
        gateway.executableURL = URL(fileURLWithPath: "/bin/sleep")
        gateway.arguments = ["60"]
        gateway.onLaunchAcknowledged = { identity in
            try ManagedGatewayHost.write(ManagedProcessIdentity(
                pid: identity.pid, seconds: identity.seconds, microseconds: identity.microseconds), to: journal)
        }
        try gateway.run()
        defer {
            gateway.beginTeardown()
            _ = gateway.waitForTree(ignoreInterrupt: true)
            gateway.markOutputDrained()
        }

        let identity = try PrivateRuntimeMetadata.decodeIfPresent(ManagedProcessIdentity.self, from: journal)
        XCTAssertEqual(identity?.alive, true)
        try ManagedGatewayHost.recoverOrphanedGateway(root: root)
        XCTAssertEqual(identity?.alive, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("health.json").path))
    }

    func testOwnershipJournalPrecedesReleaseAndFailurePreventsEffects() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:marker) }
        let process = SubprocessSupervisor()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/touch")
        process.arguments = [marker.path]
        process.onLaunchAcknowledged = { identity in
            XCTAssertFalse(FileManager.default.fileExists(atPath:marker.path))
            XCTAssertEqual(identity.pid,identity.group)
            throw ManagedOpenClawError.command("Injected journal failure")
        }
        XCTAssertThrowsError(try process.run())
        XCTAssertTrue(process.snapshot.treeFinished)
        XCTAssertFalse(FileManager.default.fileExists(atPath:marker.path))
        process.markOutputDrained()
    }

}
