import ConversionCore
import Foundation

/// Startup reconciliation of the saved queue against attempt journals (specification
/// sections 9.1 and 9.3).
///
/// - A job saved as running was interrupted; nothing is relaunched automatically.
/// - A child that may still be running (same PID *and* start time, or unverifiable) leaves its
///   attempt quarantined: no file of it is touched and nothing is signalled. A later check
///   cleans up once the child has exited.
/// - A staged file that already reached its destination (same device and inode) is offered to
///   the person; it is never re-published, deleted, or reported as a second success.
/// - Otherwise only the attempt's own staged file and empty staging directory are removed.
public struct QueueRecovery: Sendable {
    public var liveness: @Sendable (AttemptJournal.ChildIdentity) -> ProcessLiveness

    public init(liveness: @escaping @Sendable (AttemptJournal.ChildIdentity) -> ProcessLiveness = ProcessLiveness.of) {
        self.liveness = liveness
    }

    public struct Result: Sendable {
        public var jobs: [QueueJob]
        public var notes: [RecoveryNote]
        /// Journals that are finished with (the caller removes them after saving the jobs).
        public var finishedJournals: [String]
    }

    enum Finding: Equatable {
        /// The attempt had not created anything yet.
        case nothingWritten
        /// What cleaning up found and did.
        case cleaned(String)
        case stillRunning(Int32)
        case outputFound(String, AttemptJournal.FileIdentity)
    }

    public func reconcile(jobs: [QueueJob], journals: [AttemptJournal]) -> Result {
        var jobs = jobs
        var notes: [RecoveryNote] = []
        var finished: [String] = []
        var byAttempt = Dictionary(journals.map { ($0.attemptID, $0) }, uniquingKeysWith: { first, _ in first })

        for index in jobs.indices {
            let job = jobs[index]
            let attemptID: String? = switch job.state {
            case .running: job.attempts.last
            case .interrupted(let interruption) where interruption.kind == .stillRunning: interruption.attemptID
            default: nil
            }
            let journal = attemptID.flatMap { byAttempt.removeValue(forKey: $0) }
            switch job.state {
            case .running(let stage):
                let finding = journal.map(examine) ?? .nothingWritten
                jobs[index].state = .interrupted(interruption(finding, stage: stage, attemptID: attemptID))
                jobs[index].finished = Date()
                if case .stillRunning = finding {} else if let attemptID { finished.append(attemptID) }
            case .interrupted(let previous) where previous.kind == .stillRunning:
                guard let journal else {
                    jobs[index].state = .interrupted(Interruption(kind: .stopped, stage: previous.stage, attemptID: attemptID,
                                                                  detail: "The earlier FFmpeg process has finished."))
                    continue
                }
                let finding = examine(journal)
                jobs[index].state = .interrupted(interruption(finding, stage: previous.stage, attemptID: attemptID))
                if case .stillRunning = finding {} else { finished.append(journal.attemptID) }
            default:
                break
            }
        }

        // Journals no job claims as unfinished: a crash after the queue was saved but before the
        // journal was removed, or a queue file that could not be read.
        for journal in byAttempt.values.sorted(by: { $0.attemptID < $1.attemptID }) {
            let ownerIndex = jobs.firstIndex { $0.attempts.contains(journal.attemptID) }
            let owner = ownerIndex.map { jobs[$0] }
            // A held oversize result stays while its job still offers it (M7). Saving it uses the
            // publication stages: a file already renamed into place completes the job (code review
            // R02); otherwise the held file is left exactly as it is, never cleaned up.
            if let ownerIndex, case .failed(let failure) = jobs[ownerIndex].state, let held = failure.held, held.attemptID == journal.attemptID {
                if journal.stage == .held { continue }
                if let (path, identity) = publishedOutput(journal) {
                    _ = removeStaging(journal)
                    let plan = jobs[ownerIndex].plan
                    jobs[ownerIndex].state = .completed(.found(at: path, size: identity.size, plan: plan, attemptID: held.attemptID,
                                                               exceededTargetBytes: held.targetBytes))
                    notes.append(RecoveryNote("A larger file you chose to save was found at its destination.", detail: path))
                    finished.append(journal.attemptID)
                }
                continue
            }
            let finding = examine(journal)
            switch finding {
            case .stillRunning(let pid):
                notes.append(RecoveryNote(
                    "An FFmpeg process from an earlier session (process \(pid)) is still running.",
                    detail: "Its unfinished files are left alone until it exits."))
                continue
            case .outputFound(let path, _):
                if case .completed(let output)? = owner?.state, output.path == path {
                    break // Already recorded as completed: not a second success.
                }
                notes.append(RecoveryNote("A converted file from an earlier session was found and kept.", detail: path))
            case .cleaned(let detail):
                if owner == nil { notes.append(RecoveryNote("Unfinished files from an earlier session were removed.", detail: detail)) }
            case .nothingWritten:
                break
            }
            finished.append(journal.attemptID)
        }
        return Result(jobs: jobs, notes: notes, finishedJournals: finished)
    }

    func interruption(_ finding: Finding, stage: JobStage?, attemptID: String?) -> Interruption {
        switch finding {
        case .nothingWritten:
            Interruption(kind: .stopped, stage: stage, attemptID: attemptID, detail: "Nothing had been written yet.")
        case .cleaned(let detail):
            Interruption(kind: .stopped, stage: stage, attemptID: attemptID, detail: detail)
        case .stillRunning(let pid):
            Interruption(kind: .stillRunning, stage: stage, attemptID: attemptID, processID: pid,
                         detail: "FFmpeg process \(pid) from the earlier session may still be running. Its unfinished files are left alone until it exits.")
        case .outputFound(let path, let identity):
            Interruption(kind: .outputFound, stage: .publishing, attemptID: attemptID, outputPath: path, outputFile: identity,
                         detail: "The converted file had already been saved before VideoConverter stopped.")
        }
    }

    /// Decides what an attempt left behind, cleaning up only when that is proven safe.
    func examine(_ journal: AttemptJournal) -> Finding {
        if let child = journal.child {
            switch liveness(child) {
            case .running, .unverifiable: return .stillRunning(child.processID)
            case .exited: break
            }
        }
        if let (path, identity) = publishedOutput(journal) {
            _ = removeStaging(journal) // The published file is no longer in it; only owned leftovers go.
            return .outputFound(path, identity)
        }
        return removeStaging(journal)
    }

    /// Where a publishing attempt's staged file ended up, if it was renamed into place. Touches nothing.
    func publishedOutput(_ journal: AttemptJournal) -> (String, AttemptJournal.FileIdentity)? {
        guard let staged = journal.stagedFile, journal.stage == .publishing || journal.stage == .published else { return nil }
        if let path = journal.publishedPath, let identity = AttemptJournal.FileIdentity.of(path), identity.isSameFile(as: staged) {
            return (path, identity)
        }
        let stillStaged = journal.stagedOutput.flatMap(AttemptJournal.FileIdentity.of).map { $0.isSameFile(as: staged) } ?? false
        if !stillStaged, let found = findPublished(staged, reservedPath: journal.reservedPath) {
            return (found, AttemptJournal.FileIdentity.of(found) ?? staged)
        }
        return nil
    }

    /// The rename may have chosen a later collision name: look for the same inode in the destination.
    private func findPublished(_ staged: AttemptJournal.FileIdentity, reservedPath: String?) -> String? {
        guard let reservedPath else { return nil }
        let directory = (reservedPath as NSString).deletingLastPathComponent
        if let identity = AttemptJournal.FileIdentity.of(reservedPath), identity.isSameFile(as: staged) { return reservedPath }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        for name in names.sorted() where !name.hasPrefix(OutputArea.stagingPrefix) {
            let path = directory + "/" + name
            if let identity = AttemptJournal.FileIdentity.of(path), identity.isSameFile(as: staged) { return path }
        }
        return nil
    }

    private func removeStaging(_ journal: AttemptJournal) -> Finding {
        guard let staging = journal.stagingDirectory else { return .nothingWritten }
        var exists = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: staging, isDirectory: &exists) else {
            return .cleaned("The unfinished file had already been removed.")
        }
        if OutputArea.removeStaging(staging, ownedFiles: (journal.stagedOutput.map { [$0] } ?? []) + (journal.ownedFiles ?? [])) {
            return .cleaned("The unfinished file was removed.")
        }
        return .cleaned("Some files in \(staging) were not created by this conversion and were left in place.")
    }
}
