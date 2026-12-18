import ConversionCore
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import ConversionRuntime

/// M6 acceptance against real FFmpeg (specification section 12, M6): identical suggested names
/// publish distinct verified outputs, and a "crash" at every attempt window recovers without
/// overwriting outputs, duplicating success, or touching a child that is still running.
///
/// A crash is simulated by freezing the first queue at a checkpoint (its attempt blocks, exactly
/// as if the app had stopped there, while its FFmpeg child keeps running) and starting a second
/// queue on the same saved state, as a relaunch would.
@Suite(
    "Queue integration",
    .integrationFixtures,
    .timeLimit(.minutes(5))
)
struct QueueIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()

    func queue(support: URL, service: ToolchainService, checkpoint: (@Sendable (JobCheckpoint) -> Void)? = nil) -> ConversionQueue {
        let area = OutputArea(minimumFreeBytes: 1)
        return ConversionQueue(store: QueueStore(directory: support), journals: JournalStore(directory: support.appending(path: "Attempts")),
                               outputArea: area) {
            [runner] plan, attemptID, journal in
            ConversionJob(plan: plan, attemptID: attemptID, runner: runner, toolchain: service, outputArea: area,
                          journal: journal, checkpoint: checkpoint)
        }
    }

    func job(source: String, destination: String, service: ToolchainService) async throws -> QueueJob {
        let snapshot = await service.validatedSnapshot()
        let asset = try await MediaInspector(runner: runner).inspect(path: source, ffprobePath: tools.ffprobePath, assetID: UUID().uuidString)
        let draft = ConversionDraft.make(for: asset, outputDirectory: destination)
        guard case .planned(let plan) = Planner.plan(draft, in: Planner.Context(asset: asset, toolchain: snapshot.fingerprint,
                                                                                capabilities: snapshot.capabilities?.capabilities),
                                                     planID: UUID().uuidString) else {
            throw PlanningFixtures.Failure("not planned")
        }
        return QueueJob(plan: plan, asset: asset, settings: draft.settings, sourceBookmark: try? URL(filePath: source).bookmarkData())
    }

    func check(_ path: String, _ expected: ExpectedOutput) async throws(CancellationError) -> [String]? {
        try await OutputCheck.problems(path: path, expected: expected, assetID: "check", ffmpegPath: tools.ffmpegPath,
                                   ffprobePath: tools.ffprobePath, runner: runner)
    }

    @Test func identicalSuggestedNamesPublishDistinctVerifiedOutputs() async throws {
        let scratch = try Scratch()
        let destination = scratch.path("Out")
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        let source = scratch.path("clip.mp4")
        try FileManager.default.copyItem(atPath: PlanningFixtures.path("av-basic"), toPath: source)
        let service = await toolchain()
        let support = scratch.root.appending(path: "Support")
        let queue = queue(support: support, service: service)
        await queue.start()
        await queue.setPaused(true)
        let first = try await job(source: source, destination: destination, service: service)
        let second = try await job(source: source, destination: destination, service: service)
        #expect(first.plan.outputFileName == second.plan.outputFileName, "both suggest clip-converted.mp4")
        await queue.enqueue(first)
        await queue.enqueue(second)
        await queue.setPaused(false)

        await eventually(120, "both conversions finish") { await queue.snapshot.jobs.allSatisfy(\.isFinished) }
        let outputs = await queue.snapshot.jobs.compactMap { job -> PublishedOutput? in
            if case .completed(let output) = job.state { output } else { nil }
        }
        #expect(outputs.map(\.fileName) == ["clip-converted.mp4", "clip-converted-2.mp4"])
        for output in outputs {
            #expect(try await check(output.path, first.plan.expected) == nil, "\(output.fileName) passes the final check")
        }
        #expect(files(destination) == ["clip-converted-2.mp4", "clip-converted.mp4"], "no staging left behind")
        #expect(files(support.appending(path: "Attempts").path(percentEncoded: false)).isEmpty, "finished attempts leave no journal")
        // The saved queue agrees.
        let saved = QueueStore(directory: support).load().jobs
        #expect(saved.map(\.state) == (await queue.snapshot.jobs).map(\.state))
        await runner.waitForAll()
    }

    /// Every crash window of a single-pass attempt (`betweenPasses` belongs to two-pass plans, M7).
    @Test(arguments: [JobCheckpoint.preparing, .encoding, .verifying, .publishing, .published])
    func crashAtEveryWindowRecoversSafely(_ checkpoint: JobCheckpoint) async throws {
        let scratch = try Scratch()
        let destination = scratch.path("Out")
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        // Encoding needs a child that is still running when the "relaunch" looks.
        let source = checkpoint == .encoding ? try await longSource(scratch, seconds: 30) : scratch.path("clip.mp4")
        if checkpoint != .encoding { try FileManager.default.copyItem(atPath: PlanningFixtures.path("av-basic"), toPath: source) }
        let service = await toolchain()
        let support = scratch.root.appending(path: "Support")
        let queued = try await job(source: source, destination: destination, service: service)
        // Someone else's file already has the suggested name: it must never be replaced.
        let theirs = destination + "/" + queued.plan.outputFileName
        try Data("someone else's file".utf8).write(to: URL(filePath: theirs))
        let theirHash = try sha256(theirs)

        let gate = DispatchSemaphore(value: 0)
        let reached = Mutex(false)
        let frozen = queue(support: support, service: service) { point in
            guard point == checkpoint else { return }
            reached.withLock { $0 = true }
            gate.wait() // The "app" stops here.
        }
        await frozen.start()
        await frozen.enqueue(queued)
        await eventually(60, "the attempt reaches \(checkpoint)") { reached.withLock { $0 } }

        // Relaunch on the saved state.
        let relaunched = queue(support: support, service: service)
        let notes = await relaunched.start()
        let state = await relaunched.state(queued.id)
        guard case .interrupted(let interruption)? = state else {
            Issue.record("expected an interrupted job, found \(String(describing: state))")
            frozen.releaseForTeardown(gate, job: queued.id)
            return
        }
        #expect(await relaunched.snapshot.paused == false, "nothing was waiting, so the queue is not paused")
        #expect(notes.isEmpty, "no orphan notes: the job owns its attempt")
        let staging = files(destination).filter { $0.hasPrefix(".VideoConverter-") }

        switch checkpoint {
        case .encoding:
            #expect(interruption.kind == .stillRunning && interruption.processID != nil)
            #expect(staging.count == 1, "a running child's staging data is left alone")
        case .preparing, .verifying, .publishing:
            #expect(interruption.kind == .stopped, "\(interruption.detail)")
            #expect(staging.isEmpty, "unfinished files removed")
            #expect(files(destination) == [queued.plan.outputFileName], "nothing published")
        case .betweenPasses:
            Issue.record("not a single-pass window")
        case .published:
            #expect(interruption.kind == .outputFound)
            let found = try #require(interruption.outputPath)
            #expect(found == destination + "/" + OutputNaming.candidate(queued.plan.outputFileName, number: 2))
            let adopted = await relaunched.adopt(queued.id) { path, expected throws(CancellationError) in try await check(path, expected) }
            guard case .adopted(let output) = adopted else { Issue.record("adopt: \(adopted)"); break }
            #expect(output.path == found)
            let completed = await relaunched.snapshot.jobs.filter { if case .completed = $0.state { true } else { false } }
            #expect(completed.count == 1, "exactly one success")
            #expect(files(destination).filter { !$0.hasPrefix(".") }.count == 2, "theirs and the one output; no duplicate")
        }
        #expect(try sha256(theirs) == theirHash, "the existing file is never overwritten")

        // Unfreeze: cancel the old attempt, then let it continue so its child exits.
        await frozen.cancel(queued.id)
        gate.signal()
        await frozen.shutdown()
        await runner.waitForAll()
        if checkpoint == .encoding {
            await relaunched.recheck()
            if case .interrupted(let later)? = await relaunched.state(queued.id) {
                #expect(later.kind == .stopped, "once the child has exited it is an ordinary interruption")
            }
            #expect(files(destination).filter { $0.hasPrefix(".VideoConverter-") }.isEmpty)
            #expect(files(destination) == [queued.plan.outputFileName])
        }
    }
}

extension ConversionQueue {
    /// Test teardown after a failed expectation: never leave a blocked attempt or child behind.
    nonisolated func releaseForTeardown(_ gate: DispatchSemaphore, job: String) {
        Task {
            await cancel(job)
            gate.signal()
        }
    }
}
