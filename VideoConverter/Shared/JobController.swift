import ConversionCore
import ConversionRuntime
import Foundation
import Observation

/// The main-actor view of the queue (specification sections 4.2, 9.2). The `ConversionQueue`
/// actor owns every transition and durable write; this mirrors its updates for the views and
/// forwards commands. Nothing here mutates a queued plan.
@MainActor @Observable
final class JobController {
    private(set) var jobs: [QueueJob] = []
    private(set) var progress: [String: EncodingStatus] = [:]
    private(set) var stalled: [String: Int] = [:]
    /// Current pass of a two-pass encode ("Pass 1 of 2").
    private(set) var passes: [String: (number: Int, count: Int)] = [:]
    private(set) var paused = false
    private(set) var pauseReason: String?
    /// Findings from startup recovery and later checks, until dismissed.
    private(set) var recoveryNotes: [RecoveryNote] = []
    /// Per-job messages from commands that could not be carried out (relink, adopt…).
    private(set) var commandMessages: [String: String] = [:]
    private(set) var isLoaded = false
    /// How many conversions may run at once (Settings › General, decision D38).
    private(set) var maximumRunning = 1
    /// Plays a sound when a conversion finishes (Settings › General; off by default).
    var playsCompletionSound: @MainActor () -> Bool = { false }
    var notifiesInBackground: @MainActor () -> Bool = { false }
    /// Called when a conversion starts running or stops (export priority for previews).
    @ObservationIgnored var activeChanged: @MainActor (Bool) -> Void = { _ in }
    /// The activity log (Window › Show Logs); tests leave it unset.
    @ObservationIgnored var logger: LogSink?
    var pendingCancellation: [CancellationTarget]?
    /// Asked before a command that would delete a held larger-than-target result (D60).
    var pendingDiscard: HeldDiscard?

    struct HeldDiscard {
        var jobIDs: [String]
        /// Retry the job after deleting its file, instead of removing it from the list.
        let retries: Bool
    }

    struct CancellationTarget {
        let jobID: String
        let attemptID: String
        let name: String
    }

    let queue: ConversionQueue

    init(queue: ConversionQueue) {
        self.queue = queue
        Task { await self.observe() }
    }

    func start(maximumRunning: Int) async {
        self.maximumRunning = max(1, maximumRunning)
        await queue.setMaximumRunning(maximumRunning)
        await queue.start()
        isLoaded = true
    }

    func setMaximumRunning(_ count: Int) {
        maximumRunning = max(1, count)
        Task { await queue.setMaximumRunning(count) }
    }

    // MARK: Reading

    func job(_ id: String) -> QueueJob? { jobs.first { $0.id == id } }

    /// The first running job (the activity bar shows it).
    var active: QueueJob? { jobs.first(where: \.isRunning) }
    var running: [QueueJob] { jobs.filter(\.isRunning) }
    var hasActiveJob: Bool { active != nil }
    /// Whether a job added now would start right away.
    var hasFreeSlot: Bool { running.count < maximumRunning }
    var queued: [QueueJob] { jobs.filter(\.isQueued) }
    /// Waiting, running, or needing review: shown in the Queue section, in queue order.
    var unfinished: [QueueJob] { jobs.filter { !$0.isFinished } }
    /// Completed, failed, or canceled; newest first.
    var history: [QueueJob] {
        jobs.filter(\.isFinished).sorted { ($0.finished ?? $0.added) > ($1.finished ?? $1.added) }
    }
    /// Most recently finished job, for the activity bar.
    var latest: QueueJob? { history.first }

    // MARK: Commands

    func enqueue(_ job: QueueJob) { enqueue([job]) }

    /// One task, so a batch keeps its order.
    func enqueue(_ added: [QueueJob]) {
        // Shown at once (as waiting); the queue's next update replaces the whole list.
        for job in added where self.job(job.id) == nil {
            jobs.append(job)
            log(job, isNew: true)
        }
        Task { for job in added { await queue.enqueue(job) } }
    }

    func cancel(_ id: String) { Task { await queue.cancel(id) } }

    func requestCancellation(_ jobs: [QueueJob]) {
        guard pendingCancellation == nil else { return }
        let targets = jobs.compactMap { job in
            job.attempts.last.map { CancellationTarget(jobID: job.id, attemptID: $0, name: job.plan.outputFileName) }
        }
        guard !targets.isEmpty else { return }
        if targets.contains(where: { (progress[$0.jobID]?.elapsedSeconds ?? 0) >= 10 }) {
            pendingCancellation = targets
        } else {
            cancelAttempts(targets)
        }
    }

    func cancelAttempts(_ targets: [CancellationTarget]) {
        Task {
            for target in targets { await queue.cancel(target.jobID, attemptID: target.attemptID) }
        }
    }

    /// Several held jobs removed at once are asked about together.
    func remove(_ id: String) {
        guard job(id)?.heldOutput == nil else {
            pendingDiscard = HeldDiscard(jobIDs: (pendingDiscard?.jobIDs ?? []) + [id], retries: false)
            return
        }
        Task { await queue.remove(id) }
    }

    func retry(_ id: String) {
        guard job(id)?.heldOutput == nil else {
            pendingDiscard = HeldDiscard(jobIDs: [id], retries: true)
            return
        }
        Task { await queue.retry(id) }
    }

    func discardHeld(_ discard: HeldDiscard) {
        Task {
            for id in discard.jobIDs {
                if discard.retries { await queue.retry(id) } else { await queue.remove(id) }
            }
        }
    }

    func setPaused(_ paused: Bool) { Task { await queue.setPaused(paused) } }
    func clearHistory() { Task { await queue.clearHistory() } }

    /// Moves a queued job up (-1) or down (+1) among the waiting jobs.
    func move(_ id: String, by offset: Int) {
        var order = queued.map(\.id)
        guard let index = order.firstIndex(of: id) else { return }
        let target = index + offset
        guard order.indices.contains(target) else { return }
        order.swapAt(index, target)
        Task { await queue.reorder(order) }
    }

    func canMove(_ id: String, by offset: Int) -> Bool {
        let order = queued.map(\.id)
        guard let index = order.firstIndex(of: id) else { return false }
        return order.indices.contains(index + offset)
    }

    func recheck() { Task { await queue.recheck() } }

    func dismissNotes() { recoveryNotes = [] }

    func addNote(_ note: RecoveryNote) {
        if !recoveryNotes.contains(note) { recoveryNotes.append(note) }
    }

    func setMessage(_ message: String?, for id: String) { commandMessages[id] = message }

    /// Quit path: stop starting jobs, cancel the running attempt (waiting jobs are kept for
    /// next time), and wait until its result is saved.
    func shutdown() async {
        await queue.shutdown()
    }

    // MARK: Questions

    var cancelTitle: String {
        guard let targets = pendingCancellation, let first = targets.first else { return "Cancel Conversion?" }
        return targets.count == 1 ? "Cancel converting “\(first.name)”?" : "Cancel \(targets.count) conversions?"
    }
    static let cancelMessage = "The unfinished file will be removed. Your original video is not affected."

    var discardTitle: String {
        let ids = pendingDiscard?.jobIDs ?? []
        guard ids.count == 1, let job = job(ids[0]) else { return "Delete \(ids.count) converted files?" }
        return "Delete the converted file “\(job.plan.outputFileName)”?"
    }
    static let discardMessage = "It is larger than the target size and hasn't been saved. To save it, choose Save Larger File in its details. Your original video is not affected."

    // MARK: Updates

    private func observe() async {
        for await update in queue.updates {
            switch update {
            case .jobs(let jobs, let paused, let reason):
                let before = Dictionary(self.jobs.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
                let wasActive = hasActiveJob
                self.jobs = jobs
                if hasActiveJob != wasActive { activeChanged(hasActiveJob) }
                self.paused = paused
                pauseReason = reason
                for job in jobs where before[job.id] != job.state {
                    if !job.isRunning {
                        progress[job.id] = nil
                        stalled[job.id] = nil
                        passes[job.id] = nil
                    }
                    // Jobs restored at launch arrive in the state they already had: not news.
                    if before[job.id] != nil || job.isRunning {
                        log(job, isNew: false)
                        announce(job)
                    }
                }
            case .progress(let id, let status):
                progress[id] = status
                stalled[id] = nil
            case .stalled(let id, let seconds):
                stalled[id] = seconds
            case .pass(let id, let number, let count):
                passes[id] = (number, count)
                progress[id] = nil // Each pass reports its own progress from zero.
                AppFeedback.announce("Pass \(number) of \(count).")
            case .notes(let notes):
                recoveryNotes.append(contentsOf: notes.filter { !recoveryNotes.contains($0) })
            }
        }
    }

    /// Each state a job reaches, with what went wrong when it fails. Progress ticks are not logged.
    private func log(_ job: QueueJob, isNew: Bool) {
        guard let logger else { return }
        let name = job.plan.outputFileName
        switch job.state {
        case .queued:
            let plan = job.plan
            logger.record(.conversion, isNew ? "Queued \(name)" : "\(name) is waiting again", details: """
                Source: \(plan.source.path)
                Destination: \(plan.outputDirectory)
                Expected: \(plan.expected.probeFormatName), \(plan.expected.video.map { "\($0.codec.rawValue) \($0.width)×\($0.height) \($0.pixelFormat)" } ?? "no video"), \
                audio \(plan.expected.audio.map { "\($0.codec.rawValue), \($0.channels) channels" } ?? "none"), \
                duration \(plan.expected.duration.map { String(describing: $0) } ?? "unknown") ± \(plan.expected.durationTolerance)
                """)
        case .running(let stage):
            logger.record(.conversion, "\(stage.title): \(name)")
        case .completed(let output):
            logger.record(.conversion, "Saved \(output.fileName)", details: output.path)
        case .failed(let failure):
            let diagnostics = failure.diagnostics
            var details = ["\(failure.kind.rawValue) while \(diagnostics.stage.title.lowercased())", failure.recovery]
            if !diagnostics.mismatches.isEmpty {
                details.append("What the final check found:\n" + diagnostics.mismatches.map { "• " + $0 }.joined(separator: "\n"))
            }
            if let status = diagnostics.exitStatus { details.append("FFmpeg ended: \(status)") }
            if !diagnostics.arguments.isEmpty { details.append("Command: " + diagnostics.displayCommand) }
            let errors = diagnostics.standardErrorTail.trimmingCharacters(in: .whitespacesAndNewlines)
            if !errors.isEmpty { details.append("FFmpeg's messages:\n" + errors) }
            if !diagnostics.cleanup.isEmpty { details.append("Cleanup: " + diagnostics.cleanup) }
            logger.record(.conversion, "Failed: \(name). \(failure.message)", details: details.joined(separator: "\n"), isError: true)
        case .canceled(let report):
            logger.record(.conversion, "Canceled \(name) while \(report.stage.title.lowercased())")
        case .interrupted(let interruption):
            logger.record(.conversion, "Interrupted: \(name)", details: interruption.detail, isError: true)
        }
    }

    /// Stage changes and completion only; never every progress tick (specification section 4.4).
    private func announce(_ job: QueueJob) {
        let name = job.plan.outputFileName
        let message: String? = switch job.state {
        case .running(.preparing): "Preparing \(name)."
        case .running(.encoding): "Encoding \(name)."
        case .running(.verifying): "Checking the converted file."
        case .running(.publishing): "Saving \(name)."
        case .completed(let output): "Conversion finished. Saved \(output.fileName)."
        case .failed(let failure): "Conversion failed. \(failure.message)"
        case .canceled: "Conversion of \(name) canceled."
        case .queued, .interrupted: nil
        }
        if let message { AppFeedback.announce(message) }
        if case .completed = job.state, playsCompletionSound() { AppFeedback.playCompletionSound() }
        guard notifiesInBackground() else { return }
        switch job.state {
        case .completed(let output):
            let details = [Format.bytes(output.size)] + (output.duration.map { [Format.duration($0)] } ?? [])
            AppFeedback.notify(title: "Converted \(output.fileName)", body: details.joined(separator: " · "), revealing: output.path)
        case .failed(let failure):
            AppFeedback.notify(title: "\(name) failed", body: failure.message, revealing: nil)
        default:
            break
        }
    }
}

extension JobStage {
    var title: String {
        switch self {
        case .preparing: "Preparing"
        case .encoding: "Encoding"
        case .verifying: "Checking output"
        case .publishing: "Saving"
        }
    }
}
