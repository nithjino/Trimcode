import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import ConversionRuntime

/// Attempt lifecycle with fake tools (code review 2026-11-09): journal writes that must precede
/// a step, and cancellation that must reach every helper the attempt runs.
@Suite("Conversion job lifecycle", .timeLimit(.minutes(1)))
struct ConversionJobLifecycleTests {
    /// R02: when the journal can't record what the attempt created, nothing is launched and the
    /// attempt removes its files instead of continuing unrecorded.
    @Test func aJournalWriteFailureBeforeEncodingStopsTheAttempt() async throws {
        let harness = try await FakeJobHarness(probe: "exit 1")
        let attempts = harness.journals.directory.path(percentEncoded: false)
        let (job, _) = try harness.job { point in
            if point == .preparing { chmod(attempts, 0o500) } // Writes into the journal folder now fail.
        }
        defer { chmod(attempts, 0o700) }
        let outcome = await job.run()
        guard case .failed(let failure) = outcome else {
            Issue.record("expected a failure, got \(outcome)")
            return
        }
        #expect(failure.kind == .internalError && failure.message.contains("couldn't record"))
        #expect(!harness.runs.contains("encode"), "FFmpeg never starts without a durable record")
        #expect(harness.stagingLeftovers.isEmpty, "the attempt removed what it created")
    }

    /// R03: verification's FFprobe is one of the attempt's children. Cancel signals it at once,
    /// the attempt ends well before the 30-second probe timeout, its identity was journaled, and
    /// cleanup happens only after it exited. No decode check starts afterwards.
    @Test func cancelDuringVerificationStopsTheProbePromptly() async throws {
        let harness = try await FakeJobHarness(probe: "sleep 30")
        let (job, writer) = try harness.job()
        let journaledChild = Mutex<AttemptJournal.ChildIdentity?>(nil)
        let task = Task { await job.run() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !harness.runs.contains("probe"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(harness.runs.contains("probe"), "verification reached FFprobe")
        while writer.current.child == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        journaledChild.withLock { $0 = writer.current.child }
        #expect(journaledChild.withLock { $0 }?.executable.hasSuffix("/ffprobe") == true, "the probe's identity is journaled")

        let canceledAt = ContinuousClock.now
        job.cancel()
        let outcome = await task.value
        #expect(ContinuousClock.now - canceledAt < .seconds(5), "cancel does not wait for the probe's timeout")
        guard case .canceled(let report) = outcome else {
            Issue.record("expected cancellation, got \(outcome)")
            return
        }
        #expect(report.stage == .verifying && report.cleanedUp)
        #expect(harness.runner.liveProcessIDs.isEmpty, "the probe exited before the attempt finished")
        if let pid = journaledChild.withLock({ $0 })?.processID { #expect(await processIsGone(pid)) }
        #expect(!harness.runs.contains("decode"), "no decode check starts after cancellation")
        #expect(harness.stagingLeftovers.isEmpty)
    }
}
