import Darwin
import Foundation

/// Two independent, optimistic stores: GUI-owned rules and agent-owned checkpoints.
/// Atomic replacement makes a concurrent read see either complete revision.
public struct AutomationStore: Sendable {
    public let directory: URL
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Phonto/automation", isDirectory: true)
    }

    public init(directory: URL) { self.directory = directory }
    public init(rootURL: URL) { self.directory = rootURL }

    /// The Rust maintenance writer publishes this marker while holding the
    /// same rules lease used below. Once accepted, another manager must not
    /// save a new schedule or register a helper against resources being removed.
    /// Reads and the explicit stop/drain control path remain available.
    func requireNoMaintenance() throws {
        // Preserve the store's no-follow path validation and unsafePath error
        // before applying the separate maintenance admission policy. This walk
        // is read-only, including when the automation directory is absent.
        if let descriptor = try openDirectory(create: false) { close(descriptor) }
        let marker = directory.deletingLastPathComponent().appendingPathComponent("maintenance.json")
        try UninstallFiles.rejectSymlinks(marker)
        guard try !UninstallFiles.entryExists(marker) else {
            throw BackendFailure(code: "maintenance_required",
                message: "Phonto uninstallation is unfinished. Complete it or recover its uncommitted transaction before changing automatic switching.")
        }
    }

    /// Short admission for explicit new control work. Release this rules lease
    /// before awaiting an agent acknowledgment or any backend subprocess.
    func withNewWorkAdmission<T>(_ operation: () throws -> T) throws -> T {
        try requireNoMaintenance()
        return try withLock("rules.lock") { _ in
            try requireNoMaintenance()
            return try operation()
        }
    }

    public func loadRules() throws -> AutomationDocument? {
        guard let fd = try openDirectory(create: false) else { return nil }
        defer { close(fd) }
        return try decodeRules(read("rules.json", directoryFD: fd))
    }

    /// A short synchronous registration boundary. Do not await, save rules, or
    /// request another rules lease from inside this callback.
    public func withRulesSnapshot<T>(expected: AutomationDocument?, operation: () throws -> T) throws -> T {
        try requireNoMaintenance()
        return try withLock("rules.lock") { fd in
            try requireNoMaintenance()
            guard try decodeRules(read("rules.json", directoryFD: fd)) == expected else {
                throw AutomationStoreError.revisionConflict
            }
            return try operation()
        }
    }

    /// A reviewed multi-step manager operation may hold this lease across its
    /// backend execution and natural drainage. Acquire the manual writer barrier first;
    /// do not register/stop the helper or call saveRules inside this scope.
    /// Cancellation never releases the lease before the operation returns.
    /// Only an explicit, verified compensation may restore the original rule baselines.
    @MainActor
    public func withRulesTransaction<T>(expected: AutomationDocument?,
        operation: @MainActor (AutomationRulesTransaction) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        try requireNoMaintenance()
        let lease = try acquireLock("rules.lock")
        defer { lease.release() }
        try requireNoMaintenance()
        try validateRulesLease(lease)
        let original = try decodeRules(read("rules.json", directoryFD: lease.directoryFD))
        guard original == expected else { throw AutomationStoreError.revisionConflict }
        let transaction = AutomationRulesTransaction(original: original) { document, snapshot, now in
            try self.validateRulesLease(lease)
            try self.requireNoMaintenance()
            guard try self.decodeRules(self.read("rules.json", directoryFD: lease.directoryFD)) == snapshot else {
                throw AutomationStoreError.revisionConflict
            }
            if let document {
                return try self.saveNormalizedRules(self.normalizedRules(document), replacing: snapshot,
                                                   directoryFD: lease.directoryFD, now: now)
            }
            // A verified failure compensates exactly one save made under this
            // same lease. Preserve the original scheduling baseline, but consume
            // a new revision so an observer of the intermediate state is stale.
            guard var rollback = original, let snapshot,
                  snapshot.revision == (try self.nextRevision(rollback.revision)) else {
                throw AutomationStoreError.revisionConflict
            }
            rollback.revision = try self.nextRevision(snapshot.revision)
            return try self.persistRules(rollback, directoryFD: lease.directoryFD)
        }
        defer { transaction.finish() }
        return try await operation(transaction)
    }

    /// Stop-intent publication shares the configuration lease with registration
    /// so a new disable cannot be deleted by a concurrent explicit enable.
    func withRulesLease<T>(operation: () throws -> T) throws -> T {
        try withLock("rules.lock") { _ in try operation() }
    }

    public func loadRuntime() throws -> AutomationRuntime? {
        guard let fd = try openDirectory(create: false) else { return nil }
        defer { close(fd) }
        return try decodeRuntime(read("runtime.json", directoryFD: fd))
    }

    @discardableResult
    public func saveRules(_ document: AutomationDocument, expectedRevision: UInt64?,
                          now: Date = Date()) throws -> AutomationDocument {
        try requireNoMaintenance()
        let normalized = try normalizedRules(document)
        return try withLock("rules.lock") { fd in
            try requireNoMaintenance()
            let existing = try decodeRules(read("rules.json", directoryFD: fd))
            try checkRevision(existing?.revision, expected: expectedRevision)
            return try saveNormalizedRules(normalized, replacing: existing, directoryFD: fd, now: now)
        }
    }

    private func normalizedRules(_ document: AutomationDocument) throws -> AutomationDocument {
        var normalized = document
        if !normalized.globalEnabled || normalized.alignmentRequest?.presetID != normalized.activePresetID {
            normalized.alignmentRequest = nil
        }
        try normalized.validate()
        return normalized
    }

    private func saveNormalizedRules(_ normalized: AutomationDocument, replacing existing: AutomationDocument?,
                                     directoryFD: Int32, now: Date) throws -> AutomationDocument {
        var updated = normalized
        updated.revision = try nextRevision(existing?.revision)
        // Baselines are enforced here as well as in the editor. Merely saving or
        // reordering existing rules must never replay an earlier occurrence.
        if existing == nil || (!existing!.globalEnabled && updated.globalEnabled)
            || existing?.activePresetID != updated.activePresetID {
            updated.activatedAt = now
        } else {
            updated.activatedAt = existing!.activatedAt
        }
        let locationChangesSchedule = Self.locationChangesSchedule(from: existing, to: updated)
        let oldRules = Dictionary(uniqueKeysWithValues: (existing?.presets.flatMap(\.rules) ?? []).map { ($0.id, $0) })
        for presetIndex in updated.presets.indices {
            for index in updated.presets[presetIndex].rules.indices {
                updated.presets[presetIndex].rules[index].targetID = UUID(uuidString: updated.presets[presetIndex].rules[index].targetID)!.uuidString
                let rule = updated.presets[presetIndex].rules[index]
                if let old = oldRules[rule.id], old.trigger == rule.trigger,
                   UUID(uuidString: old.targetID) == UUID(uuidString: rule.targetID) {
                    updated.presets[presetIndex].rules[index].activatedAt = old.activatedAt
                } else {
                    updated.presets[presetIndex].rules[index].activatedAt = now
                }
                // Only changes affecting solar calculation or fallback
                // eligibility establish a new baseline for every preset.
                if locationChangesSchedule, rule.trigger.isSolar {
                    updated.presets[presetIndex].rules[index].activatedAt = now
                }
            }
        }
        return try persistRules(updated, directoryFD: directoryFD)
    }

    private func persistRules(_ updated: AutomationDocument, directoryFD: Int32) throws -> AutomationDocument {
        try updated.validate()
        let bytes = try encoder().encode(updated)
        // Date's reference epoch and the wire's millisecond epoch can round
        // differently below a microsecond. Return the exact persisted value
        // so a later unrelated save does not invent a location change.
        let canonical = try decoder().decode(AutomationDocument.self, from: bytes)
        try write(bytes, name: "rules.json", directoryFD: directoryFD)
        return canonical
    }

    private static func locationChangesSchedule(from existing: AutomationDocument?, to updated: AutomationDocument) -> Bool {
        guard let existing else { return true }
        guard existing.autoUpdateLocation == updated.autoUpdateLocation,
              existing.location?.latitude == updated.location?.latitude,
              existing.location?.longitude == updated.location?.longitude,
              existing.location?.timeZoneIdentifier == updated.location?.timeZoneIdentifier else { return true }
        // Saved/manual mode accepts valid coordinates without a freshness gate.
        // Automatic mode also uses source/time to decide fallback eligibility.
        return updated.autoUpdateLocation && (existing.location?.source != updated.location?.source
            || existing.location?.capturedAt != updated.location?.capturedAt)
    }

    @discardableResult
    public func saveRuntime(_ runtime: AutomationRuntime, expectedRevision: UInt64?,
                            now: Date = Date()) throws -> AutomationRuntime {
        try runtime.validate()
        return try withLock("runtime.lock") { fd in
            let existing = try decodeRuntime(read("runtime.json", directoryFD: fd))
            try checkRevision(existing?.revision, expected: expectedRevision)
            var updated = runtime
            updated.revision = try nextRevision(existing?.revision)
            updated.updatedAt = now
            updated.recentResults = Array(updated.recentResults.suffix(20))
            let bytes = try encoder().encode(updated)
            let canonical = try decoder().decode(AutomationRuntime.self, from: bytes)
            try write(bytes, name: "runtime.json", directoryFD: fd)
            return canonical
        }
    }

    private func checkRevision(_ current: UInt64?, expected: UInt64?) throws {
        if let current {
            guard expected == current else { throw AutomationStoreError.revisionConflict }
        } else if expected != nil && expected != 0 {
            throw AutomationStoreError.revisionConflict
        }
    }

    private func nextRevision(_ revision: UInt64?) throws -> UInt64 {
        let (next, overflow) = (revision ?? 0).addingReportingOverflow(1)
        guard !overflow else { throw AutomationStoreError.invalidDocument("Automation revision overflow.") }
        return next
    }

    private func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }

    private func decodeRules(_ data: Data?) throws -> AutomationDocument? {
        guard let data else { return nil }
        return try decodeValidated(AutomationDocument.self, from: data)
    }

    private func decodeRuntime(_ data: Data?) throws -> AutomationRuntime? {
        guard let data else { return nil }
        return try decodeValidated(AutomationRuntime.self, from: data)
    }

    /// Both model decoders validate the stored version and their complete
    /// invariants before returning. Do not parse or validate that tree twice.
    private func decodeValidated<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try decoder().decode(type, from: data) }
        catch let error as DecodingError {
            // Preserve the former header/syntax error categories on failure,
            // including JSONSerialization's treatment of root fragments.
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["version"] as? Int != nil else {
                throw AutomationStoreError.invalidDocument("Missing automation document version.")
            }
            throw error
        }
    }

    private func openDirectory(create: Bool) throws -> Int32? {
        guard directory.isFileURL, directory.path.hasPrefix("/") else { throw AutomationStoreError.unsafePath }
        var components = directory.path.split(separator: "/").map(String.init)
        guard !components.isEmpty, !components.contains(where: { $0 == "." || $0 == ".." || $0.contains("\0") }) else {
            throw AutomationStoreError.unsafePath
        }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ioError() }
        var transferred = false
        defer { if !transferred { close(fd) } }

        // macOS exposes these two root-owned aliases. Accept only their exact
        // standard targets, then walk /private itself without following links.
        // Never canonicalize an arbitrary ancestor with resolvingSymlinksInPath.
        if let first = components.first, first == "var" || first == "tmp" {
            var alias = stat()
            if fstatat(fd, first, &alias, AT_SYMLINK_NOFOLLOW) == 0, alias.st_mode & S_IFMT == S_IFLNK {
                var target = [UInt8](repeating: 0, count: Int(PATH_MAX))
                let count = readlinkat(fd, first, &target, target.count)
                guard alias.st_uid == 0, count > 0, count < target.count else { throw AutomationStoreError.unsafePath }
                let path = String(decoding: target.prefix(count), as: UTF8.self)
                guard path == "private/\(first)" || path == "/private/\(first)" else { throw AutomationStoreError.unsafePath }
                components.insert("private", at: 0)
            }
        }

        // Hold each parent descriptor across mkdirat/openat. A racing rename or
        // symlink replacement cannot redirect the next lookup into another tree.
        for component in components {
            var child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if child < 0, errno == ENOENT, create {
                guard mkdirat(fd, component, 0o700) == 0 || errno == EEXIST else { throw ioError() }
                child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard child >= 0 else {
                if !create && errno == ENOENT { return nil }
                if errno == ELOOP || errno == ENOTDIR { throw AutomationStoreError.unsafePath }
                throw ioError()
            }
            close(fd)
            fd = child
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid() else {
            throw AutomationStoreError.unsafePath
        }
        transferred = true
        return fd
    }

    private struct DirectoryLease {
        let directoryFD: Int32
        let lockFD: Int32
        func release() {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
            close(directoryFD)
        }
    }

    private func acquireLock(_ name: String) throws -> DirectoryLease {
        guard let directoryFD = try openDirectory(create: true) else { throw AutomationStoreError.unsafePath }
        var transferred = false
        defer { if !transferred { close(directoryFD) } }
        let fd = openat(directoryFD, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == ELOOP { throw AutomationStoreError.unsafePath }
            throw ioError()
        }
        defer { if !transferred { close(fd) } }
        try requireRegularFile(fd)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw AutomationStoreError.lockUnavailable }
        transferred = true
        return DirectoryLease(directoryFD: directoryFD, lockFD: fd)
    }

    private func withLock<T>(_ name: String, operation: (Int32) throws -> T) throws -> T {
        let lease = try acquireLock(name)
        defer { lease.release() }
        return try operation(lease.directoryFD)
    }

    private func validateRulesLease(_ lease: DirectoryLease) throws {
        try requireRegularFile(lease.lockFD)
        guard let currentDirectory = try openDirectory(create: false) else { throw AutomationStoreError.unsafePath }
        defer { close(currentDirectory) }
        var heldDirectory = stat(), current = stat(), heldLock = stat(), namedLock = stat()
        guard fstat(lease.directoryFD, &heldDirectory) == 0, fstat(currentDirectory, &current) == 0,
              heldDirectory.st_dev == current.st_dev, heldDirectory.st_ino == current.st_ino,
              fstat(lease.lockFD, &heldLock) == 0,
              fstatat(currentDirectory, "rules.lock", &namedLock, AT_SYMLINK_NOFOLLOW) == 0,
              namedLock.st_mode & S_IFMT == S_IFREG,
              heldLock.st_dev == namedLock.st_dev, heldLock.st_ino == namedLock.st_ino else {
            throw AutomationStoreError.unsafePath
        }
    }

    private func requireRegularFile(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            throw AutomationStoreError.unsafePath
        }
    }

    private func read(_ name: String, directoryFD: Int32) throws -> Data? {
        let fd = openat(directoryFD, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw AutomationStoreError.unsafePath }
            throw ioError()
        }
        defer { close(fd) }
        try requireRegularFile(fd)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw ioError()
            }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= byteLimit(for: name) else {
                throw AutomationStoreError.invalidDocument("Automation document exceeds the size limit.")
            }
        }
    }

    private func write(_ data: Data, name: String, directoryFD: Int32) throws {
        guard data.count <= byteLimit(for: name) else {
            throw AutomationStoreError.invalidDocument("Automation document exceeds the size limit.")
        }
        let temporary = ".\(name).\(UUID().uuidString).tmp"
        let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ioError() }
        defer {
            close(fd)
            _ = unlinkat(directoryFD, temporary, 0)
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ioError() }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw ioError() }
        guard renameat(directoryFD, temporary, directoryFD, name) == 0 else { throw ioError() }
        // Flush the directory entry as well as the contents before returning success.
        guard fsync(directoryFD) == 0 else { throw ioError() }
    }

    private func byteLimit(for name: String) -> Int {
        name == "rules.json" ? 4_194_304 : 1_048_576
    }

    private func ioError() -> AutomationStoreError {
        .io(String(cString: strerror(errno)))
    }
}

/// Restricted save authority for a single held rules lease. Keeping this object
/// after the async scope ends does not keep the lease or permit another save.
@MainActor
public final class AutomationRulesTransaction {
    public private(set) var snapshot: AutomationDocument?
    private var saveDocument: ((AutomationDocument?, AutomationDocument?, Date) throws -> AutomationDocument)?

    fileprivate init(original: AutomationDocument?,
                     save: @escaping (AutomationDocument?, AutomationDocument?, Date) throws -> AutomationDocument) {
        snapshot = original; saveDocument = save
    }

    @discardableResult
    public func save(_ document: AutomationDocument, now: Date = Date()) throws -> AutomationDocument {
        guard let saveDocument else { throw AutomationStoreError.io("The automation rules transaction has ended.") }
        let saved = try saveDocument(document, snapshot, now)
        snapshot = saved
        return saved
    }

    public func compensateVerifiedFailure() throws {
        guard let saveDocument else { throw AutomationStoreError.revisionConflict }
        snapshot = try saveDocument(nil, snapshot, Date())
        self.saveDocument = nil
    }

    fileprivate func finish() { saveDocument = nil }
}
