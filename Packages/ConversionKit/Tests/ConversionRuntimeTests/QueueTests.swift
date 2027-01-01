import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import ConversionRuntime

/// M6 queue rules with scripted attempts (specification sections 9.2, 9.3, 12): serial
/// order, reordering, pause, cancel/retry/remove, persistence, restore without relaunch, and
/// history bounds. Real-FFmpeg queue runs and crash windows are in `QueueIntegrationTests`.
@Suite("Queue")
struct QueueTests {
    func setup(_ scratch: Scratch, factory: AttemptFactory, store: Bool = true, historyLimit: Int = 100) throws -> (ConversionQueue, String) {
        let source = scratch.path("source.mp4")
        if !FileManager.default.fileExists(atPath: source) { try Data("video".utf8).write(to: URL(filePath: source)) }
        let support = scratch.root.appending(path: "Support")
        let queue = ConversionQueue(store: store ? QueueStore(directory: support) : nil,
                                    journals: store ? JournalStore(directory: support.appending(path: "Attempts")) : nil,
                                    historyLimit: historyLimit, outputArea: OutputArea(), makeJob: factory.make)
        return (queue, source)
    }

    private func startPair(_ queue: ConversionQueue, source: String, in scratch: Scratch) async throws -> (QueueJob, QueueJob) {
        await queue.start()
        let a = try QueueFixtures.job(source: source, destination: scratch.directory, name: "a.mp4")
        let b = try QueueFixtures.job(source: source, destination: scratch.directory, name: "b.mp4")
        await queue.enqueue(a)
        await queue.enqueue(b)
        await eventually { await queue.state(a.id) == .running(.encoding) }
        return (a, b)
    }

    @Test func runsOneAtATimeInQueueOrderWithReorderAndPause() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: factory)
        await queue.start()
        let a = try QueueFixtures.job(source: source, destination: scratch.directory, name: "a.mp4")
        let b = try QueueFixtures.job(source: source, destination: scratch.directory, name: "b.mp4")
        let c = try QueueFixtures.job(source: source, destination: scratch.directory, name: "c.mp4")
        for job in [a, b, c] { await queue.enqueue(job) }

        await eventually { await queue.state(a.id) == .running(.encoding) }
        #expect(factory.attempts.count == 1, "one attempt at a time")
        let (stateB, stateC) = (await queue.state(b.id), await queue.state(c.id))
        #expect(stateB == .queued && stateC == .queued)

        await queue.reorder([c.id, b.id])
        factory.attempts[0].release()
        await eventually { factory.attempts.count == 2 }
        #expect(factory.attempts[1].plan.outputFileName == "c.mp4", "reordered: C runs before B")
        if case .completed? = await queue.state(a.id) {} else { Issue.record("A completed") }

        // Pause stops starting the next job; the running one continues to completion.
        await queue.setPaused(true)
        factory.attempts[1].release()
        await eventually { if case .completed? = await queue.state(c.id) { true } else { false } }
        try await Task.sleep(for: .milliseconds(100))
        let pausedB = await queue.state(b.id)
        #expect(factory.attempts.count == 2 && pausedB == .queued, "paused: B does not start")
        await queue.setPaused(false)
        await eventually { factory.attempts.count == 3 }
        factory.attempts[2].release()
        await eventually { if case .completed? = await queue.state(b.id) { true } else { false } }
    }

    /// D38: with a limit of two, two attempts run in queue order; a finished one lets the next
    /// start; lowering the limit stops nothing; shutdown waits for both.
    @Test func runsUpToTheLimitAtOnce() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: factory)
        await queue.start()
        await queue.setMaximumRunning(2)
        let jobs = try ["a", "b", "c", "d"].map { try QueueFixtures.job(source: source, destination: scratch.directory, name: "\($0).mp4") }
        for job in jobs { await queue.enqueue(job) }

        await eventually { factory.attempts.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(factory.attempts.count == 2 && factory.attempts.map(\.plan.outputFileName) == ["a.mp4", "b.mp4"])
        #expect(await queue.state(jobs[2].id) == .queued)

        factory.attempts[0].release()
        await eventually { factory.attempts.count == 3 }
        #expect(factory.attempts[2].plan.outputFileName == "c.mp4")

        await queue.setMaximumRunning(1) // B and C keep running; D waits.
        factory.attempts[1].release()
        try await Task.sleep(for: .milliseconds(100))
        let waitingD = await queue.state(jobs[3].id)
        #expect(factory.attempts.count == 3 && waitingD == .queued)

        await queue.shutdown()
        if case .canceled? = await queue.state(jobs[2].id) {} else { Issue.record("C was canceled and saved before shutdown returned") }
        let (stateD, stillRunning) = (await queue.state(jobs[3].id), await queue.hasActiveJob)
        #expect(stateD == .queued && !stillRunning)
    }

    @Test func plansAreFrozenSnapshots() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: factory)
        await queue.start()
        await queue.setPaused(true)
        let job = try QueueFixtures.job(source: source, destination: scratch.directory)
        await queue.enqueue(job)
        // A later draft of the same source is a different job; the queued one keeps its plan.
        var later = try QueueFixtures.job(source: source, destination: scratch.directory, name: "later.mp4")
        later.sourceBookmark = nil
        await queue.enqueue(later)
        #expect(await queue.job(job.id)?.plan == job.plan)
        await queue.setPaused(false)
        await eventually { factory.attempts.count == 1 }
        #expect(factory.attempts[0].plan == job.plan, "the attempt runs exactly the queued plan")
    }

    @Test func cancelRemoveAndRetry() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: factory)
        let (a, b) = try await startPair(queue, source: source, in: scratch)

        await queue.cancel(b.id) // Queued: immediate, no attempt.
        if case .canceled? = await queue.state(b.id) {} else { Issue.record("queued job canceled immediately") }
        await queue.remove(a.id) // Running jobs can't be removed.
        #expect(await queue.job(a.id) != nil)
        await queue.cancel(a.id)
        await eventually { if case .canceled? = await queue.state(a.id) { true } else { false } }
        #expect(factory.attempts.count == 1, "the canceled queued job never started")

        await queue.retry(a.id)
        await eventually { factory.attempts.count == 2 }
        #expect(factory.attempts[1].attemptID != factory.attempts[0].attemptID, "a retry is a new attempt")
        #expect(await queue.job(a.id)?.attempts.count == 2)
        factory.attempts[1].release()
        await eventually { if case .completed? = await queue.state(a.id) { true } else { false } }
        await queue.remove(b.id)
        #expect(await queue.job(b.id) == nil)
    }

    @Test func changedToolsPauseTheQueueButAChangedSourceMovesOn() async throws {
        let scratch = try Scratch()
        let tools = AttemptFactory(holds: false, outcome: AttemptFactory.failing(.toolsChanged))
        let (queue, source) = try setup(scratch, factory: tools, store: false)
        await queue.start()
        let a = try QueueFixtures.job(source: source, destination: scratch.directory, name: "a.mp4")
        let b = try QueueFixtures.job(source: source, destination: scratch.directory, name: "b.mp4")
        await queue.enqueue(a)
        await queue.enqueue(b)
        await eventually { if case .failed? = await queue.state(a.id) { true } else { false } }
        try await Task.sleep(for: .milliseconds(100))
        let snapshot = await queue.snapshot
        #expect(snapshot.paused && snapshot.pauseReason != nil && tools.attempts.count == 1, "tool failure pauses the queue")
        #expect(await queue.state(b.id) == .queued)

        let sources = AttemptFactory(holds: false, outcome: AttemptFactory.failing(.sourceChanged))
        let (other, _) = try setup(scratch, factory: sources, store: false)
        await other.start()
        let c = try QueueFixtures.job(source: source, destination: scratch.directory, name: "c.mp4")
        let d = try QueueFixtures.job(source: source, destination: scratch.directory, name: "d.mp4")
        await other.enqueue(c)
        await other.enqueue(d)
        await eventually { if case .failed? = await other.state(d.id) { true } else { false } }
        #expect(sources.attempts.count == 2, "a source failure moves on to the next job")
    }

    @Test func restartRestoresQueuedJobsPausedAndInterruptsTheActiveOne() async throws {
        let scratch = try Scratch()
        let first = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: first)
        let (a, b) = try await startPair(queue, source: source, in: scratch)

        // "Relaunch" from the saved state while A is mid-attempt (the first queue is abandoned).
        let second = AttemptFactory()
        let (restored, _) = try setup(scratch, factory: second)
        await restored.start()
        let snapshot = await restored.snapshot
        #expect(snapshot.paused && snapshot.pauseReason == ConversionQueue.restoredPauseReason)
        guard case .interrupted(let interruption)? = await restored.state(a.id) else {
            Issue.record("the active job is interrupted after restart")
            return
        }
        #expect(interruption.kind == .stopped && interruption.stage == .encoding, "the last saved stage is reported")
        #expect(await restored.state(b.id) == .queued)
        try await Task.sleep(for: .milliseconds(100))
        #expect(second.attempts.isEmpty, "restored work is never started automatically")
        await restored.setPaused(false)
        await eventually { second.attempts.count == 1 }
        #expect(second.attempts[0].plan == b.plan, "an interrupted job waits for an explicit retry")
        first.attempts.forEach { $0.cancel() }
    }

    // MARK: Shutdown (code review R01)

    @Test func shutdownStartsNothingAfterTheActiveAttemptAndKeepsWaitingJobsQueued() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: factory)
        let (a, b) = try await startPair(queue, source: source, in: scratch)

        await queue.shutdown()
        if case .canceled? = await queue.state(a.id) {} else { Issue.record("A was canceled and saved before shutdown returned") }
        #expect(await queue.state(b.id) == .queued)
        try await Task.sleep(for: .milliseconds(100))
        #expect(factory.attempts.count == 1, "B never starts once shutdown began")
        // Commands after shutdown cannot start work either.
        await queue.setPaused(false)
        await queue.retry(a.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(factory.attempts.count == 1)

        let saved = QueueStore(directory: scratch.root.appending(path: "Support")).load()
        #expect(saved.jobs.first { $0.id == b.id }?.state == .queued, "B is kept on disk for next time")
        let next = AttemptFactory()
        let (relaunched, _) = try setup(scratch, factory: next)
        await relaunched.start()
        #expect(await relaunched.snapshot.paused, "waiting work is restored paused")
        try await Task.sleep(for: .milliseconds(100))
        #expect(next.attempts.isEmpty)
    }

    @Test func shutdownRacingCompletionStillStartsNothing() async throws {
        for _ in 0..<20 {
            let scratch = try Scratch()
            let factory = AttemptFactory()
            let (queue, source) = try setup(scratch, factory: factory, store: false)
            await queue.start()
            let a = try QueueFixtures.job(source: source, destination: scratch.directory, name: "a.mp4")
            let b = try QueueFixtures.job(source: source, destination: scratch.directory, name: "b.mp4")
            await queue.enqueue(a)
            await queue.enqueue(b)
            await eventually { factory.attempts.count == 1 }
            // A finishes on its own at the same moment quit begins.
            async let finished: Void = factory.attempts[0].release()
            async let stopped: Void = queue.shutdown()
            _ = await (finished, stopped)
            // On a busy computer A can finish before quit begins. Then B started rightly, and quit canceled it.
            let started = factory.attempts.count
            try await Task.sleep(for: .milliseconds(30))
            #expect(factory.attempts.count == started)
            if started == 1 {
                #expect(await queue.state(b.id) == .queued)
            } else if case .canceled? = await queue.state(b.id) {} else { Issue.record("B was canceled before shutdown returned") }
            #expect(await queue.hasActiveJob == false)
        }
    }

    @Test func shutdownWithNothingRunningReturnsAtOnce() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: factory)
        await queue.start()
        await queue.setPaused(true)
        let a = try QueueFixtures.job(source: source, destination: scratch.directory, name: "a.mp4")
        await queue.enqueue(a)
        await queue.shutdown()
        await queue.setPaused(false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(factory.attempts.isEmpty, "nothing starts after shutdown")
    }

    // MARK: Durability (code review R02)

    @Test func aFailedSaveKeepsTheJournalAndStartsNothingElse() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: factory)
        let (a, b) = try await startPair(queue, source: source, in: scratch)
        let support = scratch.root.appending(path: "Support")
        let attempts = support.appending(path: "Attempts").path(percentEncoded: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: attempts).count == 1)

        // Fault injection: the queue file can no longer be replaced atomically.
        let queueFile = QueueStore(directory: support).file
        try FileManager.default.removeItem(at: queueFile)
        try FileManager.default.createDirectory(at: queueFile, withIntermediateDirectories: false)
        factory.attempts[0].release()
        await eventually { if case .completed? = await queue.state(a.id) { true } else { false } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try FileManager.default.contentsOfDirectory(atPath: attempts).count == 1,
                "the journal stays until the completed state is durable")
        let snapshot = await queue.snapshot
        #expect(snapshot.paused && snapshot.pauseReason == ConversionQueue.saveFailedPauseReason)
        #expect(factory.attempts.count == 1, "no new attempt starts on state that can't be saved")
        await queue.setPaused(false)
        try await Task.sleep(for: .milliseconds(100))
        let stillPaused = await queue.snapshot.paused
        #expect(factory.attempts.count == 1 && stillPaused, "resuming can't start work while saving still fails")

        // Saving works again: the first successful save retires A's journal; B runs and its own
        // journal goes once its completion is saved.
        try FileManager.default.removeItem(at: queueFile)
        await queue.setPaused(false)
        await eventually { factory.attempts.count == 2 }
        #expect(try FileManager.default.contentsOfDirectory(atPath: attempts) == [JournalStore.safeName(factory.attempts[1].attemptID) + ".json"])
        factory.attempts[1].release()
        await eventually { if case .completed? = await queue.state(b.id) { true } else { false } }
        await eventually { ((try? FileManager.default.contentsOfDirectory(atPath: attempts)) ?? []).isEmpty }
    }

    @Test func aJournalThatCannotBeWrittenKeepsTheJobQueued() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: factory)
        let support = scratch.root.appending(path: "Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(to: support.appending(path: "Attempts"))
        await queue.start()
        let a = try QueueFixtures.job(source: source, destination: scratch.directory, name: "a.mp4")
        await queue.enqueue(a)
        try await Task.sleep(for: .milliseconds(100))
        #expect(factory.attempts.isEmpty, "nothing runs without a journal")
        #expect(await queue.state(a.id) == .queued)
        #expect(await queue.job(a.id)?.attempts.isEmpty == true)
        #expect(await queue.snapshot.paused)
        #expect(QueueStore(directory: support).load().jobs.first?.state == .queued)
    }

    @Test func historyIsBounded() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory(holds: false)
        let (queue, source) = try setup(scratch, factory: factory, historyLimit: 2)
        await queue.start()
        for name in ["1.mp4", "2.mp4", "3.mp4", "4.mp4"] {
            await queue.enqueue(try QueueFixtures.job(source: source, destination: scratch.directory, name: name))
        }
        await eventually { await queue.snapshot.jobs.allSatisfy(\.isFinished) && factory.attempts.count == 4 }
        let names = await queue.snapshot.jobs.map(\.plan.outputFileName)
        #expect(names == ["3.mp4", "4.mp4"], "the two most recent finished jobs are kept")
    }

    /// D60: a held oversize result waits for a decision; only removing or retrying its job deletes it.
    @Test func historyNeverDropsAHeldResult() async throws {
        let scratch = try Scratch()
        let staging = scratch.path(OutputArea.stagingPrefix + "held")
        try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: false)
        let file = staging + "/output.mp4"
        try Data("larger".utf8).write(to: URL(filePath: file))
        let factory = AttemptFactory(holds: false) { plan, attemptID, canceled in
            guard plan.outputFileName == "held.mp4" else { return AttemptFactory.complete(plan, attemptID, canceled) }
            guard case .failed(var failure) = AttemptFactory.failing(.oversize)(plan, attemptID, canceled) else { fatalError("failing always fails") }
            failure.held = HeldOutput(attemptID: attemptID, stagingDirectory: staging, path: file, bytes: 6, targetBytes: 1)
            return .failed(failure)
        }
        let (queue, source) = try setup(scratch, factory: factory, historyLimit: 1)
        await queue.start()
        let held = try QueueFixtures.job(source: source, destination: scratch.directory, name: "held.mp4")
        await queue.enqueue(held)
        for name in ["1.mp4", "2.mp4"] {
            await queue.enqueue(try QueueFixtures.job(source: source, destination: scratch.directory, name: name))
        }
        await eventually { await queue.snapshot.jobs.allSatisfy(\.isFinished) && factory.attempts.count == 3 }
        #expect(await queue.snapshot.jobs.map(\.plan.outputFileName) == ["held.mp4", "2.mp4"], "pruning keeps it beyond the limit")
        await queue.clearHistory()
        #expect(await queue.snapshot.jobs.map(\.id) == [held.id])
        #expect(FileManager.default.fileExists(atPath: file))
        await queue.remove(held.id)
        #expect(await queue.snapshot.jobs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: staging))
    }

    // MARK: Persistence

    /// Wrong permissions after a restore, say. An empty queue must not replace the file.
    @Test func aFileThatCannotBeReadIsKeptAndReported() async throws {
        let scratch = try Scratch()
        let directory = scratch.root.appending(path: "Support")
        let queue = QueueStore(directory: directory), presets = PresetStore(directory: directory)
        #expect(queue.load().notes.isEmpty && presets.load().note == nil, "no file yet is no problem")
        try queue.save(QueueSnapshot(jobs: [], paused: true))
        try presets.save([])
        for file in [queue.file, presets.file] {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path(percentEncoded: false))
        }
        #expect(queue.load().notes.count == 1 && presets.load().note != nil)
        let kept = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)).sorted()
        #expect(kept.count == 2 && kept[0].hasPrefix("Presets-unreadable-") && kept[1].hasPrefix("Queue-unreadable-"))
    }

    @Test func corruptNewerAndPartlyUnreadableQueueFilesAreReportedAndKept() throws {
        let scratch = try Scratch()
        let directory = scratch.root.appending(path: "Support")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = QueueStore(directory: directory)
        func files() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []).sorted() }

        try Data("{not json".utf8).write(to: store.file)
        var loaded = store.load()
        #expect(loaded.jobs.isEmpty && loaded.notes.count == 1 && loaded.notes[0].message.contains("could not be read"))
        #expect(files().count == 1 && files()[0].hasPrefix("Queue-unreadable-"), "moved aside, not deleted")

        let newer = Data(#"{"schemaVersion": 99, "jobs": [], "paused": false}"#.utf8)
        try newer.write(to: store.file)
        loaded = store.load()
        #expect(loaded.notes.first?.message.contains("newer version") == true)
        let kept = try #require(files().first { $0.hasPrefix("Queue-newer-v99") })
        #expect(try Data(contentsOf: directory.appending(path: kept)) == newer, "a newer file is kept unchanged")

        let source = scratch.path("s.mp4")
        try Data("v".utf8).write(to: URL(filePath: source))
        let good = try QueueFixtures.job(source: source, destination: scratch.directory)
        try store.save(QueueSnapshot(jobs: [good], paused: true))
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: store.file)) as! [String: Any]
        json["jobs"] = (json["jobs"] as! [Any]) + [["id": "broken", "plan": ["container": "nope"]]]
        try JSONSerialization.data(withJSONObject: json).write(to: store.file)
        loaded = store.load()
        #expect(loaded.jobs.map(\.id) == [good.id] && loaded.paused, "readable jobs survive one unreadable job")
        #expect(loaded.notes.first?.message == "One saved conversion could not be read and was left out.")
        #expect(files().contains { $0.hasPrefix("Queue-partly-unreadable-") })
        #expect(FileManager.default.fileExists(atPath: store.file.path(percentEncoded: false)))
    }

    @Test(arguments: [(1, ["blurs", "normalizeLoudness", "joinedClips", "joined", "toneMapHDR", "keyframes"]),
                      (2, ["joinedClips", "joined", "toneMapHDR", "keyframes"]), (3, ["toneMapHDR", "keyframes"]), (4, ["keyframes"])])
    func olderQueuesLoadWithoutNewerEditFields(version: Int, missing: [String]) throws {
        let scratch = try Scratch()
        let source = scratch.path("s.mp4")
        try Data("v".utf8).write(to: URL(filePath: source))
        let store = QueueStore(directory: scratch.root.appending(path: "Support"))
        let image = try MediaInspector.identity(of: source)
        let job = try QueueFixtures.job(source: source, destination: scratch.directory) {
            if version >= 2 { $0.edits.blurs = [BlurRegion(x: 0, y: 0, width: 40, height: 40)] }
            $0.edits.overlays = [ImageOverlay(source: image, imageWidth: 32, imageHeight: 32, x: 0, y: 0, width: 32)]
        }
        try store.save(QueueSnapshot(jobs: [job], paused: true))
        // Rewrite the file as that version wrote it.
        var removed = 0
        func strip(_ value: Any) -> Any {
            if let array = value as? [Any] { return array.map(strip) }
            guard var object = value as? [String: Any] else { return value }
            for key in missing where object.removeValue(forKey: key) != nil { removed += 1 }
            for (key, child) in object { object[key] = strip(child) }
            return object
        }
        var json = strip(try JSONSerialization.jsonObject(with: Data(contentsOf: store.file))) as! [String: Any]
        json["schemaVersion"] = version
        try JSONSerialization.data(withJSONObject: json).write(to: store.file)
        #expect(removed > 0, "the fixture plan carries an edit recipe")
        #expect((try? JSONDecoder().decode(QueueSnapshot.self, from: Data(contentsOf: store.file))) == nil, "version \(version) does not decode as is")

        let loaded = store.load()
        #expect(loaded.jobs == [job] && loaded.paused && loaded.notes.isEmpty)
    }

    @Test func savedJobsRoundTrip() throws {
        let scratch = try Scratch()
        let source = scratch.path("s.mp4")
        try Data("v".utf8).write(to: URL(filePath: source))
        let store = QueueStore(directory: scratch.root.appending(path: "Support"))
        let image = try MediaInspector.identity(of: source)
        let keys = [LayerKey(time: .zero, x: 3, y: 4), LayerKey(time: .seconds(1), x: 60, y: 40)]
        var job = try QueueFixtures.job(source: source, destination: scratch.directory) {
            $0.edits.blurs = [BlurRegion(x: 0, y: 0, width: 40, height: 40, keyframes: keys)]
            $0.edits.overlays = [ImageOverlay(source: image, imageWidth: 32, imageHeight: 32, x: 0, y: 0, width: 32, keyframes: keys)]
        }
        #expect(job.plan.timeline?.overlays.first?.keyframes == keys)
        job.state = .interrupted(Interruption(kind: .outputFound, stage: .publishing, attemptID: "x", outputPath: "/out.mp4",
                                              outputFile: .init(device: 1, inode: 2, size: 3), detail: "found"))
        try store.save(QueueSnapshot(jobs: [job], paused: false))
        #expect(store.load().jobs == [job])
    }

    @Test func customPresetsPersistAndNeverShadowBuiltIns() throws {
        let scratch = try Scratch()
        let store = PresetStore(directory: scratch.root)
        let source = scratch.path("s.mp4")
        try Data("v".utf8).write(to: URL(filePath: source))
        let settings = try QueueFixtures.job(source: source, destination: scratch.directory).settings
        let mine = Preset.custom(id: PresetID(rawValue: "custom-1"), name: "Mine", from: settings)
        var shadow = mine
        shadow.id = .generalMP4
        try store.save([mine, shadow])
        let loaded = store.load()
        #expect(loaded.presets == [mine] && loaded.note == nil)
        #expect(settings.matches(mine))

        try Data("garbage".utf8).write(to: store.file)
        let broken = store.load()
        #expect(broken.presets.isEmpty && broken.note != nil)
    }

    // MARK: Relinking

    @Test func staleCancellationLeavesTheNextJobAndRetriedAttemptRunning() async throws {
        let scratch = try Scratch()
        let factory = AttemptFactory()
        let (queue, source) = try setup(scratch, factory: factory)
        let (a, b) = try await startPair(queue, source: source, in: scratch)
        let first = factory.attempts[0].attemptID
        factory.attempts[0].release()
        await eventually { await queue.state(b.id) == .running(.encoding) }
        await queue.cancel(a.id, attemptID: first)
        let second = factory.attempts[1].attemptID
        await queue.cancel(b.id, attemptID: second)
        await eventually { if case .canceled? = await queue.state(b.id) { true } else { false } }
        await queue.retry(b.id)
        await eventually { await queue.state(b.id) == .running(.encoding) }
        await queue.cancel(b.id, attemptID: second)
        factory.attempts[2].release()
        await eventually { if case .completed? = await queue.state(b.id) { true } else { false } }
    }

    @Test(.disabled(if: isLinux, "Linux Foundation has no bookmarks"))
    func manualRelinkPersistsTheReplacementBookmark() async throws {
        let scratch = try Scratch()
        let (queue, source) = try setup(scratch, factory: AttemptFactory())
        await queue.start()
        await queue.setPaused(true)
        let original = try QueueFixtures.job(source: source, destination: scratch.directory)
        await queue.enqueue(original)

        let replacement = URL(filePath: scratch.path("replacement.mp4"))
        try FileManager.default.copyItem(at: URL(filePath: source), to: replacement)
        let updated = try QueueFixtures.job(source: replacement.path(percentEncoded: false), destination: scratch.directory)
        await queue.replace(original.id, plan: updated.plan, asset: updated.asset, relinkedSource: replacement)
        await queue.replace(original.id, plan: updated.plan, asset: updated.asset)

        let moved = URL(filePath: scratch.path("moved.mp4"))
        try FileManager.default.moveItem(at: replacement, to: moved)
        let store = QueueStore(directory: scratch.root.appending(path: "Support"))
        let saved = try #require(store.load().jobs.first)
        let relocated = try #require(ConversionQueue.relocated(saved))
        #expect(relocated.plan.source.fileName == "moved.mp4")
    }

    @Test(.disabled(if: isLinux, "Linux Foundation has no bookmarks"))
    func movedSourceIsFoundThroughItsBookmarkButAChangedOneIsNot() throws {
        let scratch = try Scratch()
        let source = scratch.path("clip.mp4")
        try Data("video bytes".utf8).write(to: URL(filePath: source))
        let job = try QueueFixtures.job(source: source, destination: scratch.directory)
        let moved = scratch.path("Moved/clip renamed.mp4")
        try FileManager.default.createDirectory(atPath: scratch.path("Moved"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: source, toPath: moved)

        let relinked = try #require(ConversionQueue.relocated(job))
        // The bookmark resolves through /private: compare resolved paths.
        let resolved = URL(filePath: moved).resolvingSymlinksInPath().path(percentEncoded: false)
        #expect(relinked.plan.source.resolvedPath == resolved && relinked.asset.source.resolvedPath == resolved)
        #expect(relinked.plan.source.fileName == "clip renamed.mp4")
        #expect(relinked.plan.id == job.plan.id && relinked.plan.video == job.plan.video, "nothing validated changes")

        // Modified after queuing: the identity no longer matches, so it needs reinspection.
        let handle = try FileHandle(forWritingTo: URL(filePath: moved))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()
        #expect(ConversionQueue.relocated(job) == nil)
        var changed = try MediaInspector.identity(of: moved)
        changed.path = moved
        #expect(job.plan.relocated(to: changed) == nil)
    }
}
