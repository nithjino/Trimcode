import ConversionCore
import Foundation

/// Something the queue can run: one attempt of one frozen plan. `ConversionJob` is the real
/// one; tests substitute a scripted attempt at this single boundary.
public protocol QueueRunnable: Sendable {
    /// Ends with exactly one `.finished` event.
    var events: AsyncStream<JobEvent> { get }
    func run() async -> JobOutcome
    func cancel()
}

extension ConversionJob: QueueRunnable {}

/// The export queue (specification sections 7.4, 9.2, 9.3, decisions D06, D38).
///
/// - Owns job state transitions, scheduling, and every durable write. Each job's plan
///   is a frozen snapshot: draft or tool changes never alter queued work.
/// - At most `maximumRunning` attempts at a time (default one), started in queue order. Pause
///   stops starting the next job; it never suspends a running one.
/// - State is saved after every transition (not progress ticks). A journal is removed only
///   after a save succeeded, so a crash at any point leaves enough evidence for `QueueRecovery`.
///   When the queue can't be saved, no new attempt starts (the queue pauses) and every journal
///   is kept until a later save succeeds.
/// - Restored unfinished work is never started automatically: the queue starts paused.
/// - A failure caused by changed tools pauses the queue (it would affect every job); a failure
///   of one source moves on to the next job.
public actor ConversionQueue {
    public enum Update: Sendable {
        case jobs([QueueJob], paused: Bool, pauseReason: String?)
        case progress(jobID: String, EncodingStatus)
        /// A pass of a two-pass encode started.
        case pass(jobID: String, number: Int, of: Int)
        case stalled(jobID: String, seconds: Int)
        case notes([RecoveryNote])
    }

    public typealias JobFactory = @Sendable (_ plan: ConversionPlan, _ attemptID: String, _ journal: AttemptJournalWriter?) -> any QueueRunnable

    public nonisolated let updates: AsyncStream<Update>
    private let continuation: AsyncStream<Update>.Continuation

    private var jobs: [QueueJob] = []
    private var paused = false
    private var pauseReason: String?
    /// Running attempts by job ID.
    private var running: [String: (attemptID: String, runnable: any QueueRunnable)] = [:]
    /// How many attempts may run at once (D38; at least one).
    private var maximumRunning = 1
    private var started = false
    /// Set once by `shutdown()`: no attempt starts after it, whatever else happens.
    private var stopping = false
    /// Callers of `shutdown()` waiting for every running attempt's result to be saved.
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []
    private var reportedSaveFailure = false
    /// Journals whose attempt's result is recorded in memory but not yet on disk; removed by the
    /// first save that succeeds.
    private var retiredJournals: Set<String> = []

    private let store: QueueStore?
    private let journals: JournalStore?
    /// Publishes held oversize results the person chooses to keep (M7).
    private let outputArea: OutputArea
    private let recovery: QueueRecovery
    private let makeJob: JobFactory
    /// Finished jobs kept as history; older ones are dropped (section 9.3 "limited history").
    public let historyLimit: Int

    public init(store: QueueStore?, journals: JournalStore?, recovery: QueueRecovery = QueueRecovery(),
                historyLimit: Int = 100, outputArea: OutputArea, makeJob: @escaping JobFactory) {
        self.store = store
        self.journals = journals
        self.outputArea = outputArea
        self.recovery = recovery
        self.historyLimit = historyLimit
        self.makeJob = makeJob
        (updates, continuation) = AsyncStream.makeStream(of: Update.self, bufferingPolicy: .bufferingNewest(512))
    }

    public static let restoredPauseReason = "Conversions from your last session are waiting. Resume the queue to start them."

    // MARK: Startup

    /// Loads the saved queue, reconciles it with attempt journals, and saves the result. Call once.
    @discardableResult
    public func start() -> [RecoveryNote] {
        guard !started else { return [] }
        let loaded = store?.load() ?? QueueStore.Loaded(jobs: [], paused: false, notes: [])
        let found = journals?.loadAll() ?? (journals: [], unreadable: [])
        let result = recovery.reconcile(jobs: loaded.jobs, journals: found.journals)
        var notes = loaded.notes
        if !found.unreadable.isEmpty {
            notes.append(RecoveryNote("Records of \(found.unreadable.count == 1 ? "one earlier conversion" : "\(found.unreadable.count) earlier conversions") could not be read.",
                                      detail: "Their files were left untouched. The records were kept for inspection."))
        }
        notes += result.notes
        jobs = result.jobs
        for index in jobs.indices where !jobs[index].isRunning {
            if let moved = Self.relocated(jobs[index]) {
                jobs[index] = moved
                notes.append(RecoveryNote("“\(moved.sourceName)” was found at its new location.", detail: moved.plan.source.path))
            }
        }
        paused = loaded.paused
        if jobs.contains(where: \.isQueued), !paused { pause(because: Self.restoredPauseReason) }
        started = true
        retiredJournals.formUnion(result.finishedJournals)
        commit()
        if !notes.isEmpty { continuation.yield(.notes(notes)) }
        return notes
    }

    // MARK: Commands

    public var snapshot: (jobs: [QueueJob], paused: Bool, pauseReason: String?) { (jobs, paused, pauseReason) }

    /// Adds a frozen job and starts it if the queue is idle and not paused.
    public func enqueue(_ job: QueueJob) {
        var job = job
        job.state = .queued
        jobs.append(job)
        commit()
        pump()
    }

    /// Queued: canceled immediately. Running: the attempt stops and cleans up (publication excepted).
    public func cancel(_ id: String, attemptID: String? = nil) {
        if let attempt = running[id] {
            guard attemptID == nil || attemptID == attempt.attemptID else { return }
            attempt.runnable.cancel()
            return
        }
        guard attemptID == nil, let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].isQueued else { return }
        jobs[index].state = .canceled(CancellationReport(stage: .preparing, cleanedUp: true))
        jobs[index].finished = Date()
        commit()
    }

    /// Removes a job that is not running. Its source and saved output are never touched; a held
    /// oversize result is deleted, so callers ask first.
    public func remove(_ id: String) {
        guard running[id] == nil else { return }
        if let job = jobs.first(where: { $0.id == id }) { discardHeld(job) }
        jobs.removeAll { $0.id == id }
        commit()
    }

    /// Removes all completed, failed, and canceled jobs, except those still holding a result.
    public func clearHistory() {
        jobs.removeAll(where: \.isClearable)
        commit()
    }

    /// Sets the order of the queued jobs; `queuedIDs` must name each queued job exactly once.
    public func reorder(_ queuedIDs: [String]) {
        let queued = jobs.filter(\.isQueued)
        guard Set(queuedIDs) == Set(queued.map(\.id)), queuedIDs.count == queued.count else { return }
        var reordered = queuedIDs.compactMap { id in queued.first { $0.id == id } }.makeIterator()
        for index in jobs.indices where jobs[index].isQueued {
            jobs[index] = reordered.next()!
        }
        commit()
    }

    /// Pause stops starting the next job; the running one continues.
    /// How many conversions may run at once (D38). Lowering it never stops a running one: the
    /// queue just starts nothing until fewer run.
    public func setMaximumRunning(_ count: Int) {
        maximumRunning = max(1, count)
        pump()
    }

    public func setPaused(_ paused: Bool) {
        self.paused = paused
        pauseReason = nil
        commit()
        pump()
    }

    /// A new attempt of the same frozen plan, queued at its current position.
    public func retry(_ id: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        switch jobs[index].state {
        case .failed, .canceled, .interrupted: break
        case .queued, .running, .completed: return
        }
        discardHeld(jobs[index])
        requeue(at: index)
        commit()
        pump()
    }

    /// An explicit relink or re-plan replaces the frozen plan and queues it again.
    public func replace(_ id: String, plan: ConversionPlan, asset: MediaAsset, relinkedSource: URL? = nil) {
        guard running[id] == nil, let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].replace(plan: plan, asset: asset)
        if let relinkedSource { jobs[index].sourceBookmark = QueueJob.bookmark(relinkedSource) }
        discardHeld(jobs[index])
        requeue(at: index)
        commit()
        pump()
    }

    public enum Adoption: Sendable, Hashable {
        case adopted(PublishedOutput)
        case rejected(String)
    }

    /// Keeps a file that was published before the app stopped, once it passes the same final
    /// check as any output. A file that changed, moved, or fails the check is left untouched.
    public func adopt(_ id: String,
                      check: @Sendable (_ path: String, _ expected: ExpectedOutput) async throws(CancellationError) -> [String]?) async -> Adoption {
        guard let job = jobs.first(where: { $0.id == id }), case .interrupted(let interruption) = job.state,
              interruption.kind == .outputFound, let path = interruption.outputPath, let recorded = interruption.outputFile else {
            return .rejected("There is no finished file to keep for this conversion.")
        }
        guard let identity = AttemptJournal.FileIdentity.of(path), identity.isSameFile(as: recorded), identity.size == recorded.size else {
            return .rejected("The file at \(path) changed or moved since it was found, so it was left as it is.")
        }
        let problems: [String]?
        do {
            problems = try await check(path, job.plan.expected)
        } catch {
            return .rejected("The check was canceled, so the file was left as it is.")
        }
        if let problems {
            return .rejected("The file did not pass its final check, so it was left as it is: \(problems.joined(separator: "; "))")
        }
        // The check awaited: recheck that nothing else changed this job meanwhile.
        guard let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].state == job.state else {
            return .rejected("The conversion changed while its file was being checked.")
        }
        let output = PublishedOutput.found(at: path, size: identity.size, plan: job.plan, attemptID: interruption.attemptID ?? "")
        jobs[index].state = .completed(output)
        jobs[index].finished = Date()
        commit()
        return .adopted(output)
    }

    /// Saves a held oversize result under the plan's name (the usual no-replace rules: an existing
    /// file is never touched and a free name is chosen). The result is reported as larger than
    /// its target, never as if it met it.
    public func publishHeld(_ id: String) -> Adoption {
        guard running[id] == nil, let index = jobs.firstIndex(where: { $0.id == id }),
              case .failed(let failure) = jobs[index].state, let held = failure.held else {
            return .rejected("There is no held file to save for this conversion.")
        }
        let plan = jobs[index].plan
        guard let stagedFile = AttemptJournal.FileIdentity.of(held.path), stagedFile.size == held.bytes else {
            return .rejected("The held file is no longer there, so nothing was saved. Retry to convert again.")
        }
        do {
            let reservation = try outputArea.reserve(directory: plan.outputDirectory, fileName: plan.outputFileName, attemptID: held.attemptID)
            // The same journal stages as an attempt's own publication, so a crash after the
            // rename is recognized and tied to this job (code review R02).
            var writer: AttemptJournalWriter?
            if let journals {
                var journal = journals.load(held.attemptID) ?? AttemptJournal(attemptID: held.attemptID, jobID: id)
                journal.stage = .publishing
                journal.stagingDirectory = held.stagingDirectory
                journal.stagedOutput = held.path
                journal.reservedPath = reservation.path
                journal.stagedFile = stagedFile
                journal.child = nil
                do {
                    writer = try AttemptJournalWriter(store: journals, journal: journal)
                } catch {
                    outputArea.release(reservation)
                    return .rejected("The file was not saved because Trimcode couldn't record the step on disk: \(error.localizedDescription)")
                }
            }
            let publication: OutputArea.Publication
            do {
                publication = try outputArea.publishStaged(held.path, stagingDirectory: held.stagingDirectory, reservation: reservation,
                                                           requestedFileName: plan.outputFileName, journal: writer)
            } catch {
                outputArea.release(reservation)
                writer?.update { $0.stage = .held }
                throw error
            }
            let output = PublishedOutput(path: publication.path, size: held.bytes, duration: plan.expected.duration, attemptID: held.attemptID,
                                         renamedForCollision: publication.renamedForCollision, cancelArrivedDuringPublication: false,
                                         exceededTargetBytes: held.targetBytes)
            jobs[index].state = .completed(output)
            jobs[index].finished = Date()
            // Until the completed state is durable, the journal is the only record of the publication.
            retiredJournals.insert(held.attemptID)
            commit()
            return .adopted(output)
        } catch {
            return .rejected("The file could not be saved to the destination: \(error). Check the folder and try again.")
        }
    }

    /// Removes a job's held oversize result (only the attempt's own files) and its journal.
    private func discardHeld(_ job: QueueJob) {
        guard let held = job.heldOutput else { return }
        OutputArea.removeStaging(held.stagingDirectory, ownedFiles: [held.path])
        journals?.remove(held.attemptID)
    }

    /// Checks attempts left by an earlier session again (for example once a still-running
    /// FFmpeg has exited) and cleans up what is now proven safe.
    @discardableResult
    public func recheck() -> [RecoveryNote] {
        guard let journals else { return [] }
        let found = journals.loadAll()
        let runningAttempts = Set(running.values.map(\.attemptID))
        let examined = jobs.filter { running[$0.id] == nil }
        let result = recovery.reconcile(jobs: examined, journals: found.journals.filter { !runningAttempts.contains($0.attemptID) })
        for job in result.jobs {
            if let index = jobs.firstIndex(where: { $0.id == job.id }) { jobs[index] = job }
        }
        retiredJournals.formUnion(result.finishedJournals)
        commit()
        if !result.notes.isEmpty { continuation.yield(.notes(result.notes)) }
        return result.notes
    }

    /// Quit path: stops scheduling first, then cancels every running attempt and waits until
    /// their results are saved. Waiting jobs stay queued (and are restored paused at the next
    /// launch); nothing starts after this is called, including when an attempt finishes meanwhile.
    public func shutdown() async {
        stopping = true
        guard !running.isEmpty else { return }
        for attempt in running.values { attempt.runnable.cancel() }
        await withCheckedContinuation { shutdownWaiters.append($0) }
    }

    public var hasActiveJob: Bool { !running.isEmpty }

    // MARK: Scheduling

    private func pump() {
        while running.count < maximumRunning, startNext() {}
    }

    /// Starts the first queued job; `false` when nothing was started.
    private func startNext() -> Bool {
        guard started, !stopping, !paused, let index = jobs.firstIndex(where: \.isQueued) else { return false }
        if let moved = Self.relocated(jobs[index]) { jobs[index] = moved }
        let jobID = jobs[index].id
        let attemptID = UUID().uuidString
        jobs[index].attempts.append(attemptID)
        jobs[index].state = .running(.preparing)
        jobs[index].finished = nil
        // Saved before anything is created, so a crash from here on is recognized as an
        // interruption, and journaled before the attempt may create files. Without both, nothing
        // starts: the job stays queued and the queue pauses (code review R02).
        guard save() else {
            requeue(at: index, droppingAttempt: true)
            publish()
            return false
        }
        var writer: AttemptJournalWriter?
        if let journals {
            do {
                writer = try AttemptJournalWriter(store: journals, journal: AttemptJournal(attemptID: attemptID, jobID: jobID))
            } catch {
                requeue(at: index, droppingAttempt: true)
                pause(because: "Trimcode couldn't record a conversion's progress on disk, so the queue was paused. Check free space on your \(PlatformText.systemDisk), then resume.",
                      detail: error.localizedDescription)
                commit()
                return false
            }
        }
        let runnable = makeJob(jobs[index].plan, attemptID, writer)
        running[jobID] = (attemptID, runnable)
        publish()
        Task.detached { _ = await runnable.run() }
        Task { [weak self] in
            for await event in runnable.events {
                await self?.handle(event, jobID: jobID, attemptID: attemptID)
            }
        }
        return true
    }

    private func handle(_ event: JobEvent, jobID: String, attemptID: String) {
        guard running[jobID]?.attemptID == attemptID, let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        switch event {
        case .stage(let stage):
            jobs[index].state = .running(stage)
            commit()
        case .progress(let status):
            continuation.yield(.progress(jobID: jobID, status))
        case .pass(let number, let count):
            continuation.yield(.pass(jobID: jobID, number: number, of: count))
        case .stalled(let seconds):
            continuation.yield(.stalled(jobID: jobID, seconds: seconds))
        case .note(let message):
            continuation.yield(.notes([RecoveryNote(message, detail: jobs[index].plan.outputFileName)]))
        case .finished(let outcome):
            switch outcome {
            case .completed(let output):
                jobs[index].state = .completed(output)
            case .failed(let failure):
                jobs[index].state = .failed(failure)
                if failure.kind == .toolsChanged {
                    pause(because: "FFmpeg or FFprobe changed, so the queue was paused. Review the waiting conversions before resuming.")
                }
            case .canceled(let report):
                jobs[index].state = .canceled(report)
            }
            jobs[index].finished = Date()
            running[jobID] = nil
            pruneHistory()
            // The result is durable before the evidence of the attempt goes away. A held
            // oversize result keeps its journal until the person decides (M7).
            if case .failed(let failure) = outcome, failure.held != nil {} else { retiredJournals.insert(attemptID) }
            commit()
            if running.isEmpty {
                let waiters = shutdownWaiters
                shutdownWaiters = []
                for waiter in waiters { waiter.resume() }
            }
            pump()
        }
    }

    private func pruneHistory() {
        let finished = jobs.filter(\.isClearable).sorted { ($0.finished ?? $0.added) > ($1.finished ?? $1.added) }
        guard finished.count > historyLimit else { return }
        let dropped = Set(finished.dropFirst(historyLimit).map(\.id))
        jobs.removeAll { dropped.contains($0.id) }
    }

    /// A job whose source is missing at its path but whose bookmark leads to the identical file.
    static func relocated(_ job: QueueJob) -> QueueJob? {
        #if os(Linux)
        return nil // No bookmarks: the person uses Locate.
        #else
        guard !FileManager.default.fileExists(atPath: job.plan.source.path), let bookmark = job.sourceBookmark else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil,
                                 bookmarkDataIsStale: &stale),
              let identity = try? MediaInspector.identity(of: url.path(percentEncoded: false)),
              let plan = job.plan.relocated(to: identity) else { return nil }
        var asset = job.asset
        asset.source = identity
        var moved = job
        moved.replace(plan: plan, asset: asset)
        moved.sourceBookmark = QueueJob.bookmark(url)
        return moved
        #endif
    }

    // MARK: Persistence

    /// Saves the queue; `true` only when the snapshot is durable. A failure pauses the queue
    /// (no new attempt starts on state that can't be restored) and is reported once.
    @discardableResult
    private func save() -> Bool {
        guard let store else {
            removeRetiredJournals()
            return true
        }
        do {
            try store.save(QueueSnapshot(jobs: jobs, paused: paused))
            reportedSaveFailure = false
            removeRetiredJournals()
            return true
        } catch {
            pause(because: Self.saveFailedPauseReason)
            if !reportedSaveFailure {
                reportedSaveFailure = true
                continuation.yield(.notes([RecoveryNote("The queue could not be saved, so it may not be restored after quitting.",
                                                        detail: error.localizedDescription)]))
            }
            return false
        }
    }

    public static let saveFailedPauseReason = "The queue could not be saved, so no new conversion starts. Check free space on your \(PlatformText.systemDisk), then resume."

    /// Journals of attempts whose results are now durable.
    private func removeRetiredJournals() {
        for attemptID in retiredJournals { journals?.remove(attemptID) }
        retiredJournals = []
    }

    /// Pauses with the reason shown on the queue; with `detail`, the reason is also posted as a note.
    private func pause(because reason: String, detail: String? = nil) {
        paused = true
        pauseReason = reason
        if let detail { continuation.yield(.notes([RecoveryNote(reason, detail: detail)])) }
    }

    /// Back to waiting; `droppingAttempt` when the attempt just added never started.
    private func requeue(at index: Int, droppingAttempt: Bool = false) {
        if droppingAttempt { jobs[index].attempts.removeLast() }
        jobs[index].state = .queued
        jobs[index].finished = nil
    }

    /// Saves, then publishes the jobs to observers.
    private func commit() {
        save()
        publish()
    }

    private func publish() {
        continuation.yield(.jobs(jobs, paused: paused, pauseReason: pauseReason))
    }
}
