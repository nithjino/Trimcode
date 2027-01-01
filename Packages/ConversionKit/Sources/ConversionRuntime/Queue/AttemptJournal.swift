import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Synchronization

/// What one attempt has created on disk, written before each step that creates or moves
/// files (specification section 9.3). After an abnormal termination, recovery reads it to
/// decide what the attempt owned, whether its child might still be running, and whether
/// publication already happened. Journals are evidence, never authority to signal a process.
public struct AttemptJournal: Sendable, Hashable, Codable {
    public static let currentSchemaVersion = 1

    public enum Stage: String, Sendable, Hashable, Codable {
        case preparing, encoding, verifying, publishing, published
        /// A checked but oversize result kept for the person's decision (M7); never cleaned up
        /// while its job still offers it.
        case held
    }

    /// A launched child, identified by PID *and* start time so a reused PID is never mistaken for it.
    public struct ChildIdentity: Sendable, Hashable, Codable {
        public var processID: Int32
        public var startSeconds: UInt64
        public var startMicroseconds: UInt64
        public var executable: String
        /// Linux only: start times there count from boot, so they mean nothing after a restart.
        public var bootID: String?

        public init(processID: Int32, startSeconds: UInt64, startMicroseconds: UInt64, executable: String, bootID: String? = nil) {
            self.processID = processID
            self.startSeconds = startSeconds
            self.startMicroseconds = startMicroseconds
            self.executable = executable
            self.bootID = bootID
        }
    }

    /// A file's identity; an atomic rename keeps it, so a published file is recognizable.
    public struct FileIdentity: Sendable, Hashable, Codable {
        public var device: UInt64
        public var inode: UInt64
        public var size: Int64

        public init(device: UInt64, inode: UInt64, size: Int64) {
            self.device = device
            self.inode = inode
            self.size = size
        }

        /// `nil` when nothing (or a symlink) is at `path`.
        public static func of(_ path: String) -> FileIdentity? {
            guard let status = FileStatus(path: path, followSymlinks: false), status.isRegularFile else { return nil }
            return FileIdentity(device: status.device, inode: status.inode, size: status.size)
        }

        /// Same file (size may grow while a child writes; identity is device and inode).
        public func isSameFile(as other: FileIdentity) -> Bool {
            device == other.device && inode == other.inode
        }
    }

    public var schemaVersion: Int
    public var attemptID: String
    public var jobID: String
    public var stage: Stage
    public var stagingDirectory: String?
    public var stagedOutput: String?
    /// Directory and name reserved for the result.
    public var reservedPath: String?
    /// Other files the attempt creates in staging (two-pass statistics).
    public var ownedFiles: [String]?
    public var child: ChildIdentity?
    /// Recorded just before publication.
    public var stagedFile: FileIdentity?
    /// Recorded just after a successful no-replace rename.
    public var publishedPath: String?
    public var updated: Date

    public init(attemptID: String, jobID: String, stage: Stage = .preparing) {
        schemaVersion = Self.currentSchemaVersion
        self.attemptID = attemptID
        self.jobID = jobID
        self.stage = stage
        updated = Date()
    }
}

/// Process liveness from evidence (PID plus start time), without ever signalling anything.
public enum ProcessLiveness: Sendable, Hashable {
    /// No process has that PID, or the PID now belongs to a different (later) process.
    case exited
    /// A process with the same PID and start time exists.
    case running
    /// The process could not be examined; treat it as possibly running.
    case unverifiable

    #if os(Linux)
    public static func identity(of processID: Int32, executable: String) -> AttemptJournal.ChildIdentity? {
        guard case .success(let text) = read("/proc/\(processID)/stat"), let start = start(inStat: text) else { return nil }
        return AttemptJournal.ChildIdentity(processID: processID, startSeconds: start.seconds, startMicroseconds: start.microseconds,
                                            executable: executable, bootID: bootID())
    }

    public static func of(_ child: AttemptJournal.ChildIdentity) -> ProcessLiveness {
        guard child.processID > 0 else { return .exited }
        if let recorded = child.bootID {
            guard let current = bootID() else { return .unverifiable }
            guard recorded == current else { return .exited }
        }
        switch read("/proc/\(child.processID)/stat") {
        case .success(let text):
            guard let start = start(inStat: text) else { return .unverifiable }
            return start.seconds == child.startSeconds && start.microseconds == child.startMicroseconds ? .running : .exited
        case .failure(let error):
            return error.code == .ENOENT || error.code == .ESRCH ? .exited : .unverifiable
        }
    }

    /// When the process started, since boot, from `/proc/<pid>/stat`: field 22, in clock ticks.
    /// The name (field 2) can itself contain spaces and brackets, so counting starts after the last `)`.
    static func start(inStat text: String) -> (seconds: UInt64, microseconds: UInt64)? {
        guard let end = text.lastIndex(of: ")") else { return nil }
        let fields = text[text.index(after: end)...].split(whereSeparator: \.isWhitespace) // Starts at field 3.
        guard fields.count > 19, let ticks = UInt64(fields[19]) else { return nil }
        let rate = UInt64(max(sysconf(Int32(_SC_CLK_TCK)), 1))
        return (ticks / rate, ticks % rate * 1_000_000 / rate)
    }

    private static func bootID() -> String? {
        (try? read("/proc/sys/kernel/random/boot_id").get())?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Files in `/proc` report no size; both of these fit in one page.
    private static func read(_ path: String) -> Result<String, POSIXError> {
        func failure() -> Result<String, POSIXError> { .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return failure() }
        defer { close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = Glibc.read(descriptor, &buffer, buffer.count)
        guard count >= 0 else { return failure() }
        return .success(String(decoding: buffer[..<count], as: UTF8.self))
    }
    #else
    public static func identity(of processID: Int32, executable: String) -> AttemptJournal.ChildIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return AttemptJournal.ChildIdentity(processID: processID, startSeconds: info.pbi_start_tvsec,
                                            startMicroseconds: info.pbi_start_tvusec, executable: executable)
    }

    public static func of(_ child: AttemptJournal.ChildIdentity) -> ProcessLiveness {
        guard child.processID > 0 else { return .exited }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(child.processID, PROC_PIDTBSDINFO, 0, &info, size)
        if result == size {
            let same = info.pbi_start_tvsec == child.startSeconds && info.pbi_start_tvusec == child.startMicroseconds
            return same ? .running : .exited
        }
        // proc_pidinfo reports ESRCH for a missing PID; anything else leaves the question open.
        // (No kill(pid, 0) probe: nothing is ever sent to a recovered PID.)
        return errno == ESRCH ? .exited : .unverifiable
    }
    #endif
}

/// Journals live as one small JSON file per attempt; unreadable ones are moved aside for
/// inspection rather than guessed at (specification section 9.1).
public struct JournalStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    var quarantine: URL { directory.appending(path: "Unreadable", directoryHint: .isDirectory) }

    private func file(_ attemptID: String) -> URL {
        directory.appending(path: Self.safeName(attemptID) + ".json")
    }

    static func safeName(_ attemptID: String) -> String {
        String(attemptID.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" })
    }

    public func write(_ journal: AttemptJournal) throws {
        try VersionedJSON.write(journal, to: file(journal.attemptID))
    }

    public func remove(_ attemptID: String) {
        try? FileManager.default.removeItem(at: file(attemptID))
    }

    /// One attempt's journal, or `nil` when it is missing or unreadable (left in place).
    public func load(_ attemptID: String) -> AttemptJournal? {
        (try? Data(contentsOf: file(attemptID))).flatMap { try? Self.decode($0).get() }
    }

    private static func decode(_ data: Data) -> Result<AttemptJournal, VersionedJSON.Problem> {
        VersionedJSON.decode(AttemptJournal.self, from: data, current: AttemptJournal.currentSchemaVersion)
    }

    /// All readable journals, plus the names of unreadable ones (already moved aside).
    public func loadAll() -> (journals: [AttemptJournal], unreadable: [String]) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        var journals: [AttemptJournal] = []
        var unreadable: [String] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = directory.appending(path: name)
            if let data = try? Data(contentsOf: url), let journal = try? Self.decode(data).get() {
                journals.append(journal)
            } else {
                try? FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: true)
                try? FileManager.default.moveItem(at: url, to: quarantine.appending(path: "\(UUID().uuidString)-\(name)"))
                unreadable.append(name)
            }
        }
        return (journals, unreadable)
    }
}

/// The running attempt's journal: every update is written before the step it describes.
public final class AttemptJournalWriter: Sendable {
    private let store: JournalStore
    private let state: Mutex<AttemptJournal>

    public init(store: JournalStore, journal: AttemptJournal) throws {
        self.store = store
        state = Mutex(journal)
        try store.write(journal)
    }

    public var current: AttemptJournal { state.withLock { $0 } }

    /// Applies and writes the change; returns whether it is durable. A stale journal is not
    /// automatically "more conservative" (one missing a launched child lets recovery clean up
    /// around a live process), so callers must act on `false` before the step it describes:
    /// the attempt stops instead of launching, publishing, or holding a file it can't account for.
    @discardableResult
    public func update(_ change: (inout AttemptJournal) -> Void) -> Bool {
        let journal = state.withLock { journal -> AttemptJournal in
            change(&journal)
            journal.updated = Date()
            return journal
        }
        do {
            try store.write(journal)
            return true
        } catch {
            return false
        }
    }
}
