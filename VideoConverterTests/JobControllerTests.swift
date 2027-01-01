import ConversionCore
import ConversionRuntime
import Foundation
import Testing
#if os(Linux)
@testable import Trimcode
#endif

@Suite("Job controller")
@MainActor
struct JobControllerTests {
    private func controller(_ support: URL) -> (JobController, AppLog) {
        let queue = ConversionQueue(store: QueueStore(directory: support), journals: nil, outputArea: OutputArea()) { _, _, _ in fatalError("the queue is paused") }
        let controller = JobController(queue: queue)
        let log = AppLog()
        controller.logger = LogSink(store: log)
        return (controller, log)
    }

    private func job(_ name: String, in scratch: AppTestSupport.Scratch) throws -> QueueJob {
        func tool(_ kind: ToolKind) -> ToolFingerprint {
            ToolFingerprint(kind: kind, resolvedPath: "/fake/\(kind.executableName)", device: 1, inode: 2, size: 3, modificationTimeNanoseconds: 4, versionText: "9.0.2")
        }
        let asset = AppTestSupport.asset(path: try scratch.video(name).path(percentEncoded: false), id: name)
        let draft = ConversionDraft.make(for: asset, outputDirectory: scratch.root.path(percentEncoded: false))
        let context = Planner.Context(asset: asset, toolchain: ToolchainFingerprint(ffmpeg: tool(.ffmpeg), ffprobe: tool(.ffprobe)), capabilities: nil)
        guard case .planned(let plan) = Planner.plan(draft, in: context, planID: name) else { throw CocoaError(.featureUnsupported) }
        return QueueJob(plan: plan, asset: asset, settings: draft.settings, sourceBookmark: nil)
    }

    /// Each job is logged once when it is added, and restored jobs are not logged again.
    @Test func theLogHasNewJobsAndNotRestoredOnes() async throws {
        let scratch = try AppTestSupport.Scratch()
        let support = scratch.root.appending(path: "Support")
        let (first, log) = controller(support)
        await first.start(maximumRunning: 1)
        await first.queue.setPaused(true)
        await AppTestSupport.eventually { first.paused }
        let jobs = [try job("a.mp4", in: scratch), try job("b.mp4", in: scratch)]
        first.enqueue(jobs)
        await AppTestSupport.eventually { await first.queue.snapshot.jobs.count == 2 }
        for job in jobs { first.cancel(job.id) }
        await AppTestSupport.eventually { log.entries.count { $0.message.hasPrefix("Canceled") } == 2 }
        #expect(log.entries.count { $0.message.hasPrefix("Queued") } == 2)

        let (second, secondLog) = controller(support)
        await second.start(maximumRunning: 1)
        await AppTestSupport.eventually { second.history.count == 2 }
        try await Task.sleep(for: .milliseconds(100)) // Entries arrive in their own main-actor tasks.
        #expect(secondLog.entries.isEmpty)
    }

    /// An attempt that ends at once with a result larger than its target.
    private struct OversizeAttempt: QueueRunnable {
        let outcome: JobOutcome
        let events: AsyncStream<JobEvent>

        init() {
            let json = """
                {"kind": "oversize", "message": "larger", "recovery": "",
                 "diagnostics": {"stage": "verifying", "attemptID": "a", "arguments": [], "standardErrorTail": "", "mismatches": [], "cleanup": ""},
                 "held": {"attemptID": "a", "stagingDirectory": "/nowhere", "path": "/nowhere/output.mp4", "bytes": 2, "targetBytes": 1}}
                """
            let outcome = JobOutcome.failed(try! JSONDecoder().decode(JobFailure.self, from: Data(json.utf8)))
            self.outcome = outcome
            events = AsyncStream { $0.yield(.finished(outcome)); $0.finish() }
        }

        func run() async -> JobOutcome { outcome }
        func cancel() {}
    }

    /// D60: removing or retrying a job that holds a larger-than-target file asks first.
    @Test func aHeldFileIsNeverDeletedWithoutAsking() async throws {
        let scratch = try AppTestSupport.Scratch()
        let queue = ConversionQueue(store: nil, journals: nil, outputArea: OutputArea()) { _, _, _ in OversizeAttempt() }
        let controller = JobController(queue: queue)
        await controller.start(maximumRunning: 1)
        let job = try job("a.mp4", in: scratch)
        controller.enqueue(job)
        await AppTestSupport.eventually { controller.job(job.id)?.heldOutput != nil }

        controller.retry(job.id)
        #expect(controller.pendingDiscard?.jobIDs == [job.id] && controller.pendingDiscard?.retries == true)
        controller.pendingDiscard = nil
        controller.remove(job.id)
        let discard = try #require(controller.pendingDiscard)
        #expect(!discard.retries)
        #expect(await queue.snapshot.jobs.count == 1, "nothing happens until it is confirmed")
        controller.discardHeld(discard)
        await AppTestSupport.eventually { controller.jobs.isEmpty }
    }

    @Test func longWaitsAreShownInHours() {
        #expect([30, 90, 3_570, 7_200, 10_860].map(JobSummary.remainingText)
                == ["less than a minute left", "about 2 min left", "about 1 hr left", "about 2 hr left", "about 3 hr 1 min left"])
    }
}
