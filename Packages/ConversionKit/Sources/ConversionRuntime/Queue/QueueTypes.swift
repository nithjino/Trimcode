import ConversionCore
import Foundation

/// One queued conversion: a frozen plan plus what is needed to explain, relink, or re-plan it
/// (specification sections 7.2, 9.2). Durable intent and results only; no processes, tasks,
/// or handles are ever saved.
public struct QueueJob: Sendable, Hashable, Codable, Identifiable {
    public enum State: Sendable, Hashable, Codable {
        case queued
        case running(JobStage)
        case completed(PublishedOutput)
        case failed(JobFailure)
        case canceled(CancellationReport)
        /// The app stopped while this job was active (found at the next launch).
        case interrupted(Interruption)
    }

    public let id: String
    /// Immutable once queued; only an explicit relink or re-plan replaces it as a whole.
    public private(set) var plan: ConversionPlan
    /// The inspected source the plan was made from (for relinking and re-planning).
    public private(set) var asset: MediaAsset
    /// The draft settings the plan was made from (for re-planning with new tools).
    public let settings: ConversionDraft.Settings
    /// Finds the source after it was moved (file bookmark; unsandboxed, so not security-scoped).
    public var sourceBookmark: Data?
    /// `nil` on Linux, where Foundation has no bookmarks.
    public static func bookmark(_ url: URL) -> Data? {
        #if os(Linux)
        nil
        #else
        try? url.bookmarkData()
        #endif
    }
    public internal(set) var state: State
    /// Every attempt this job has started, oldest first. Retries add a new one.
    public internal(set) var attempts: [String]
    public let added: Date
    public internal(set) var finished: Date?

    public init(id: String = UUID().uuidString, plan: ConversionPlan, asset: MediaAsset, settings: ConversionDraft.Settings,
                sourceBookmark: Data? = nil, added: Date = Date()) {
        self.id = id
        self.plan = plan
        self.asset = asset
        self.settings = settings
        self.sourceBookmark = sourceBookmark
        state = .queued
        attempts = []
        self.added = added
    }

    public var sourceName: String { plan.source.fileName }

    public var isQueued: Bool { state == .queued }
    public var isInterrupted: Bool { if case .interrupted = state { true } else { false } }

    public var isRunning: Bool {
        if case .running = state { true } else { false }
    }

    /// Completed, failed, or canceled.
    public var isFinished: Bool {
        switch state {
        case .completed, .failed, .canceled: true
        case .queued, .running, .interrupted: false
        }
    }

    /// A finished result larger than its target, kept until the person decides (M7).
    public var heldOutput: HeldOutput? {
        if case .failed(let failure) = state { failure.held } else { nil }
    }

    /// History that may be cleared or pruned without asking: nothing is waiting for a decision (D60).
    public var isClearable: Bool { isFinished && heldOutput == nil }

    mutating func replace(plan: ConversionPlan, asset: MediaAsset) {
        self.plan = plan
        self.asset = asset
    }
}

/// Why an interrupted job stopped and what recovery found (specification section 9.3).
public struct Interruption: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable {
        /// Unfinished work was removed; restart from the beginning.
        case stopped
        /// A child from the earlier session may still be running; its files are left alone.
        case stillRunning
        /// Publication had already happened; the file can be checked and kept.
        case outputFound
    }

    public var kind: Kind
    public var stage: JobStage?
    public var attemptID: String?
    public var processID: Int32?
    public var outputPath: String?
    public var outputFile: AttemptJournal.FileIdentity?
    /// What recovery did, in plain language.
    public var detail: String

    public init(kind: Kind, stage: JobStage?, attemptID: String?, processID: Int32? = nil, outputPath: String? = nil,
                outputFile: AttemptJournal.FileIdentity? = nil, detail: String) {
        self.kind = kind
        self.stage = stage
        self.attemptID = attemptID
        self.processID = processID
        self.outputPath = outputPath
        self.outputFile = outputFile
        self.detail = detail
    }
}

/// Something recovery or loading reports to the person (not tied to a single job, or in addition to it).
public struct RecoveryNote: Sendable, Hashable, Identifiable {
    public let id = UUID()
    public var message: String
    public var detail: String?

    public init(_ message: String, detail: String? = nil) {
        self.message = message
        self.detail = detail
    }

    public static func == (lhs: RecoveryNote, rhs: RecoveryNote) -> Bool {
        lhs.message == rhs.message && lhs.detail == rhs.detail
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(message)
        hasher.combine(detail)
    }
}

/// The saved queue (schema-versioned; section 9.3).
public struct QueueSnapshot: Sendable, Hashable, Codable {
    /// 2: edits gained `blurs` and `normalizeLoudness` (decision D29).
    public static let currentSchemaVersion = 5

    public var schemaVersion: Int
    public var jobs: [QueueJob]
    public var paused: Bool

    public init(jobs: [QueueJob], paused: Bool) {
        schemaVersion = Self.currentSchemaVersion
        self.jobs = jobs
        self.paused = paused
    }
}

/// Stores the queue as one JSON file, written atomically. Unreadable, older-than-supported or
/// newer files are moved aside (never overwritten) and reported; readable jobs inside a file
/// with a few unreadable ones are kept.
public struct QueueStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var file: URL { directory.appending(path: "Queue.json") }

    public struct Loaded: Sendable {
        public var jobs: [QueueJob]
        public var paused: Bool
        public var notes: [RecoveryNote]
    }

    public func load() -> Loaded {
        var data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return Loaded(jobs: [], paused: false, notes: [])
        } catch {
            data = Data() // Not readable now: set aside below like a damaged file, never overwritten.
        }
        // Migrations run oldest first. A job that can't be read is left out without losing the others.
        if let version = (try? JSONDecoder().decode(SchemaVersion.self, from: data))?.schemaVersion, version < QueueSnapshot.currentSchemaVersion,
           let migrated = Self.migrate(data) {
            data = migrated
        }
        struct Lossy: Decodable {
            var jobs: [Entry]
            var paused: Bool?
        }
        struct Entry: Decodable {
            var job: QueueJob?
            init(from decoder: any Decoder) throws { job = try? QueueJob(from: decoder) }
        }
        let lossy: Lossy
        switch VersionedJSON.decode(Lossy.self, from: data, current: QueueSnapshot.currentSchemaVersion, oldest: 1) {
        case .success(let decoded):
            lossy = decoded
        case .failure(.unreadable):
            let kept = setAside("unreadable")
            return Loaded(jobs: [], paused: false, notes: [RecoveryNote(
                "The saved queue could not be read, so the queue starts empty.",
                detail: kept.map { "The unreadable file was kept at \($0)." })])
        case .failure(.newer(let version)):
            let kept = setAside("newer-v\(version)")
            return Loaded(jobs: [], paused: false, notes: [RecoveryNote(
                "The saved queue was made by a newer version of Trimcode, so it was not loaded.",
                detail: kept.map { "It was kept unchanged at \($0)." })])
        case .failure(.older(let version)):
            let kept = setAside("old-v\(version)")
            return Loaded(jobs: [], paused: false, notes: [RecoveryNote(
                "The saved queue uses a format this version can't migrate, so the queue starts empty.",
                detail: kept.map { "It was kept unchanged at \($0)." })])
        }
        let jobs = lossy.jobs.compactMap(\.job)
        var notes: [RecoveryNote] = []
        let dropped = lossy.jobs.count - jobs.count
        if dropped > 0 {
            let kept = setAside("partly-unreadable", copy: true)
            notes.append(RecoveryNote(
                dropped == 1 ? "One saved conversion could not be read and was left out."
                             : "\(dropped) saved conversions could not be read and were left out.",
                detail: kept.map { "A copy of the saved queue was kept at \($0)." }))
        }
        return Loaded(jobs: jobs, paused: lossy.paused ?? false, notes: notes)
    }

    /// Version 1 → 2 added `blurs` and `normalizeLoudness` (D29); 2 → 3 added `joinedClips` and
    /// `joined` (D34); 3 → 4 added `toneMapHDR` (D41). Recipes and timelines have `fadeAudio`.
    /// Version 4 → 5 gives blur and image layers an empty list of position keys (D45).
    static func migrate(_ data: Data) -> Data? {
        func migrate(_ value: Any) -> Any {
            if let array = value as? [Any] { return array.map(migrate) }
            guard var object = value as? [String: Any] else { return value }
            for (key, child) in object { object[key] = migrate(child) }
            if object["fadeAudio"] is Bool {
                if object["blurs"] == nil { object["blurs"] = [Any]() }
                if object["normalizeLoudness"] == nil { object["normalizeLoudness"] = false }
                if object["joinedClips"] == nil { object["joinedClips"] = [Any]() }
                if object["joined"] == nil { object["joined"] = [Any]() }
                if object["toneMapHDR"] == nil { object["toneMapHDR"] = false }
            }
            if object["keyframes"] == nil, object["x"] != nil, object["strength"] != nil || object["imageWidth"] != nil {
                object["keyframes"] = [Any]()
            }
            return object
        }
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        root = migrate(root) as? [String: Any] ?? root
        root["schemaVersion"] = QueueSnapshot.currentSchemaVersion
        return try? JSONSerialization.data(withJSONObject: root)
    }

    public func save(_ snapshot: QueueSnapshot) throws {
        try VersionedJSON.write(snapshot, to: file)
    }

    /// Moves (or copies) the current file to `Queue-<reason>-<date>.json`; returns the new path.
    private func setAside(_ reason: String, copy: Bool = false) -> String? {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let target = directory.appending(path: "Queue-\(reason)-\(stamp)-\(UUID().uuidString.prefix(8)).json")
        do {
            if copy {
                try FileManager.default.copyItem(at: file, to: target)
            } else {
                try FileManager.default.moveItem(at: file, to: target)
            }
            return target.path(percentEncoded: false)
        } catch {
            return nil
        }
    }
}
