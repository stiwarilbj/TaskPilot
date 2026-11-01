import CryptoKit
import CoreFoundation
import Darwin
import Foundation

/// Descriptor-relative inspection and replacement. These are race detectors,
/// not locks on other applications. No pathname readback can prove a commit.
final class BoundFileOperation {
    struct Conflict: LocalizedError {
        let delivered: Bool
        let detail: String
        var errorDescription: String? { "Filesystem conflict: \(detail). Inspect the destination before retrying." }
    }
    struct Identity: Equatable {
        let info: stat
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.object == rhs.object && lhs.version == rhs.version
        }
        var object: String { digest("\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)") }
        var version: String { digest("\(object):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec):\(info.st_mode):\(info.st_flags)") }
        var regular: Bool { info.st_mode & S_IFMT == S_IFREG }
    }
    struct Snapshot {
        let data: Data
        let identity: Identity
        let parent: Identity
        let fileFormat: [String: Any]?
        let fileFormatValid: Bool
        init(data: Data, identity: Identity, parent: Identity, fileFormat: [String: Any]? = nil,
             fileFormatValid: Bool = true) {
            self.data = data
            self.identity = identity
            self.parent = parent
            self.fileFormat = fileFormat
            self.fileFormatValid = fileFormatValid
        }
        var fields: [String: Any] {
            var result: [String: Any] = ["file_identity": identity.object, "file_version": identity.version,
                                         "parent_identity": parent.object]
            if let fileFormat { result["file_format"] = fileFormat }
            return result
        }
    }
    private struct FormatInspection {
        let proof: ArtifactStructureProof?
        let cacheKey: ArtifactFormatFactCache.VersionKey?
        var fields: [String: Any]? { proof?.fields }
    }
    struct InspectionRequest {
        let kind: String
        let expected: Data?
    }
    struct InspectionResult {
        let matches: Bool
        let fields: [String: Any]
    }
    struct TextEditSnapshot {
        let beforeData: Data?
        let afterData: Data
        let beforeVersion: String?
        let beforeSHA256: String?
        let fileIdentity: String
        let fileVersion: String
        let parentIdentity: String
        let created: Bool
    }
    enum Boundary { case bound, staged, beforeCommit, delivering, committed, inspected, digestProofReused }
    typealias Hook = (Boundary) throws -> Void
    let input: URL
    let parentURL: URL
    let name: String
    private let parent: Int32
    private let parentIdentity: Identity
    private let hook: Hook
    private let downloadStatus: FileInputAvailability.DownloadStatusReader
    private let onZIPDirectoryParsed: () -> Void
    private let formatFactCache: ArtifactFormatFactCache?

    init(_ input: URL, createParents: Bool = false,
         downloadStatus: @escaping FileInputAvailability.DownloadStatusReader = FileInputAvailability.downloadStatus,
         onZIPDirectoryParsed: @escaping () -> Void = {},
         formatFactCache: ArtifactFormatFactCache? = .shared,
         hook: @escaping Hook = { _ in }) throws {
        self.input = input
        self.hook = hook
        self.downloadStatus = downloadStatus
        self.onZIPDirectoryParsed = onZIPDirectoryParsed
        self.formatFactCache = formatFactCache
        name = input.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { throw TaskToolError.invalidAction("A file name is required") }
        // Resolve directory aliases once (including macOS /tmp and /var).
        parentURL = try Self.canonicalDirectory(input.deletingLastPathComponent(), allowMissing: createParents)
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.systemError("open parent") }
        do {
            for component in parentURL.pathComponents where component != "/" {
                try TaskOwnership.check()
                var next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT, createParents {
                    try TaskOwnership.commit {
                        guard mkdirat(fd, component, 0o755) == 0 || errno == EEXIST else { throw Self.systemError("create parent") }
                    }
                    next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw Self.systemError("bind parent") }
                close(fd); fd = next
            }
            parentIdentity = try Self.identity(fd)
            parent = fd
        } catch { close(fd); throw error }
    }
    deinit { close(parent) }
    private static func canonicalDirectory(_ url: URL, allowMissing: Bool = false) throws -> URL {
        if let resolved = realpath(url.path, nil) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved))
        }
        if allowMissing, errno == ENOENT, url.path != "/" {
            return try canonicalDirectory(url.deletingLastPathComponent(), allowMissing: true)
                .appendingPathComponent(url.lastPathComponent)
        }
        throw Conflict(delivered: false, detail: "the parent directory cannot be resolved")
    }
    private static func systemError(_ operation: String) -> Error {
        TaskToolError.operationFailed("File operation could not \(operation): \(String(cString: strerror(errno)))")
    }
    private static func identity(_ fd: Int32) throws -> Identity {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw systemError("inspect object") }
        return Identity(info: info)
    }
    private func entry(_ name: String) throws -> Identity? {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return Identity(info: info) }
        if errno == ENOENT { return nil }
        throw Self.systemError("inspect directory entry")
    }
    private func conflict(_ detail: String, delivered: Bool = false) -> Conflict { Conflict(delivered: delivered, detail: detail) }
    private func checkParent(delivered: Bool = false) throws {
        try TaskOwnership.check()
        let now = try Self.canonicalDirectory(input.deletingLastPathComponent())
        let fd = Darwin.open(now.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw conflict("the parent directory disappeared", delivered: delivered) }
        defer { close(fd) }
        guard now.path == parentURL.path, try Self.identity(fd).object == parentIdentity.object else {
            throw conflict("the parent directory changed", delivered: delivered)
        }
    }
    private func openTarget(requireLocal: Bool = true) throws -> (Int32, Identity) {
        guard let expected = try entry(name), expected.regular else {
            throw conflict("the target is missing, a symbolic link, or not a regular file")
        }
        if requireLocal {
            try FileInputAvailability.requireLocal(flags: expected.info.st_flags)
            let cloudStatus = try? downloadStatus(parentURL.appendingPathComponent(name))
            // Provider metadata is pathname-based; don't apply another object's
            // cloud state if the entry changed while it was collected.
            try checkParent()
            guard try entry(name) == expected else { throw conflict("the target changed during availability inspection") }
            try FileInputAvailability.requireLocal(flags: expected.info.st_flags, downloadStatus: cloudStatus)
        }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw conflict("the target could not be bound") }
        do {
            let actual = try Self.identity(fd)
            if requireLocal { try FileInputAvailability.requireLocal(flags: actual.info.st_flags) }
            guard actual == expected, actual.regular else { throw conflict("the target changed while opening") }
            return (fd, actual)
        } catch { close(fd); throw error }
    }
    private static func read(_ fd: Int32, offset: Int64, count: Int) throws -> Data {
        try FileInputAvailability.requireLocal(flags: identity(fd).info.st_flags)
        var output = Data(count: count)
        let got = output.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        if got < 0 { throw systemError("read bound file") }
        output.count = got
        return output
    }
    private static func write(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try TaskOwnership.check()
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw systemError("stage bytes") }
                offset += count
            }
        }
    }
    private static func copyAndHash(_ fd: Int32, to destination: Int32? = nil) throws -> String {
        var unused: Data?
        return try copyAndHash(fd, to: destination, capture: &unused)
    }
    private static func copyAndHash(_ fd: Int32, to destination: Int32?, capture: inout Data?) throws -> String {
        var hash = SHA256(), offset: Int64 = 0
        let info = try identity(fd).info
        try FileInputAvailability.requireLocal(flags: info.st_flags)
        let size = info.st_size
        while offset < size {
            try TaskOwnership.check()
            let bytes = try read(fd, offset: offset, count: Int(min(65536, size - offset)))
            guard !bytes.isEmpty else { throw Conflict(delivered: false, detail: "the file shrank during inspection") }
            hash.update(data: bytes)
            if let destination { try write(destination, bytes) }
            if capture != nil { capture!.append(bytes) }
            offset += Int64(bytes.count)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    func read(limit: Int) throws -> Snapshot {
        try checkParent()
        let opened: (Int32, Identity)
        do { opened = try openTarget() }
        catch let conflict as Conflict { discardFormatFacts(); throw conflict }
        let (fd, expected) = opened
        defer { close(fd) }
        try hook(.bound)
        var data = Data()
        while data.count < limit {
            try TaskOwnership.check()
            let part = try Self.read(fd, offset: Int64(data.count), count: min(65536, limit - data.count))
            if part.isEmpty { break }
            data.append(part)
        }
        try FileInputAvailability.requireLocal(flags: Self.identity(fd).info.st_flags)
        let knownDigest = Int64(data.count) == expected.info.st_size ? Self.sha256(data) : nil
        let format = try inspectFormat(fd, identity: expected, validatedDigest: knownDigest)
        let formatValid = FileFormatVerifier.expectedFormat(for: name) == nil || format.proof != nil
        try hook(.inspected)
        try checkParent()
        guard try Self.identity(fd) == expected, try entry(name) == expected else {
            discardFormatFacts()
            throw conflict("the file changed during inspection")
        }
        retainFormatFacts(format)
        return Snapshot(data: data, identity: expected, parent: parentIdentity, fileFormat: format.fields,
                        fileFormatValid: formatValid)
    }
    func inspect(kind: String, expected: Data?) throws -> (Bool, [String: Any]) {
        guard let result = try inspectBatch([InspectionRequest(kind: kind, expected: expected)]).first else {
            throw TaskToolError.invalidAction("A file inspection requires at least one check")
        }
        return (result.matches, result.fields)
    }

    /// Evaluates all checks for this bound path against one descriptor-derived
    /// snapshot. The descriptor and snapshot are discarded on return; callers
    /// must create a new inspection after any mutation or later verification.
    func inspectBatch(_ requests: [InspectionRequest]) throws -> [InspectionResult] {
        guard !requests.isEmpty else { return [] }
        for request in requests {
            guard ["path_absent", "file_exists", "directory_exists", "file_contents"].contains(request.kind),
                  request.kind != "file_contents" || request.expected != nil else {
                throw TaskToolError.invalidAction("A file inspection contains an unsupported check")
            }
        }

        try checkParent()
        guard let initial = try entry(name) else {
            discardFormatFacts()
            try hook(.inspected)
            try checkParent()
            guard try entry(name) == nil else { throw conflict("the target appeared during inspection") }
            return requests.map { request in
                InspectionResult(matches: request.kind == "path_absent",
                    fields: request.kind == "path_absent" ? ["parent_identity": parentIdentity.object] : [:])
            }
        }

        let mode = initial.info.st_mode & S_IFMT
        let needsReadableFile = requests.contains { $0.kind == "file_exists" || $0.kind == "file_contents" }
        let fd: Int32
        let identity: Identity
        if mode == S_IFREG {
            let opened = try openTarget(requireLocal: needsReadableFile)
            fd = opened.0; identity = opened.1
        } else if mode == S_IFDIR {
            fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw conflict("the directory could not be bound") }
            do {
                identity = try Self.identity(fd)
                guard identity == initial else { throw conflict("the directory changed while opening") }
            } catch { close(fd); throw error }
        } else {
            // Never follow symlinks or open special files as a side effect of
            // checking whether a destination is absent.
            try hook(.inspected)
            try checkParent()
            guard try entry(name) == initial else { throw conflict("the target changed during inspection") }
            return requests.map { request in
                InspectionResult(matches: false,
                    fields: request.kind == "path_absent" ? ["parent_identity": parentIdentity.object] : [:])
            }
        }
        defer { close(fd) }
        try hook(.bound)
        let isDirectory = identity.info.st_mode & S_IFMT == S_IFDIR

        var requestedReadLimit = 0
        for request in requests where request.kind == "file_contents" {
            let (limit, overflow) = request.expected!.count.addingReportingOverflow(1)
            guard !overflow else { throw TaskToolError.invalidAction("The requested file contents are too large to inspect") }
            requestedReadLimit = max(requestedReadLimit, limit)
        }
        var data = Data()
        while !isDirectory && data.count < requestedReadLimit {
            try TaskOwnership.check()
            let part = try Self.read(fd, offset: Int64(data.count), count: min(65_536, requestedReadLimit - data.count))
            if part.isEmpty { break }
            data.append(part)
        }
        if needsReadableFile && !isDirectory {
            try FileInputAvailability.requireLocal(flags: Self.identity(fd).info.st_flags)
        }
        let knownDigest = requests.first(where: { $0.kind == "file_contents" })?.expected.flatMap { expected in
            identity.info.st_size == Int64(expected.count) && data == expected ? Self.sha256(expected) : nil
        }
        let format = needsReadableFile && !isDirectory
            ? try inspectFormat(fd, identity: identity, validatedDigest: knownDigest)
            : FormatInspection(proof: nil, cacheKey: nil)
        let formatValid = FileFormatVerifier.expectedFormat(for: name) == nil || format.proof != nil
        try hook(.inspected)
        try checkParent()
        guard try Self.identity(fd) == identity, try entry(name) == identity else {
            discardFormatFacts()
            throw conflict(isDirectory ? "the directory changed during inspection" : "the file changed during inspection")
        }
        retainFormatFacts(format)

        let snapshot = Snapshot(data: data, identity: identity, parent: parentIdentity,
                                fileFormat: format.fields, fileFormatValid: formatValid)
        return requests.map { request in
            switch request.kind {
            case "path_absent":
                return InspectionResult(matches: false, fields: ["parent_identity": parentIdentity.object])
            case "directory_exists":
                return isDirectory
                    ? InspectionResult(matches: true, fields: snapshot.fields)
                    : InspectionResult(matches: false, fields: [:])
            case "file_exists":
                return !isDirectory && identity.regular
                    ? InspectionResult(matches: snapshot.fileFormatValid, fields: snapshot.fields)
                    : InspectionResult(matches: false, fields: [:])
            case "file_contents":
                let matches = !isDirectory && identity.regular && snapshot.fileFormatValid && snapshot.data == request.expected!
                var fields = !isDirectory && identity.regular ? snapshot.fields : [:]
                if matches, let expected = request.expected {
                    fields["file_size"] = identity.info.st_size
                    fields["file_sha256"] = Self.sha256(expected)
                }
                return InspectionResult(matches: matches, fields: fields)
            default:
                return InspectionResult(matches: false, fields: [:])
            }
        }
    }

    /// Reuses a digest established by a descriptor-bound native write. This
    /// reopens the current target and checks identity/version/size without
    /// rereading or hashing its contents. A stale or malformed proof returns
    /// nil so the caller falls back to a normal full inspection.
    func reuseVerifiedDigest(kind: String, expected: Data?, generation: String?,
                             proof: [String: Any]) throws -> [String: Any]? {
        guard kind == "file_contents", let expected,
              let lease = TaskOwnership.current, lease.id == generation,
              proof["task_generation_id"] as? String == lease.id,
              proof["path"] as? String == input.standardizedFileURL.path,
              let fileIdentity = proof["file_identity"] as? String, Self.isSHA256(fileIdentity),
              let fileVersion = proof["file_version"] as? String, Self.isSHA256(fileVersion),
              let provedParent = proof["parent_identity"] as? String, Self.isSHA256(provedParent),
              let fileSHA256 = proof["file_sha256"] as? String, Self.isSHA256(fileSHA256),
              let sizeNumber = proof["file_size"] as? NSNumber,
              CFGetTypeID(sizeNumber) != CFBooleanGetTypeID(),
              sizeNumber.doubleValue.isFinite, sizeNumber.int64Value >= 0,
              sizeNumber.doubleValue == Double(sizeNumber.int64Value),
              sizeNumber.int64Value == Int64(expected.count),
              fileSHA256 == Self.sha256(expected) else { return nil }

        if let requiredFormat = FileFormatVerifier.expectedFormat(for: name) {
            guard let format = proof["file_format"] as? [String: Any],
                  format["format"] as? String == requiredFormat,
                  (try? ActionContract.validateNativePayload("artifact_format", format)) != nil else { return nil }
        }

        try checkParent()
        let (fd, current) = try openTarget()
        defer { close(fd) }
        guard current.object == fileIdentity,
              current.version == fileVersion,
              provedParent == parentIdentity.object,
              current.info.st_size == sizeNumber.int64Value else { return nil }
        try hook(.digestProofReused)
        try TaskOwnership.check()
        try checkParent()
        guard try Self.identity(fd) == current, try entry(name) == current else {
            throw conflict("the file changed while reusing its verified digest")
        }

        var fields = Snapshot(data: Data(), identity: current, parent: parentIdentity).fields
        fields["file_size"] = current.info.st_size
        fields["file_sha256"] = fileSHA256
        fields["content_sha256"] = fileSHA256
        if let format = proof["file_format"] as? [String: Any] { fields["file_format"] = format }
        return fields
    }

    private func inspectFormat(_ fd: Int32, identity: Identity,
                               validatedDigest: String?) throws -> FormatInspection {
        guard FileFormatVerifier.expectedFormat(for: name) != nil else {
            return FormatInspection(proof: nil, cacheKey: nil)
        }
        let size = identity.info.st_size
        guard size > 0, size <= 64 * 1024 * 1024 else {
            discardFormatFacts()
            return FormatInspection(proof: nil, cacheKey: nil)
        }
        guard let cache = formatFactCache, let generation = TaskOwnership.current?.id else {
            let fields = try FileFormatVerifier.attestation(fileDescriptor: fd, size: size,
                filename: name, onZIPDirectoryParsed: onZIPDirectoryParsed)
            return FormatInspection(proof: fields.flatMap(ArtifactStructureProof.init(fields:)), cacheKey: nil)
        }

        if let cached = cache.proof(generation: generation, path: input.standardizedFileURL.path,
            parentIdentity: parentIdentity.object, fileIdentity: identity.object, fileVersion: identity.version,
            size: size, validatedDigest: validatedDigest) {
            return FormatInspection(proof: cached.1, cacheKey: cached.0)
        }

        let contentDigest = try Self.copyAndHash(fd)
        guard try Self.identity(fd) == identity else {
            cache.discard(path: input.standardizedFileURL.path, generation: generation)
            throw conflict("the file changed while validating its format")
        }
        if let validatedDigest, validatedDigest != contentDigest {
            cache.discard(path: input.standardizedFileURL.path, generation: generation)
            throw conflict("the file digest changed during format validation")
        }
        let fields = try FileFormatVerifier.attestation(fileDescriptor: fd, size: size,
            filename: name, onZIPDirectoryParsed: onZIPDirectoryParsed)
        guard let fields, let proof = ArtifactStructureProof(fields: fields) else {
            cache.discard(path: input.standardizedFileURL.path, generation: generation)
            return FormatInspection(proof: nil, cacheKey: nil)
        }
        return FormatInspection(proof: proof, cacheKey: ArtifactFormatFactCache.VersionKey(
            generation: generation, path: input.standardizedFileURL.path,
            parentIdentity: parentIdentity.object, fileIdentity: identity.object,
            fileVersion: identity.version, size: size, digest: contentDigest,
            validationVersion: ArtifactStructureProof.validationVersion))
    }

    private func retainFormatFacts(_ inspection: FormatInspection) {
        guard let key = inspection.cacheKey, let proof = inspection.proof else { return }
        formatFactCache?.remember(proof, key: key)
    }

    private func discardFormatFacts() {
        guard let cache = formatFactCache, let generation = TaskOwnership.current?.id else { return }
        cache.discard(path: input.standardizedFileURL.path, generation: generation)
    }
    func replace(with data: Data, append: Bool, mustBeAbsent: Bool) throws -> (Int, [String: Any]) {
        let result = try replaceInternal(with: data, append: append, mustBeAbsent: mustBeAbsent,
                                         captureText: false)
        return (result.size, result.fields)
    }

    func replaceCapturingText(with data: Data, append: Bool, mustBeAbsent: Bool)
        throws -> (Int, [String: Any], TextEditSnapshot?) {
        let result = try replaceInternal(with: data, append: append, mustBeAbsent: mustBeAbsent,
                                         captureText: true)
        return (result.size, result.fields, result.textSnapshot)
    }

    private func replaceInternal(with data: Data, append: Bool, mustBeAbsent: Bool, captureText: Bool)
        throws -> (size: Int, fields: [String: Any], textSnapshot: TextEditSnapshot?) {
        try checkParent()
        let initial = try entry(name)
        guard !mustBeAbsent || initial == nil else { throw conflict("the destination must still be absent") }
        guard initial == nil || initial!.regular else { throw conflict("the destination is not a regular file") }
        let original: Int32?
        if initial != nil { original = try openTarget().0 } else { original = nil }
        defer { if let original { close(original) } }
        try hook(.bound)
        let temporary = ".taskpilot-stage-" + UUID().uuidString
        let staged = openat(parent, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard staged >= 0 else { throw Self.systemError("create staged file") }
        var retainDisplaced = false
        var cleanupObject: String?, cleanupVersion: String?
        defer {
            close(staged)
            // Never remove another process's replacement of a staging entry,
            // or a displaced object edited after its final inspection.
            if !retainDisplaced, let actual = try? entry(temporary),
               actual.object == cleanupObject, cleanupVersion == nil || actual.version == cleanupVersion {
                unlinkat(parent, temporary, 0)
            }
        }
        cleanupObject = try Self.identity(staged).object
        var originalHash: String?
        let maximumTextBytes = 128 * 1024
        let expectedFinalSize = (append ? (initial?.info.st_size ?? 0) : 0) + Int64(data.count)
        let maximumTextSize = Int64(maximumTextBytes)
        let canCaptureText = captureText && expectedFinalSize <= maximumTextSize &&
            (initial == nil || (initial?.info.st_size ?? (maximumTextSize + 1)) <= maximumTextSize)
        var originalBytes: Data? = canCaptureText && initial != nil ? Data() : nil
        if let original {
            originalHash = try Self.copyAndHash(original, to: append ? staged : nil, capture: &originalBytes)
            guard try Self.identity(original) == initial else { throw conflict("the original file changed while staging") }
            guard fcopyfile(original, staged, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0 else { throw Self.systemError("preserve file metadata") }
            guard fchmod(staged, initial!.info.st_mode & 0o777) == 0 else { throw Self.systemError("preserve permissions") }
        }
        try Self.write(staged, data)
        guard fsync(staged) == 0 else { throw Self.systemError("flush staged file") }
        let beforeFormat = try Self.identity(staged)
        let stagedSize = beforeFormat.info.st_size
        let stagedFormat = try FileFormatVerifier.attestation(fileDescriptor: staged, size: stagedSize,
            filename: name, onZIPDirectoryParsed: onZIPDirectoryParsed)
        if FileFormatVerifier.expectedFormat(for: name) != nil, stagedFormat == nil {
            let format = FileFormatVerifier.expectedFormat(for: name)!.uppercased()
            throw TaskToolError.invalidAction("The staged \(format) structure could not be verified within supported format and inspection limits")
        }
        let stagedHash = try Self.copyAndHash(staged)
        let stagedIdentity = try Self.identity(staged)
        guard stagedIdentity == beforeFormat else { throw conflict("the staged object changed during artifact validation") }
        try hook(.staged)
        try hook(.beforeCommit)
        try checkParent()
        guard try Self.identity(staged) == stagedIdentity else { throw conflict("the staged object changed") }
        guard try entry(name) == initial else { throw conflict("the destination changed before commit") }
        if let original { guard try Self.identity(original) == initial else { throw conflict("the original object changed before commit") } }
        var delivered = false
        do {
            let destinationIdentityCheck = NativeActionBoundaryPolicy.Check(.destinationIdentity) { _ in
                // This check runs in the shared ordered evaluator, before the
                // receipt changes to dispatched. Keep the same descriptor and
                // entry checks inside the commit below as a final syscall-time
                // race detector after the test/instrumentation hook.
                try self.checkParent()
                guard try self.entry(self.name) == initial, try self.entry(temporary) == stagedIdentity,
                      try Self.identity(staged) == stagedIdentity else {
                    throw self.conflict("the destination or staged object changed before delivery")
                }
                if let original {
                    guard try Self.identity(original) == initial else {
                        throw self.conflict("the original object changed before delivery")
                    }
                }
            }
            try TaskOwnership.commit(policyChecks: [destinationIdentityCheck]) {
                // Pause can suspend acquisition of delivery authority after
                // the outer checks. Recheck both entries under that authority.
                guard try entry(name) == initial, try entry(temporary) == stagedIdentity,
                      try Self.identity(staged) == stagedIdentity else {
                    throw conflict("the destination or staged object changed before delivery")
                }
                try hook(.delivering)
                let flags = initial == nil ? UInt32(RENAME_EXCL) : UInt32(RENAME_SWAP)
                guard renameatx_np(parent, temporary, parent, name, flags) == 0 else { throw conflict("the conditional replacement was rejected") }
                delivered = true
                // An exchange retains the displaced object, allowing detection
                // of a replacement between the last check and the syscall.
                retainDisplaced = initial != nil
            }
            try hook(.committed)
            try checkParent(delivered: true)
            if let initial {
                let displaced = openat(parent, temporary, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard displaced >= 0 else { throw conflict("the displaced object cannot be inspected", delivered: true) }
                defer { close(displaced) }
                let before = try Self.identity(displaced)
                cleanupObject = before.object; cleanupVersion = before.version
                guard before.regular, before.object == initial.object,
                      before.info.st_size == initial.info.st_size, before.info.st_mode == initial.info.st_mode,
                      before.info.st_mtimespec.tv_sec == initial.info.st_mtimespec.tv_sec,
                      before.info.st_mtimespec.tv_nsec == initial.info.st_mtimespec.tv_nsec,
                      before.info.st_flags == initial.info.st_flags,
                      try Self.copyAndHash(displaced) == originalHash,
                      try Self.identity(displaced) == before,
                      try entry(temporary) == before else {
                    throw conflict("a concurrent replacement was detected; displaced data is retained at \(parentURL.appendingPathComponent(temporary).path)", delivered: true)
                }
            }
            let committed = try Self.identity(staged)
            guard committed.object == stagedIdentity.object,
                  try Self.copyAndHash(staged) == stagedHash,
                  try Self.identity(staged) == committed,
                  try entry(name) == committed else { throw conflict("the committed object changed before verification", delivered: true) }
            try hook(.inspected)
            try checkParent(delivered: true)
            guard try Self.identity(staged) == committed, try entry(name) == committed else { throw conflict("the committed destination changed", delivered: true) }
            if let generation = TaskOwnership.current?.id, let stagedFormat,
               let proof = ArtifactStructureProof(fields: stagedFormat),
               let formatFactCache {
                formatFactCache.remember(proof, key: ArtifactFormatFactCache.VersionKey(
                    generation: generation, path: input.standardizedFileURL.path,
                    parentIdentity: parentIdentity.object, fileIdentity: committed.object,
                    fileVersion: committed.version, size: committed.info.st_size, digest: stagedHash,
                    validationVersion: ArtifactStructureProof.validationVersion))
            } else if FileFormatVerifier.expectedFormat(for: name) != nil {
                discardFormatFacts()
            }
            // Only discard the displaced original after all verification has
            // succeeded. A post-delivery conflict preserves it for inspection.
            retainDisplaced = false
            var textSnapshot: TextEditSnapshot?
            if canCaptureText {
                let afterBytes: Data?
                if append, let originalBytes {
                    var combined = originalBytes
                    combined.append(data)
                    afterBytes = combined
                } else if initial == nil || !append {
                    afterBytes = data
                } else {
                    afterBytes = nil
                }
                if let afterBytes, afterBytes.count <= maximumTextBytes,
                   SHA256.hash(data: afterBytes).map({ String(format: "%02x", $0) }).joined() == stagedHash,
                   let afterText = String(data: afterBytes, encoding: .utf8),
                   !afterText.unicodeScalars.contains(where: { $0.value == 0 }),
                   (initial == nil || (originalBytes.flatMap { String(data: $0, encoding: .utf8) } != nil)) {
                    textSnapshot = TextEditSnapshot(
                        beforeData: originalBytes,
                        afterData: afterBytes,
                        beforeVersion: initial?.version,
                        beforeSHA256: originalHash,
                        fileIdentity: committed.object,
                        fileVersion: committed.version,
                        parentIdentity: parentIdentity.object,
                        created: initial == nil
                    )
                }
            }
            let fields = Snapshot(data: Data(), identity: committed, parent: parentIdentity).fields
                .merging(["file_sha256": stagedHash]) { _, new in new }
                .merging(stagedFormat.map { ["file_format": $0] } ?? [:]) { _, new in new }
            return (Int(committed.info.st_size), fields, textSnapshot)
        } catch {
            if error is CancellationError { throw error }
            if delivered { throw conflict(error.localizedDescription + (retainDisplaced ? " Displaced data remains at \(parentURL.appendingPathComponent(temporary).path)" : ""), delivered: true) }
            throw error
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }
}

private func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
}
