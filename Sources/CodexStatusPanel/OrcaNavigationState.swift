import Darwin
import Foundation

// The lock inode is also the durable authority. pending.json is a mirror, never absence-as-permission.
// A sibling anchor binds both directory and lock inodes. Losing all three is indistinguishable from first use.
final class OrcaNavigationLease {
    struct Takeover: Codable {
        let generation: String
        let uptime: TimeInterval
        let bootSession: String
    }
    struct Record: Codable {
        let version: Int
        let operation: String
        let phase: String
        var takeover: Takeover? = nil
    }
    private struct Anchor: Codable, Equatable {
        let directoryDevice: String
        let directoryInode: String
        let lockDevice: String
        let lockInode: String
    }
    enum Failure: Error, Equatable { case busy, unavailable, revoked, superseded }
    let directory: URL
    let operation = UUID().uuidString.lowercased()
    private let descriptor: Int32
    private let anchorFD: Int32
    private let anchorDevice: dev_t
    private let anchorInode: ino_t
    private let exclusiveOperation: Bool
    private let stateLock = NSRecursiveLock()
    private var stateLockDepth = 0
    private var acceptedTakeover: String?
    private let directoryFD: Int32
    private let parentFD: Int32
    private let name: String
    private let identity: Anchor

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodexStatusPanel/OrcaNavigation", isDirectory: true)
    }

    init(directory: URL = OrcaNavigationLease.defaultDirectory, exclusiveOperation: Bool = true) throws {
        self.directory = directory
        self.exclusiveOperation = exclusiveOperation
        name = directory.lastPathComponent
        guard !["", ".", ".."].contains(name) else { throw Failure.unavailable }
        let parent = directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let parentDescriptor = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard parentDescriptor >= 0 else { throw Failure.unavailable }
        var dirDescriptor: Int32 = -1
        var lockDescriptor: Int32 = -1
        var anchorDescriptor: Int32 = -1
        var initialized = false
        defer {
            if !initialized {
                if anchorDescriptor >= 0 { Darwin.close(anchorDescriptor) }
                if lockDescriptor >= 0 { Darwin.close(lockDescriptor) }
                if dirDescriptor >= 0 { Darwin.close(dirDescriptor) }
                Darwin.close(parentDescriptor)
            }
        }
        try Self.validate(parentDescriptor, directory: true)
        guard mkdirat(parentDescriptor, name, 0o700) == 0 || errno == EEXIST else { throw Failure.unavailable }
        dirDescriptor = openat(parentDescriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard dirDescriptor >= 0 else { throw Failure.unavailable }
        try Self.validate(dirDescriptor, directory: true)
        lockDescriptor = openat(dirDescriptor, "operation.lock", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        let fresh = lockDescriptor >= 0
        if !fresh { lockDescriptor = openat(dirDescriptor, "operation.lock", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard lockDescriptor >= 0 else { throw Failure.unavailable }
        try Self.validate(lockDescriptor)
        guard !exclusiveOperation || flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK || errno == EAGAIN ? Failure.busy : Failure.unavailable
        }
        var dirInfo = stat(), lockInfo = stat()
        guard fstat(dirDescriptor, &dirInfo) == 0, fstat(lockDescriptor, &lockInfo) == 0 else { throw Failure.unavailable }
        let expected = Anchor(directoryDevice: String(dirInfo.st_dev), directoryInode: String(dirInfo.st_ino),
                              lockDevice: String(lockInfo.st_dev), lockInode: String(lockInfo.st_ino))
        let anchorName = name + ".anchor"
        if let anchorData = try Self.read(at: parentDescriptor, name: anchorName) {
            guard !fresh, try JSONDecoder().decode(Anchor.self, from: anchorData) == expected else { throw Failure.unavailable }
        } else {
            // An existing unanchored lock is recognized legacy/partial state; never silently initialize it.
            guard fresh, try Self.read(at: dirDescriptor, name: "pending.json") == nil else { throw Failure.unavailable }
            let anchorFD = openat(parentDescriptor, anchorName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard anchorFD >= 0 else { throw Failure.unavailable }
            defer { Darwin.close(anchorFD) }
            try Self.write(try JSONEncoder().encode(expected), to: anchorFD)
            guard fsync(parentDescriptor) == 0 else { throw Failure.unavailable }
        }
        anchorDescriptor = openat(parentDescriptor, anchorName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard anchorDescriptor >= 0 else { throw Failure.unavailable }
        try Self.validate(anchorDescriptor)
        var anchorInfo = stat()
        guard fstat(anchorDescriptor, &anchorInfo) == 0 else { throw Failure.unavailable }
        anchorFD = anchorDescriptor
        anchorDevice = anchorInfo.st_dev
        anchorInode = anchorInfo.st_ino
        descriptor = lockDescriptor
        directoryFD = dirDescriptor
        parentFD = parentDescriptor
        identity = expected
        initialized = true // From here Swift runs deinit on a throwing initializer; avoid a second close in defer.
        try withStateLock {
            if fresh { try saveRecord(Record(version: 3, operation: operation, phase: "ready"), mirror: true) }
            acceptedTakeover = try record()?.takeover?.generation
        }
    }

    private static func validate(_ fd: Int32, directory: Bool = false) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
    }

    private static func read(_ fd: Int32) throws -> Data {
        try validate(fd)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0, info.st_size <= 1024 else { throw Failure.unavailable }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        guard pread(fd, &bytes, bytes.count, 0) == bytes.count else { throw Failure.unavailable }
        return Data(bytes)
    }

    private static func read(at directory: Int32, name: String) throws -> Data? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 { if errno == ENOENT { return nil }; throw Failure.unavailable }
        defer { Darwin.close(fd) }
        return try read(fd)
    }

    private static func write(_ data: Data, to fd: Int32) throws {
        let written = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, data.count, 0) }
        guard written == data.count, ftruncate(fd, off_t(data.count)) == 0, fsync(fd) == 0 else { throw Failure.unavailable }
    }

    private func validateIdentity() throws {
        var dirInfo = stat(), lockInfo = stat(), anchorInfo = stat()
        guard fstatat(parentFD, name + ".anchor", &anchorInfo, AT_SYMLINK_NOFOLLOW) == 0,
              anchorInfo.st_mode & S_IFMT == S_IFREG, anchorInfo.st_dev == anchorDevice, anchorInfo.st_ino == anchorInode,
              fstatat(parentFD, name, &dirInfo, AT_SYMLINK_NOFOLLOW) == 0,
              fstatat(directoryFD, "operation.lock", &lockInfo, AT_SYMLINK_NOFOLLOW) == 0,
              dirInfo.st_mode & S_IFMT == S_IFDIR, lockInfo.st_mode & S_IFMT == S_IFREG,
              identity == Anchor(directoryDevice: String(dirInfo.st_dev), directoryInode: String(dirInfo.st_ino),
                                 lockDevice: String(lockInfo.st_dev), lockInode: String(lockInfo.st_ino)),
              let data = try Self.read(at: parentFD, name: name + ".anchor"),
              try JSONDecoder().decode(Anchor.self, from: data) == identity else { throw Failure.unavailable }
    }

    // The existing immutable anchor inode is the short cross-process mutex, including the final permit write.
    // operation.lock's long lock still prevents simultaneous automatic operations; manual revocation bypasses only that long lock.
    func withStateLock<T>(_ body: () throws -> T) throws -> T {
        stateLock.lock(); defer { stateLock.unlock() }
        if stateLockDepth == 0 {
            guard flock(anchorFD, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        }
        stateLockDepth += 1
        defer {
            stateLockDepth -= 1
            if stateLockDepth == 0 { _ = flock(anchorFD, LOCK_UN) }
        }
        try validateIdentity()
        return try body()
    }

    private func decodeRecord(_ data: Data) throws -> Record {
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard [2, 3].contains(record.version), UUID(uuidString: record.operation) != nil,
              ["ready", "dispatchUnknown", "responded", "notSent"].contains(record.phase) else { throw Failure.unavailable }
        if let takeover = record.takeover {
            guard record.version == 3, UUID(uuidString: takeover.generation) != nil,
                  UUID(uuidString: takeover.bootSession) != nil, takeover.uptime.isFinite, takeover.uptime >= 0 else { throw Failure.unavailable }
        }
        return record
    }

    func record() throws -> Record? {
        try withStateLock { try decodeRecord(Self.read(descriptor)) }
    }

    func prepare() throws -> Bool {
        try withStateLock {
            let summary = try record()!
            if let data = try Self.read(at: directoryFD, name: "pending.json") {
                let mirror = try decodeRecord(data)
                // A terminal certificate for this SAME operation can explain a stale unknown mirror.
                // A ready summary or another operation's terminal certificate cannot erase that evidence.
                if mirror.phase == "dispatchUnknown",
                   !(summary.operation == mirror.operation && ["responded", "notSent"].contains(summary.phase)) { return false }
            }
            return summary.phase != "dispatchUnknown"
        }
    }

    private func saveRecord(_ record: Record, mirror: Bool) throws {
        try validateIdentity()
        let data = try JSONEncoder().encode(record)
        try Self.write(data, to: descriptor)
        guard mirror else { return }
        let temporary = "phase-" + operation + ".json"
        let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(fd); _ = unlinkat(directoryFD, temporary, 0) }
        try Self.write(data, to: fd)
        guard renameat(directoryFD, temporary, directoryFD, "pending.json") == 0, fsync(directoryFD) == 0 else { throw Failure.unavailable }
        try validateIdentity()
    }

    private func save(_ phase: String) throws {
        let current = try record()!
        var replaceMirror = true
        if let data = try Self.read(at: directoryFD, name: "pending.json") {
            let mirror = try decodeRecord(data)
            // This call's terminal proof cannot retire another operation's unexplained unknown witness.
            replaceMirror = mirror.phase != "dispatchUnknown" || mirror.operation == operation
        }
        try saveRecord(Record(version: 3, operation: operation, phase: phase, takeover: current.takeover), mirror: replaceMirror)
    }

    func markUnknown(onWrite: () -> Void = {}) throws {
        try withStateLock {
            guard try prepare() else { throw Failure.unavailable }
            if let data = try Self.read(at: directoryFD, name: "pending.json"),
               try decodeRecord(data).phase == "dispatchUnknown" {
                // prepare proved this old witness terminal. Retire that stale copy before replacing its certificate.
                try saveRecord(try record()!, mirror: true)
            }
            onWrite() // Only an actual local journal write attempt can justify a pre-grant notSent certificate.
            try save("dispatchUnknown")
        }
    }
    func markNotSent() throws {
        try commitTerminal("notSent")
    }
    func markResponded() throws {
        try commitTerminal("responded")
    }
    private func commitTerminal(_ phase: String) throws {
        try withStateLock {
            guard let current = try record(), current.operation == operation,
                  current.phase == "dispatchUnknown" || current.phase == phase else { throw Failure.unavailable }
            // Re-read and merge under the short lock. Repeated terminal commits also repair a stale mirror.
            try save(phase)
        }
    }

    private static let bootSession: String? = {
        var length = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &length, nil, 0) == 0, length > 1, length < 128 else { return nil }
        var bytes = [CChar](repeating: 0, count: length)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0 else { return nil }
        let value = String(cString: bytes)
        return UUID(uuidString: value) == nil ? nil : value
    }()

    func withPermit<T>(budget: OrcaNavigationBudget, _ body: () throws -> T) throws -> T {
        try withStateLock {
            let current = try record()!
            guard current.takeover?.generation == acceptedTakeover else { throw Failure.revoked }
            if let takeover = current.takeover {
                guard let boot = Self.bootSession else { throw Failure.unavailable }
                if takeover.bootSession == boot && budget.start <= takeover.uptime { throw Failure.revoked }
            }
            return try body()
        }
    }

    func revokeBeforeManual(clickUptime: TimeInterval, token: String = UUID().uuidString.lowercased()) throws -> String {
        try withStateLock {
            guard let boot = Self.bootSession, let current = try record(),
                  UUID(uuidString: token) != nil, clickUptime.isFinite, clickUptime >= 0 else { throw Failure.unavailable }
            if let latest = current.takeover, latest.bootSession == boot {
                if latest.generation == token && latest.uptime == clickUptime { return token }
                guard clickUptime > latest.uptime else { throw Failure.superseded }
            }
            let takeover = Takeover(generation: token, uptime: clickUptime, bootSession: boot)
            // Preserve the current operation/phase and any contradictory mirror; revocation never retires unknown.
            try saveRecord(Record(version: 3, operation: current.operation, phase: current.phase, takeover: takeover), mirror: false)
            return takeover.generation
        }
    }

    func afterRevocation<T>(_ generation: String, _ body: () throws -> T) throws -> T {
        try withStateLock {
            guard try record()?.takeover?.generation == generation else { throw Failure.superseded }
            return try body()
        }
    }

    func reconcile(_ result: OrcaNavigationResult) -> OrcaNavigationResult {
        do {
            guard let record = try record() else { throw Failure.unavailable }
            if record.phase != "dispatchUnknown", try !prepare() {
                return OrcaNavigationResult(outcome: "mutationPending", mutationUncertain: true)
            }
            guard record.phase != "ready" else { return result }
            guard record.operation == operation else {
                // A previous terminal summary is not evidence that this operation obtained a permit.
                if record.phase == "dispatchUnknown" { return OrcaNavigationResult(outcome: "mutationPending", mutationUncertain: true) }
                return result
            }
            var reconciled = result
            reconciled.requestSent = record.phase != "notSent"
            reconciled.mutationUncertain = record.phase == "dispatchUnknown"
            reconciled.activationStage = record.phase
            if record.phase == "responded" {
                reconciled.outcome = "responded"
                reconciled.verification = "host-rpc-response;ui-unconfirmed"
            }
            return reconciled
        } catch { return OrcaNavigationResult(outcome: "stateUnavailable", mutationUncertain: true) }
    }

    deinit {
        if exclusiveOperation { _ = flock(descriptor, LOCK_UN) }
        Darwin.close(anchorFD); Darwin.close(descriptor); Darwin.close(directoryFD); Darwin.close(parentFD)
    }
}

final class OrcaNavigationOwner {
    enum Failure: Error { case cancelled }
    let operation = UUID().uuidString.lowercased()
    private let lock = NSLock()
    private var cancelled = false
    // Separate from cancellation: UI cancellation never waits on filesystem work.
    private let terminalLock = NSLock()
    private var terminal: (lease: OrcaNavigationLease?, operation: String, phase: String, committed: Bool)?
    private var terminalConflict = false
    var hasPendingTerminal: Bool {
        terminalLock.lock(); defer { terminalLock.unlock() }
        return terminal.map { !$0.committed } ?? false
    }
    func receiveTerminal(_ phase: String, lease: OrcaNavigationLease) throws {
        terminalLock.lock(); defer { terminalLock.unlock() }
        guard ["responded", "notSent"].contains(phase), !terminalConflict else { throw OrcaNavigationLease.Failure.unavailable }
        if let terminal {
            guard terminal.operation == lease.operation, terminal.phase == phase else {
                terminalConflict = true
                throw OrcaNavigationLease.Failure.unavailable
            }
        } else { terminal = (lease, lease.operation, phase, false) }
    }
    @discardableResult
    func commitTerminal() throws -> Bool {
        terminalLock.lock(); defer { terminalLock.unlock() }
        guard !terminalConflict else { throw OrcaNavigationLease.Failure.unavailable }
        guard let receipt = terminal, !receipt.committed else { return true }
        guard let lease = receipt.lease else { throw OrcaNavigationLease.Failure.unavailable }
        if receipt.phase == "responded" { try lease.markResponded() }
        else { try lease.markNotSent() }
        terminal = (nil, receipt.operation, receipt.phase, true) // Release long lease only after both syncs.
        return true
    }
    var pendingResult: OrcaNavigationResult? {
        terminalLock.lock(); defer { terminalLock.unlock() }
        guard let receipt = terminal, !receipt.committed else { return nil }
        return OrcaNavigationResult(outcome: "terminalPending", requestSent: receipt.phase == "responded",
            mutationUncertain: true, activationStage: "terminalPending")
    }
    func reconcileTerminal(_ result: OrcaNavigationResult) -> OrcaNavigationResult {
        terminalLock.lock(); let receipt = terminal; terminalLock.unlock()
        if let pending = pendingResult { return pending }
        guard let receipt, receipt.committed else { return result }
        var result = result
        result.requestSent = receipt.phase == "responded"
        result.mutationUncertain = false
        result.activationStage = receipt.phase
        if receipt.phase == "responded" {
            result.outcome = "responded"
            result.verification = "host-rpc-response;ui-unconfirmed"
        }
        return result
    }
    var isCurrent: Bool { lock.lock(); defer { lock.unlock() }; return !cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func grant(_ write: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw Failure.cancelled }
        try write() // only the bounded nonblocking permit write; never fsync while holding the UI cancellation lock
    }
}

struct OrcaNavigationBudget {
    let start: TimeInterval
    private let now: () -> TimeInterval
    private let deadlineUptime: TimeInterval?
    init(start: TimeInterval = ProcessInfo.processInfo.systemUptime,
         deadlineUptime: TimeInterval? = nil,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.start = start; self.now = now; self.deadlineUptime = deadlineUptime
    }
    var elapsed: TimeInterval { max(0, now() - start) }
    var remaining: TimeInterval { max(0, min(20 - elapsed, deadlineUptime.map { $0 - now() } ?? .greatestFiniteMagnitude)) }
    var readRemaining: TimeInterval { max(0, min(12 - elapsed, remaining - 2)) }
}

// stdin/stdout are a private, per-child protocol. No permit can be obtained from a dead parent (EOF).
// Grant is the linearization point: its unknown journal is durable first, and cancellation serializes with it.
final class OrcaNavigationWire {
    let operation: String
    let budget: OrcaNavigationBudget
    let owner: OrcaNavigationOwner
    let lease: OrcaNavigationLease?
    let mayMutate: Bool
    private(set) var granted = false
    private var terminalAckPending = false

    // Called by the runner on its navigation queue, also after cancellation/child exit.
    func flushTerminal(write: (Data) throws -> Void) throws {
        guard terminalAckPending else { return }
        do { try owner.commitTerminal() }
        catch { return } // Keep the receipt and long lease; bounded runner retries, then GUI recovery owns it.
        var data = try JSONSerialization.data(withJSONObject: ["operation": operation, "allow": true]); data.append(10)
        terminalAckPending = false // A failed ACK cannot undo the durable terminal.
        try write(data)
    }

    init(operation: String, budget: OrcaNavigationBudget, owner: OrcaNavigationOwner,
         lease: OrcaNavigationLease?, mayMutate: Bool) {
        self.operation = operation; self.budget = budget; self.owner = owner
        self.lease = lease; self.mayMutate = mayMutate
    }

    func handle(_ frame: [String: Any], write: (Data) throws -> Void) throws {
        guard frame["operation"] as? String == operation, frame["_panelControl"] as? Int == 2,
              let action = frame["action"] as? String else { throw OrcaNavigationLease.Failure.unavailable }
        func send(_ object: [String: Any]) throws {
            var object = object; object["operation"] = operation
            var data = try JSONSerialization.data(withJSONObject: object); data.append(10)
            try write(data)
        }
        func deadlines() throws -> [String: Any] {
            guard let stamp = frame["atNanoseconds"] as? String, let childNow = UInt64(stamp),
                  budget.readRemaining > 0, budget.remaining > 2 else { throw OrcaNavigationLease.Failure.unavailable }
            // childNow was sampled BEFORE this handler. Translating using our later remaining time
            // can only shorten the deadline, including parent pauses and child cold startup.
            let read = childNow.addingReportingOverflow(UInt64(max(0, budget.readRemaining * 1_000_000_000)))
            let total = childNow.addingReportingOverflow(UInt64(max(0, budget.remaining * 1_000_000_000)))
            guard !read.overflow, !total.overflow else { throw OrcaNavigationLease.Failure.unavailable }
            return ["allow": true, "readDeadlineNanos": String(read.partialValue), "deadlineNanos": String(total.partialValue)]
        }
        if ["notSent", "responded"].contains(action) {
            guard granted, let lease else { throw OrcaNavigationLease.Failure.unavailable }
            try owner.receiveTerminal(action, lease: lease)
            terminalAckPending = true
            try flushTerminal(write: write)
            return
        }
        guard ["clock", "dispatch"].contains(action) else { throw OrcaNavigationLease.Failure.unavailable }
        var marked = false
        do {
            guard owner.isCurrent else { throw OrcaNavigationOwner.Failure.cancelled }
            _ = try deadlines()
            func grant() throws {
                if action == "dispatch" {
                    guard mayMutate, !granted, let lease else { throw OrcaNavigationLease.Failure.unavailable }
                    try lease.markUnknown { marked = true }
                }
                try owner.grant {
                    let reply = try deadlines()
                    try send(reply)
                    if action == "dispatch" { granted = true }
                }
            }
            if action == "dispatch", let lease { try lease.withPermit(budget: budget, grant) }
            else if action == "dispatch" { throw OrcaNavigationLease.Failure.unavailable }
            else { try grant() }
        } catch {
            if marked && !granted, let lease {
                try? owner.receiveTerminal("notSent", lease: lease)
                _ = try? owner.commitTerminal()
            }
            let code: String
            if !owner.isCurrent || (error as? OrcaNavigationLease.Failure) == .revoked { code = "cancelled" }
            else if budget.readRemaining <= 0 || budget.remaining <= 2 { code = "timedOut" }
            else { code = "stateUnavailable" }
            try send(["allow": false, "code": code])
        }
    }
}
