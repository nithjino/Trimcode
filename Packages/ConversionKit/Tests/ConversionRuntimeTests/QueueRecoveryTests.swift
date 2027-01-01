import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import ConversionRuntime

/// Startup reconciliation on real files (specification sections 9.1, 9.3; M6 acceptance):
/// each crash window, a child that survived, PID reuse, publication before the state write,
/// collisions, unexpected files, and unreadable journals.
@Suite("Queue recovery")
struct QueueRecoveryTests {
    let runner = ProcessRunner()

    struct Layout {
        var scratch: Scratch
        var destination: String
        var staging: String
        var staged: String
        var reserved: String
        var job: QueueJob
        var journal: AttemptJournal
    }

    /// A destination with one attempt's staging directory and partial output, and a job saved
    /// as running that attempt.
    func layout(stage: AttemptJournal.Stage, jobStage: JobStage = .encoding) throws -> Layout {
        let scratch = try Scratch()
        let destination = scratch.path("Out")
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        let source = scratch.path("source.mp4")
        try Data("source".utf8).write(to: URL(filePath: source))
        var job = try QueueFixtures.job(source: source, destination: destination)
        let attemptID = UUID().uuidString
        job.attempts = [attemptID]
        job.state = .running(jobStage)
        let staging = destination + "/.VideoConverter-" + attemptID
        try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: false)
        let staged = staging + "/output.mp4"
        try Data(repeating: 7, count: 1000).write(to: URL(filePath: staged))
        var journal = AttemptJournal(attemptID: attemptID, jobID: job.id, stage: stage)
        journal.stagingDirectory = staging
        journal.stagedOutput = staged
        journal.reservedPath = destination + "/" + job.plan.outputFileName
        return Layout(scratch: scratch, destination: destination, staging: staging, staged: staged,
                      reserved: journal.reservedPath!, job: job, journal: journal)
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    func interruption(_ result: QueueRecovery.Result) -> Interruption? {
        if case .interrupted(let interruption)? = result.jobs.first?.state { interruption } else { nil }
    }

    // MARK: Crash windows

    @Test(arguments: [AttemptJournal.Stage.preparing, .encoding, .verifying])
    func unfinishedAttemptsWithoutAChildAreCleanedUp(stage: AttemptJournal.Stage) throws {
        let layout = try layout(stage: stage)
        let unrelated = layout.destination + "/unrelated.mp4"
        try Data("keep".utf8).write(to: URL(filePath: unrelated))
        let result = QueueRecovery().reconcile(jobs: [layout.job], journals: [layout.journal])
        #expect(interruption(result)?.kind == .stopped)
        #expect(!exists(layout.staged) && !exists(layout.staging), "the attempt's own files are removed")
        #expect(exists(unrelated), "nothing else in the destination is touched")
        #expect(result.finishedJournals == [layout.journal.attemptID])
        #expect(result.notes.isEmpty)
    }

    @Test func aSurvivingChildQuarantinesTheAttemptUntilItExits() async throws {
        var layout = try layout(stage: .encoding)
        // A real live process stands in for an FFmpeg that outlived the app.
        let child = try runner.launch(ProcessRequest(executable: URL(filePath: "/bin/sleep"), arguments: ["30"]))
        let identity = try #require(ProcessLiveness.identity(of: child.processID, executable: "/bin/sleep"))
        layout.journal.child = identity
        #expect(ProcessLiveness.of(layout.journal.child!) == .running)

        let result = QueueRecovery().reconcile(jobs: [layout.job], journals: [layout.journal])
        let quarantined = try #require(interruption(result))
        #expect(quarantined.kind == .stillRunning && quarantined.processID == child.processID)
        #expect(exists(layout.staged) && exists(layout.staging), "live staging data is never removed")
        #expect(result.finishedJournals.isEmpty, "the journal is kept for a later check")
        #expect(child.isFinished == false, "recovery never signals the recorded PID")

        // Once the child has exited, a later check cleans up.
        child.cancel()
        _ = await child.result()
        #expect(ProcessLiveness.of(layout.journal.child!) == .exited)
        let later = QueueRecovery().reconcile(jobs: result.jobs, journals: [layout.journal])
        #expect(interruption(later)?.kind == .stopped)
        #expect(!exists(layout.staging))
        #expect(later.finishedJournals == [layout.journal.attemptID])
    }

    @Test func aReusedProcessIDIsNotMistakenForTheChild() async throws {
        var layout = try layout(stage: .encoding)
        let other = try runner.launch(ProcessRequest(executable: URL(filePath: "/bin/sleep"), arguments: ["30"]))
        defer { other.cancel() }
        // Same PID, different start time: a later process that happens to have the old number.
        var identity = try #require(ProcessLiveness.identity(of: other.processID, executable: "/opt/homebrew/bin/ffmpeg"))
        identity.startSeconds -= 100
        layout.journal.child = identity
        #expect(ProcessLiveness.of(identity) == .exited)
        let result = QueueRecovery().reconcile(jobs: [layout.job], journals: [layout.journal])
        #expect(interruption(result)?.kind == .stopped)
        #expect(!exists(layout.staging))
        #expect(!other.isFinished, "the unrelated process is untouched")

        // A PID that no longer exists at all.
        let gone = try runner.launch(ProcessRequest(executable: URL(filePath: "/usr/bin/true"), arguments: []))
        let goneIdentity = AttemptJournal.ChildIdentity(processID: gone.processID, startSeconds: 1, startMicroseconds: 0, executable: "/usr/bin/true")
        _ = await gone.result()
        #expect(ProcessLiveness.of(goneIdentity) == .exited)
    }

    #if os(Linux)
    @Test func linuxStartTimesAreReadPastTheProgramName() throws {
        let fields = (3...30).map { $0 == 22 ? "123456" : "\($0)" }.joined(separator: " ")
        let start = try #require(ProcessLiveness.start(inStat: "42 (my) (odd name) \(fields)\n"))
        #expect(start.seconds == 1234 && start.microseconds == 560_000) // 100 ticks a second
        #expect(ProcessLiveness.start(inStat: "42 (short) S 1 2") == nil)
    }

    /// Start times count from boot, so after a restart a matching PID and time prove nothing.
    @Test func aChildFromBeforeARestartHasExited() async throws {
        let child = try runner.launch(ProcessRequest(executable: URL(filePath: "/bin/sleep"), arguments: ["30"]))
        defer { child.cancel() }
        var identity = try #require(ProcessLiveness.identity(of: child.processID, executable: "/bin/sleep"))
        #expect(identity.bootID != nil && ProcessLiveness.of(identity) == .running)
        identity.bootID = "another boot"
        #expect(ProcessLiveness.of(identity) == .exited)
    }
    #endif

    @Test func crashBeforeTheRenameCleansUpAndPublishesNothing() throws {
        var layout = try layout(stage: .publishing, jobStage: .publishing)
        layout.journal.stagedFile = AttemptJournal.FileIdentity.of(layout.staged)
        // Someone else's file already holds the reserved name: it is not ours (different inode).
        try Data(repeating: 7, count: 1000).write(to: URL(filePath: layout.reserved))
        let before = try Data(contentsOf: URL(filePath: layout.reserved))
        let result = QueueRecovery().reconcile(jobs: [layout.job], journals: [layout.journal])
        #expect(interruption(result)?.kind == .stopped)
        #expect(!exists(layout.staging))
        #expect(try Data(contentsOf: URL(filePath: layout.reserved)) == before, "an unrelated file is never adopted or touched")
    }

    /// Publishing with a hard link (`ntfs-3g`) ended before the staged name was removed.
    @Test func crashBetweenLinkAndUnlinkOffersTheFile() throws {
        var layout = try layout(stage: .publishing, jobStage: .publishing)
        layout.journal.stagedFile = AttemptJournal.FileIdentity.of(layout.staged)
        #expect(link(layout.staged, layout.reserved) == 0)
        let found = try #require(interruption(QueueRecovery().reconcile(jobs: [layout.job], journals: [layout.journal])))
        #expect(found.kind == .outputFound && found.outputPath == layout.reserved)
        #expect(exists(layout.reserved) && !exists(layout.staging))
    }

    @Test func crashAfterTheRenameOffersTheFileOnce() throws {
        var layout = try layout(stage: .publishing, jobStage: .publishing)
        layout.journal.stagedFile = AttemptJournal.FileIdentity.of(layout.staged)
        // The rename happened (late collision: it landed on "-2"), but neither the journal nor the
        // queue recorded it.
        let landed = layout.destination + "/" + OutputNaming.candidate(layout.job.plan.outputFileName, number: 2)
        try Data("someone else".utf8).write(to: URL(filePath: layout.reserved))
        #expect(rename(layout.staged, landed) == 0)
        try FileManager.default.removeItem(atPath: layout.staging)

        let result = QueueRecovery().reconcile(jobs: [layout.job], journals: [layout.journal])
        let found = try #require(interruption(result))
        #expect(found.kind == .outputFound && found.outputPath == landed)
        #expect(exists(landed) && exists(layout.reserved), "nothing is deleted or re-published")
        #expect(result.finishedJournals == [layout.journal.attemptID])

        // The journal recorded publication, and the queue saved completion before the journal was
        // removed: no second success is reported.
        layout.journal.stage = .published
        layout.journal.publishedPath = landed
        var completed = layout.job
        completed.state = .completed(PublishedOutput(path: landed, size: 1000, duration: nil, attemptID: layout.journal.attemptID,
                                                     renamedForCollision: true, cancelArrivedDuringPublication: false))
        let again = QueueRecovery().reconcile(jobs: [completed], journals: [layout.journal])
        #expect(again.jobs == [completed] && again.notes.isEmpty)
        #expect(again.finishedJournals == [layout.journal.attemptID])
    }

    /// "Save Larger File" (M7) goes through the publication stages (code review R02).
    func heldLayout() throws -> (Layout, QueueJob, HeldOutput) {
        var layout = try layout(stage: .publishing, jobStage: .verifying)
        layout.journal.stagedFile = AttemptJournal.FileIdentity.of(layout.staged)
        let held = HeldOutput(attemptID: layout.journal.attemptID, stagingDirectory: layout.staging, path: layout.staged,
                              bytes: 1000, targetBytes: 500)
        var job = layout.job
        job.state = .failed(JobFailure(kind: .oversize, message: "larger", recovery: "", diagnostics: JobDiagnostics(
            stage: .verifying, attemptID: held.attemptID, toolVersion: nil, arguments: [], exitStatus: nil,
            standardErrorTail: "", mismatches: [], cleanup: ""), held: held))
        return (layout, job, held)
    }

    @Test func aHeldFileWhoseSaveWasInterruptedBeforeTheRenameIsKept() throws {
        let (layout, job, _) = try heldLayout()
        let result = QueueRecovery().reconcile(jobs: [job], journals: [layout.journal])
        #expect(exists(layout.staged), "the held file is never cleaned up while its job offers it")
        #expect(result.jobs == [job] && result.finishedJournals.isEmpty)
    }

    @Test func aHeldFileSavedJustBeforeAStopCompletesItsJob() throws {
        var (layout, job, held) = try heldLayout()
        #expect(rename(layout.staged, layout.reserved) == 0)
        layout.journal.stage = .published
        layout.journal.publishedPath = layout.reserved
        let result = QueueRecovery().reconcile(jobs: [job], journals: [layout.journal])
        guard case .completed(let output)? = result.jobs.first?.state else {
            Issue.record("the job is completed with the published file")
            return
        }
        #expect(output.path == layout.reserved && output.exceededTargetBytes == held.targetBytes && output.attemptID == held.attemptID)
        #expect(result.finishedJournals == [held.attemptID] && !exists(layout.staging))
        job.state = result.jobs[0].state
        #expect(QueueRecovery().reconcile(jobs: [job], journals: []).jobs == [job], "never a second success")
    }

    @Test func orphanJournalsAreReportedAndUnexpectedFilesLeftInPlace() throws {
        var layout = try layout(stage: .encoding)
        let unexpected = layout.staging + "/not-ours.txt"
        try Data("?".utf8).write(to: URL(filePath: unexpected))
        // The queue file was lost: the journal belongs to no job.
        let result = QueueRecovery().reconcile(jobs: [], journals: [layout.journal])
        #expect(result.notes.count == 1 && result.notes[0].detail?.contains("were not created by this conversion") == true)
        #expect(!exists(layout.staged) && exists(unexpected), "only the attempt's own file is removed")

        // A published orphan is reported, not adopted silently or deleted.
        layout = try self.layout(stage: .published, jobStage: .publishing)
        layout.journal.stagedFile = AttemptJournal.FileIdentity.of(layout.staged)
        #expect(rename(layout.staged, layout.reserved) == 0)
        layout.journal.publishedPath = layout.reserved
        let orphan = QueueRecovery().reconcile(jobs: [], journals: [layout.journal])
        #expect(orphan.notes.first?.message == "A converted file from an earlier session was found and kept.")
        #expect(exists(layout.reserved))
    }

    @Test func unreadableJournalsAreMovedAsideAndReported() async throws {
        let scratch = try Scratch()
        let support = scratch.root.appending(path: "Support")
        let attempts = support.appending(path: "Attempts")
        try FileManager.default.createDirectory(at: attempts, withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: attempts.appending(path: "abc.json"))
        let queue = ConversionQueue(store: QueueStore(directory: support), journals: JournalStore(directory: attempts),
                                    outputArea: OutputArea(), makeJob: AttemptFactory().make)
        let notes = await queue.start()
        #expect(notes.contains { $0.message.contains("could not be read") })
        let quarantined = (try? FileManager.default.contentsOfDirectory(atPath: attempts.appending(path: "Unreadable").path(percentEncoded: false))) ?? []
        #expect(quarantined.count == 1 && quarantined[0].hasSuffix("abc.json"))
    }

    @Test func adoptionChecksTheFileAndNeverChangesIt() async throws {
        let scratch = try Scratch()
        let source = scratch.path("source.mp4")
        try Data("s".utf8).write(to: URL(filePath: source))
        let output = scratch.path("found.mp4")
        try Data(repeating: 1, count: 500).write(to: URL(filePath: output))
        var job = try QueueFixtures.job(source: source, destination: scratch.directory)
        job.state = .interrupted(Interruption(kind: .outputFound, stage: .publishing, attemptID: "a1", outputPath: output,
                                              outputFile: AttemptJournal.FileIdentity.of(output), detail: ""))
        let store = QueueStore(directory: scratch.root.appending(path: "Support"))
        try store.save(QueueSnapshot(jobs: [job], paused: false))
        let queue = ConversionQueue(store: store, journals: nil, outputArea: OutputArea(), makeJob: AttemptFactory().make)
        await queue.start()

        let rejected = await queue.adopt(job.id) { _, _ in ["video: expected h264, found nothing"] }
        guard case .rejected = rejected else { Issue.record("a failing check is rejected"); return }
        #expect(await queue.state(job.id) == job.state && exists(output))

        let expectedOutput = job.plan.expected
        let adopted = await queue.adopt(job.id) { path, expected in
            path == output && expected == expectedOutput ? nil : ["wrong file"]
        }
        guard case .adopted(let published) = adopted else { Issue.record("a passing check adopts the file"); return }
        #expect(published.path == output && published.attemptID == "a1")
        if case .completed? = await queue.state(job.id) {} else { Issue.record("completed once") }
        // Adopting again is impossible: there is one success.
        guard case .rejected = await queue.adopt(job.id, check: { _, _ in nil }) else { Issue.record("no second adoption"); return }

        // A file changed since it was found is never adopted.
        var changed = job
        let other = scratch.path("changed.mp4")
        try Data(repeating: 1, count: 500).write(to: URL(filePath: other))
        changed.state = .interrupted(Interruption(kind: .outputFound, stage: .publishing, attemptID: "a2", outputPath: other,
                                                  outputFile: AttemptJournal.FileIdentity.of(other), detail: ""))
        // Same name and size, different file. Made before the first is gone: ext4 reuses a deleted file's number at once.
        try Data(repeating: 1, count: 500).write(to: URL(filePath: other + ".new"))
        #expect(rename(other + ".new", other) == 0)
        try store.save(QueueSnapshot(jobs: [changed], paused: false))
        let reloaded = ConversionQueue(store: store, journals: nil, outputArea: OutputArea(), makeJob: AttemptFactory().make)
        await reloaded.start()
        guard case .rejected = await reloaded.adopt(changed.id, check: { _, _ in nil }) else { Issue.record("replaced file rejected"); return }
    }
}
