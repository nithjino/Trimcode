import ConversionCore
import Foundation
import Synchronization
import Testing
@testable import ConversionRuntime

/// A plan for a real file without FFprobe: the av-basic probe (real FFprobe 9.0.2 output kept
/// with the core tests) normalized against the file's actual identity.
enum QueueFixtures {
    static let toolchain = ToolchainFingerprint(
        ffmpeg: ToolFingerprint(kind: .ffmpeg, resolvedPath: "/fake/ffmpeg", device: 1, inode: 2, size: 3, modificationTimeNanoseconds: 4, versionText: "9.0.2"),
        ffprobe: ToolFingerprint(kind: .ffprobe, resolvedPath: "/fake/ffprobe", device: 1, inode: 5, size: 6, modificationTimeNanoseconds: 7, versionText: "9.0.2")
    )

    static var probeURL: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "ConversionCoreTests/Fixtures/probes/av-basic.json")
    }

    /// `source` must exist (its identity is read); the plan writes to `destination`.
    static func job(source: String, destination: String, name: String? = nil, edit: (inout ConversionDraft.Settings) -> Void = { _ in }) throws -> QueueJob {
        let document = try JSONDecoder().decode(ProbeDocument.self, from: Data(contentsOf: probeURL))
        let asset = try ProbeNormalizer.normalize(document, id: "asset-\(UUID().uuidString)", source: try MediaInspector.identity(of: source))
        var draft = ConversionDraft.make(for: asset, outputDirectory: destination)
        if let name { draft.edit { $0.outputFileName = name } }
        draft.edit(edit)
        guard case .planned(let plan) = Planner.plan(draft, in: Planner.Context(asset: asset, toolchain: toolchain, capabilities: nil),
                                                     planID: UUID().uuidString) else {
            throw PlanningFixtures.Failure("av-basic did not plan")
        }
        return QueueJob(plan: plan, asset: asset, settings: draft.settings,
                        sourceBookmark: try? URL(filePath: source).bookmarkData())
    }
}

/// A scripted attempt: reports preparing and encoding, then waits until released or canceled.
final class ScriptedAttempt: QueueRunnable {
    let plan: ConversionPlan
    let attemptID: String
    let events: AsyncStream<JobEvent>
    private let continuation: AsyncStream<JobEvent>.Continuation
    private let outcome: @Sendable (ConversionPlan, String, Bool) -> JobOutcome
    private let gate = Mutex<(open: Bool, canceled: Bool, waiter: CheckedContinuation<Void, Never>?)>((false, false, nil))

    init(plan: ConversionPlan, attemptID: String, holds: Bool, outcome: @escaping @Sendable (ConversionPlan, String, Bool) -> JobOutcome) {
        self.plan = plan
        self.attemptID = attemptID
        self.outcome = outcome
        (events, continuation) = AsyncStream.makeStream(of: JobEvent.self)
        if !holds { gate.withLock { $0.open = true } }
    }

    func run() async -> JobOutcome {
        continuation.yield(.stage(.preparing))
        continuation.yield(.stage(.encoding))
        await withCheckedContinuation { waiter in
            let resume = gate.withLock { state -> Bool in
                if state.open { return true }
                state.waiter = waiter
                return false
            }
            if resume { waiter.resume() }
        }
        let result = outcome(plan, attemptID, gate.withLock { $0.canceled })
        continuation.yield(.finished(result))
        continuation.finish()
        return result
    }

    func release() {
        let waiter = gate.withLock { state -> CheckedContinuation<Void, Never>? in
            state.open = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    func cancel() {
        gate.withLock { $0.canceled = true }
        release()
    }
}

/// Creates scripted attempts and remembers them in launch order.
final class AttemptFactory: Sendable {
    let holds: Bool
    let outcome: @Sendable (ConversionPlan, String, Bool) -> JobOutcome
    private let made = Mutex<[ScriptedAttempt]>([])

    init(holds: Bool = true, outcome: @escaping @Sendable (ConversionPlan, String, Bool) -> JobOutcome = AttemptFactory.complete) {
        self.holds = holds
        self.outcome = outcome
    }

    var attempts: [ScriptedAttempt] { made.withLock { $0 } }

    var make: ConversionQueue.JobFactory {
        { plan, attemptID, _ in
            let attempt = ScriptedAttempt(plan: plan, attemptID: attemptID, holds: self.holds, outcome: self.outcome)
            self.made.withLock { $0.append(attempt) }
            return attempt
        }
    }

    static let complete: @Sendable (ConversionPlan, String, Bool) -> JobOutcome = { plan, attemptID, canceled in
        if canceled { return .canceled(CancellationReport(stage: .encoding, cleanedUp: true)) }
        return .completed(PublishedOutput(path: plan.outputDirectory + "/" + plan.outputFileName, size: 1, duration: nil,
                                          attemptID: attemptID, renamedForCollision: false, cancelArrivedDuringPublication: false))
    }

    static func failing(_ kind: JobFailure.Kind) -> @Sendable (ConversionPlan, String, Bool) -> JobOutcome {
        { _, attemptID, _ in
            .failed(JobFailure(kind: kind, message: "failed", recovery: "", diagnostics: JobDiagnostics(
                stage: .preparing, attemptID: attemptID, toolVersion: nil, arguments: [], exitStatus: nil,
                standardErrorTail: "", mismatches: [], cleanup: "")))
        }
    }
}

/// Polls an async condition until it holds or the deadline passes.
func eventually(_ seconds: Double = 5, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation,
                _ condition: () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(20))
    }
    Issue.record(comment ?? "condition not met within \(seconds) s", sourceLocation: sourceLocation)
}

extension ConversionQueue {
    func state(_ id: String) -> QueueJob.State? { snapshot.jobs.first { $0.id == id }?.state }
    func job(_ id: String) -> QueueJob? { snapshot.jobs.first { $0.id == id } }
}
