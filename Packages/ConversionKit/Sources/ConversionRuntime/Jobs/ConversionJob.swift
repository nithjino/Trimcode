import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import CLinux
import Glibc
#endif
import Foundation
import Synchronization

/// Executes one frozen plan as one attempt (specification sections 7.3, 9.1, 9.2):
/// preparing → encoding → verifying → publishing → completed, or failed / canceled.
///
/// - The job owns its child processes through the shared `ProcessRunner`; `cancel()` reaches
///   whichever child is running even if nobody observes `events`.
/// - FFmpeg writes only inside a private staging directory. Success requires exit 0, matching
///   probe results, a decode smoke test, and an atomic no-replace publication.
/// - Publication cannot be interrupted: a cancel arriving then is recorded and the finished
///   file is kept.
/// - Failure or cancellation removes only attempt-owned files.
public final class ConversionJob: Sendable, Identifiable {
    public let id: String
    public let plan: ConversionPlan
    public let events: AsyncStream<JobEvent>

    private let continuation: AsyncStream<JobEvent>.Continuation
    private let runner: ProcessRunner
    private let toolchain: ToolchainService
    private let outputArea: OutputArea
    private let stallThreshold: Duration
    /// Encode passes run at utility QoS (decision D29); probes and checks stay at normal priority.
    private let lowPriority: Bool
    private let control = Mutex(Control())
    /// Test seam: runs just before publication (late-collision and cancel-race tests).
    let beforePublication: (@Sendable () async -> Void)?
    /// Written before each step that creates or moves files (queue recovery, section 9.3).
    private let journal: AttemptJournalWriter?
    /// Verification seam: called synchronously at each crash window (after the journal write).
    private let checkpoint: (@Sendable (JobCheckpoint) -> Void)?

    private struct Control {
        var cancelRequested = false
        var publishing = false
        var cancelDuringPublication = false
        var child: ProcessHandle?
        var started = false
        /// A journal write that must precede the next step failed (code review R02).
        var journalFailed = false
    }

    public convenience init(plan: ConversionPlan, attemptID: String = UUID().uuidString, runner: ProcessRunner,
                toolchain: ToolchainService, outputArea: OutputArea, stallThreshold: Duration = .seconds(30),
                journal: AttemptJournalWriter? = nil, checkpoint: (@Sendable (JobCheckpoint) -> Void)? = nil,
                lowPriority: Bool = false) {
        self.init(plan: plan, attemptID: attemptID, runner: runner, toolchain: toolchain, outputArea: outputArea,
                  stallThreshold: stallThreshold, beforePublication: nil, journal: journal, checkpoint: checkpoint,
                  lowPriority: lowPriority)
    }

    init(plan: ConversionPlan, attemptID: String, runner: ProcessRunner, toolchain: ToolchainService, outputArea: OutputArea,
         stallThreshold: Duration, beforePublication: (@Sendable () async -> Void)?,
         journal: AttemptJournalWriter? = nil, checkpoint: (@Sendable (JobCheckpoint) -> Void)? = nil,
         lowPriority: Bool = false) {
        self.id = attemptID
        self.lowPriority = lowPriority
        self.journal = journal
        self.checkpoint = checkpoint
        self.plan = plan
        self.runner = runner
        self.toolchain = toolchain
        self.outputArea = outputArea
        self.stallThreshold = stallThreshold
        self.beforePublication = beforePublication
        (events, continuation) = AsyncStream.makeStream(of: JobEvent.self, bufferingPolicy: .bufferingNewest(64))
    }

    /// Idempotent. Before publication: stops the running child and removes partial output.
    /// During publication: recorded only; the completed file is kept.
    public func cancel() {
        let child = control.withLock { control -> ProcessHandle? in
            if control.publishing {
                control.cancelDuringPublication = true
                return nil
            }
            control.cancelRequested = true
            return control.child
        }
        child?.cancel()
    }

    private var isCancelRequested: Bool { control.withLock { $0.cancelRequested } }
    private var isJournalFailed: Bool { control.withLock { $0.journalFailed } }

    /// Writes a journal change that the next step depends on; `false` means the attempt must
    /// stop before that step (nothing is launched, published, or held unrecorded).
    private func record(_ change: (inout AttemptJournal) -> Void) -> Bool {
        guard let journal else { return true }
        if journal.update(change) { return true }
        control.withLock { $0.journalFailed = true }
        return false
    }

    /// Runs the attempt once and returns its outcome (also delivered as the final event).
    public func run() async -> JobOutcome {
        let first = control.withLock { control -> Bool in
            defer { control.started = true }
            return !control.started
        }
        precondition(first, "an attempt runs once; retry creates a new ConversionJob")

        #if canImport(Darwin)
        // Keep idle sleep from interrupting the export; display sleep stays allowed (section 10).
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Converting \(plan.outputFileName)"
        )
        #endif
        let outcome = await execute()
        #if canImport(Darwin)
        ProcessInfo.processInfo.endActivity(activity)
        #endif
        continuation.yield(.finished(outcome))
        continuation.finish()
        return outcome
    }

    // MARK: Pipeline

    private struct Attempt {
        var reservation: OutputReservation
        var stagingDirectory: String
        var stagedOutput: String
        /// Two-pass statistics files (M7), removed with the attempt.
        var passFiles: [String] = []
        /// Rendered captions and staged subtitles/fonts (M9), removed with the attempt.
        var accessoryFiles: [String] = []

        var ownedFiles: [String] { [stagedOutput] + passFiles + accessoryFiles }
    }

    private func execute() async -> JobOutcome {
        var diagnostics = JobDiagnostics(stage: .preparing, attemptID: id, toolVersion: plan.toolchain.ffmpeg.versionText,
                                         arguments: [], exitStatus: nil, standardErrorTail: "", mismatches: [], cleanup: "nothing created")
        continuation.yield(.stage(.preparing))
        if isCancelRequested { return .canceled(CancellationReport(stage: .preparing, cleanedUp: true)) }

        // Tools and source must be exactly what the plan was validated against (sections 6.1, 8.1).
        let snapshot = await toolchain.validatedSnapshot()
        guard let current = snapshot.fingerprint, current.matches(plan.toolchain),
              let ffmpeg = snapshot.ffmpeg, let ffprobe = snapshot.ffprobe else {
            return failure(.toolsChanged, "FFmpeg or FFprobe changed since this conversion was set up.",
                           "Review the settings and convert again.", diagnostics)
        }
        guard MediaInspector.isUnchanged(plan.source) else {
            return failure(.sourceChanged, "“\(plan.source.fileName)” changed or moved after it was inspected.",
                           "Add the video again so it can be inspected.", diagnostics)
        }
        if case .replacement(let replacement)? = plan.timeline?.audio, !MediaInspector.isUnchanged(replacement.source) {
            return failure(.sourceChanged, "The replacement audio “\(replacement.source.fileName)” changed or moved after it was chosen.",
                           "Choose the replacement audio again.", diagnostics)
        }
        if let changed = plan.timeline?.joined.first(where: { !MediaInspector.isUnchanged($0.source) }) {
            return failure(.sourceChanged, "The joined video “\(changed.source.fileName)” changed or moved after it was added.",
                           "Join it again.", diagnostics)
        }

        // Reserve and stage.
        var attempt: Attempt
        do {
            let reservation = try outputArea.reserve(directory: plan.outputDirectory, fileName: plan.outputFileName, attemptID: id)
            do {
                let staging = try outputArea.createStaging(for: reservation)
                attempt = Attempt(reservation: reservation, stagingDirectory: staging,
                                  stagedOutput: staging + "/output." + plan.container.fileExtension)
            } catch {
                outputArea.release(reservation)
                throw error
            }
        } catch {
            return destinationFailure(error, diagnostics)
        }
        diagnostics.cleanup = "staging \(attempt.stagingDirectory)"
        // From here on the attempt holds a name and a staging folder. Every early stop goes
        // through `stopped`, which releases and removes them; only a held result and a
        // publication return normally.
        do {
            return try await perform(&attempt, &diagnostics, ffmpeg: ffmpeg.path, ffprobe: ffprobe.path)
        } catch {
            return stopped(error, attempt, diagnostics)
        }
    }

    /// Why an attempt that owns a reservation and a staging folder stopped early.
    private enum Stop: Error {
        case failed(JobFailure.Kind, message: String, recovery: String)
        /// A journal write the next step depends on failed (code review R02).
        case journal
        case canceled(JobStage)
    }

    private func stopped(_ stop: Stop, _ attempt: Attempt, _ diagnostics: JobDiagnostics) -> JobOutcome {
        cleanUp(attempt)
        switch stop {
        case .failed(let kind, let message, let recovery):
            return failure(kind, message, recovery, diagnostics)
        case .journal:
            return journalFailure(diagnostics)
        case .canceled(let stage):
            return .canceled(CancellationReport(stage: stage, cleanedUp: FileStatus(path: attempt.stagingDirectory) == nil))
        }
    }

    /// Prepare, encode, verify, and publish (or hold) an attempt that already has its staging folder.
    private func perform(_ attempt: inout Attempt, _ diagnostics: inout JobDiagnostics,
                         ffmpeg: String, ffprobe: String) async throws(Stop) -> JobOutcome {
        let passCount = plan.video?.passCount ?? 1
        let logPrefix = attempt.stagingDirectory + "/pass"
        if passCount == 2 { attempt.passFiles = FFmpegArguments.Pass.files(logPrefix: logPrefix) }
        let owned = attempt
        guard record({
            $0.stagingDirectory = owned.stagingDirectory
            $0.stagedOutput = owned.stagedOutput
            $0.reservedPath = owned.reservation.path
            $0.ownedFiles = owned.passFiles
        }) else { throw .journal }
        checkpoint?(.preparing)
        if isCancelRequested { throw .canceled(.preparing) }

        // Accessory files (M9): rendered captions, staged subtitles and fonts, checked identities.
        // On failure, preparation has already removed what it created.
        let assets: AuxiliaryAssets
        switch await AccessoryStaging.prepare(plan, into: attempt.stagingDirectory, ffmpegPath: ffmpeg, runner: runner, run: ownedChildRun,
                                              willCreate: { path in
            // Journaled before the file exists, so recovery owns it even after a crash mid-way.
            self.record { $0.ownedFiles = ($0.ownedFiles ?? []) + [path] }
        }) {
        case .failure(.changed(let message)):
            throw .failed(.sourceChanged, message: message, recovery: "Choose the file again, then convert.")
        case .failure(.canceled):
            throw isJournalFailed ? .journal : .canceled(.preparing)
        case .failure(.failed(let message)):
            if isJournalFailed { throw .journal }
            if isCancelRequested { throw .canceled(.preparing) }
            throw .failed(.encodeFailed, message: message, recovery: "Check the subtitles, captions, and overlays, then convert again.")
        case .success(let prepared):
            attempt.accessoryFiles = prepared.files
            assets = prepared.assets
            for note in prepared.notes { continuation.yield(.note(note)) }
            let owned = attempt.passFiles + prepared.files
            guard record({ $0.ownedFiles = owned }) else { throw .journal }
        }
        if isCancelRequested { throw .canceled(.preparing) }

        // Encode.
        diagnostics.stage = .encoding
        journal?.update { $0.stage = .encoding }
        continuation.yield(.stage(.encoding))
        for number in 1...passCount {
            let pass = passCount == 2 ? FFmpegArguments.Pass(number: number, logPrefix: logPrefix) : nil
            if number > 1 {
                checkpoint?(.betweenPasses)
                // Cancel between passes never starts the next one, and both passes must run with the
                // same tools (section 8.1): a changed FFmpeg would mix statistics across builds.
                if isCancelRequested { throw .canceled(.encoding) }
                guard let now = await toolchain.validatedSnapshot().fingerprint, now.matches(plan.toolchain) else {
                    throw .failed(.toolsChanged, message: "FFmpeg changed between the two passes, so the conversion was stopped.",
                                  recovery: "Review the settings and convert again.")
                }
            }
            if passCount == 2 { continuation.yield(.pass(number, of: passCount)) }
            guard let arguments = FFmpegArguments.encode(plan, inputPath: plan.source.path, outputPath: attempt.stagedOutput, pass: pass,
                                                         assets: assets) else {
                throw .failed(.internalError, message: "Trimcode could not prepare this conversion.", recovery: "Report this problem.")
            }
            diagnostics.arguments = [ffmpeg] + arguments
            let encode: ProcessResult
            switch await runChild(ProcessRequest(executable: URL(filePath: ffmpeg), arguments: arguments,
                                                 workingDirectory: assets.workingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) },
                                                 standardOutputRetention: .tail(16 << 10), standardErrorRetention: .tail(64 << 10),
                                                 lowPriority: lowPriority),
                                  reportsProgress: true, pass: (number, passCount)) {
            case .launchFailed(let error):
                diagnostics.standardErrorTail = error.description
                throw .failed(.toolsChanged, message: "FFmpeg could not be started.", recovery: "Choose Check Again in Settings › Tools.")
            case .notLaunched:
                throw isJournalFailed ? .journal : .canceled(.encoding)
            case .finished(let result):
                encode = result
            }
            diagnostics.exitStatus = String(describing: encode.termination)
            diagnostics.standardErrorTail = encode.standardErrorText
            if isJournalFailed { throw .journal } // The child has exited (runChild waits for it).
            if isCancelRequested || encode.stopReason == .canceled { throw .canceled(.encoding) }
            guard encode.succeeded else {
                if diagnostics.standardErrorTail.contains("No space left on device") {
                    throw .failed(.diskFull, message: "The destination disk is full.",
                                  recovery: "Free some space or choose another destination, then convert again.")
                }
                let hardware = plan.video?.encoder.isHardware == true
                throw .failed(.encodeFailed, message: "FFmpeg could not convert “\(plan.source.fileName)”\(passCount == 2 ? " (pass \(number) of 2)" : "").",
                              recovery: hardware ? "The \(PlatformText.computer)'s video hardware failed. Retry with the software encoder, or choose another preset."
                                                 : "Review the settings or try another preset. Details show FFmpeg's message.")
            }
        }
        // Statistics and accessory files are only needed while encoding.
        for file in attempt.passFiles + attempt.accessoryFiles { unlink(file) }

        // Verify (section 9.1 step 5).
        diagnostics.stage = .verifying
        journal?.update { $0.stage = .verifying }
        continuation.yield(.stage(.verifying))
        checkpoint?(.verifying)
        let problems: [String]?
        do {
            problems = try await verify(attempt.stagedOutput, ffmpegPath: ffmpeg, ffprobePath: ffprobe)
        } catch {
            throw isJournalFailed ? .journal : .canceled(.verifying)
        }
        if let problems {
            if isJournalFailed { throw .journal }
            if isCancelRequested { throw .canceled(.verifying) }
            diagnostics.mismatches = problems
            throw .failed(.verificationFailed, message: "The converted file did not pass its final check, so it was not saved.",
                          recovery: "Try again; if it fails again, choose another preset. Details list what was wrong.")
        }
        if isCancelRequested { throw .canceled(.verifying) }
        // The file keeps the source's dates, so it sorts beside the recording (D32). Set before its
        // identity is journaled below. Cosmetic: a failure here never fails the conversion.
        #if canImport(Darwin) // Linux can't set a creation date.
        if let created = (try? FileManager.default.attributesOfItem(atPath: plan.source.path))?[.creationDate] {
            try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: attempt.stagedOutput)
        }
        #endif
        // The modification time to the nanosecond: `Date` (a Double) rounds it, so the copy wouldn't match.
        var status = stat()
        if stat(plan.source.path, &status) == 0 {
            #if os(Linux)
            let times = [timespec(tv_sec: 0, tv_nsec: utimeOmit), status.st_mtim]
            #else
            let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), status.st_mtimespec]
            #endif
            _ = utimensat(AT_FDCWD, attempt.stagedOutput, times, 0)
        }

        // Target size (M7): a larger result is checked and kept privately, never published as if it
        // met the target. The person decides: save it under a new name, retry smaller, or discard.
        if let limit = plan.expected.sizeLimitBytes, let size = AttemptJournal.FileIdentity.of(attempt.stagedOutput)?.size, size > limit {
            // Recovery keeps a held file only when its journal says so.
            guard record({
                $0.stage = .held
                $0.child = nil
            }) else { throw .journal }
            outputArea.release(attempt.reservation)
            diagnostics.cleanup = "held \(attempt.stagedOutput)"
            return .failed(JobFailure(
                kind: .oversize,
                message: "The converted file is \(TargetSizeBudget.describe(size)), larger than the \(TargetSizeBudget.describe(limit)) target, so it was not saved.",
                recovery: "Save it anyway under its name, retry with a smaller bitrate, or discard it.",
                diagnostics: diagnostics,
                held: HeldOutput(attemptID: id, stagingDirectory: attempt.stagingDirectory, path: attempt.stagedOutput,
                                 bytes: size, targetBytes: limit)))
        }

        // Publish: from here on, cancellation no longer applies.
        let proceed = control.withLock { control -> Bool in
            guard !control.cancelRequested else { return false }
            control.publishing = true
            return true
        }
        guard proceed else { throw .canceled(.verifying) }
        diagnostics.stage = .publishing
        let stagedFile = AttemptJournal.FileIdentity.of(attempt.stagedOutput)
        // Without this record a crash after the rename could not tie the output to this attempt.
        guard record({
            $0.stage = .publishing
            $0.child = nil
            $0.stagedFile = stagedFile
        }) else { throw .journal }
        continuation.yield(.stage(.publishing))
        checkpoint?(.publishing)
        await beforePublication?()
        let publication: OutputArea.Publication
        do {
            publication = try outputArea.publishStaged(attempt.stagedOutput, stagingDirectory: attempt.stagingDirectory,
                                                       reservation: attempt.reservation, requestedFileName: plan.outputFileName,
                                                       journal: journal) { self.checkpoint?(.published) }
        } catch {
            throw .failed(.publicationFailed, message: "The converted file could not be saved to the destination.",
                          recovery: "Check the destination folder and convert again.")
        }

        let size = FileStatus(path: publication.path)?.size ?? 0
        return .completed(PublishedOutput(
            path: publication.path, size: size, duration: plan.expected.duration, attemptID: id,
            renamedForCollision: publication.renamedForCollision,
            cancelArrivedDuringPublication: control.withLock { $0.cancelDuringPublication }
        ))
    }

    // MARK: Children

    private enum ChildResult {
        case launchFailed(ProcessLaunchError)
        case finished(ProcessResult)
        /// The attempt was canceled (or must stop) before the child was launched.
        case notLaunched
    }

    /// Launches a child registered for cancellation, forwarding progress and stall events.
    /// Nothing is launched once the attempt was canceled or a required journal write failed.
    private func runChild(_ request: ProcessRequest, reportsProgress: Bool, pass: (number: Int, count: Int) = (1, 1)) async -> ChildResult {
        if control.withLock({ $0.cancelRequested || $0.journalFailed }) { return .notLaunched }
        let handle: ProcessHandle
        do {
            handle = try runner.launch(request)
        } catch {
            return .launchFailed(error)
        }
        let cancelNow = control.withLock { control -> Bool in
            control.child = handle
            return control.cancelRequested
        }
        if cancelNow { handle.cancel() }
        // Our own unreaped child: its PID and start time are stable until it is reaped.
        // Recovery must know a child was launched: if that can't be recorded, stop it now
        // (the attempt then cleans up only after it has exited).
        if journal != nil, let identity = ProcessLiveness.identity(of: handle.processID, executable: handle.executable),
           !record({ $0.child = identity }) {
            handle.cancel()
        }
        var checkpointed = !reportsProgress

        let started = ContinuousClock.now
        let lastProgress = Mutex(ContinuousClock.now)
        let watchdog: Task<Void, Never>? = reportsProgress ? Task { [continuation, stallThreshold] in
            var reported = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let silence = ContinuousClock.now - lastProgress.withLock { $0 }
                if silence >= stallThreshold, !reported {
                    reported = true
                    continuation.yield(.stalled(seconds: Int(silence.components.seconds)))
                } else if silence < stallThreshold {
                    reported = false
                }
            }
        } : nil

        var parser = ProgressParser()
        var position: MediaTime?
        var lastEmit = ContinuousClock.now - .seconds(1)
        var result: ProcessResult?
        for await event in handle.events {
            switch event {
            case .standardOutput(let data) where reportsProgress:
                for report in parser.append(data) {
                    if !checkpointed {
                        checkpointed = true
                        checkpoint?(.encoding)
                    }
                    if let time = report.outTime { position = time }
                    lastProgress.withLock { $0 = ContinuousClock.now }
                    let now = ContinuousClock.now
                    guard now - lastEmit >= .milliseconds(250) || report.isEnd else { continue }
                    lastEmit = now
                    let elapsed = now - started
                    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                    continuation.yield(.progress(EncodingStatus(
                        position: position,
                        estimate: ProgressEstimate(position: position, duration: plan.expected.duration, speed: report.speed, elapsedSeconds: seconds),
                        speed: report.speed, elapsedSeconds: seconds, pass: pass.number, passCount: pass.count
                    )))
                }
            case .terminated(let final):
                result = final
            default:
                break
            }
        }
        watchdog?.cancel()
        control.withLock { $0.child = nil }
        journal?.update { $0.child = nil }
        if let result { return .finished(result) }
        return .finished(await handle.result())
    }

    /// Structural probe comparison plus a bounded decode smoke test. Returns problems, or nil.
    /// The probe and decode helpers are this attempt's children: cancel reaches them, and
    /// cleanup happens only after they exit.
    private func verify(_ path: String, ffmpegPath: String, ffprobePath: String) async throws(CancellationError) -> [String]? {
        try await OutputCheck.problems(path: path, expected: plan.expected, assetID: "verify-\(id)", ffmpegPath: ffmpegPath,
                                       ffprobePath: ffprobePath, runner: runner, run: ownedChildRun)
    }

    /// Helpers other than the encoder (accessory staging, verification) run as this attempt's
    /// children; a result that arrives after cancel or a failed journal write is not used.
    private var ownedChildRun: ChildRun {
        { request in
            switch await self.runChild(request, reportsProgress: false) {
            case .launchFailed(let error): return .failure(error)
            case .notLaunched: return nil
            case .finished(let result): return self.isCancelRequested || self.isJournalFailed ? nil : .success(result)
            }
        }
    }

    // MARK: Outcomes

    private func cleanUp(_ attempt: Attempt) {
        OutputArea.removeStaging(attempt.stagingDirectory, ownedFiles: attempt.ownedFiles)
        outputArea.release(attempt.reservation)
    }

    private func journalFailure(_ diagnostics: JobDiagnostics) -> JobOutcome {
        failure(.internalError, "Trimcode couldn't record this conversion's progress on disk, so it stopped before going further.",
                "Check that your \(PlatformText.systemDisk) has free space and that Trimcode's \(PlatformText.supportFolder) is writable, then convert again.",
                diagnostics)
    }

    private func failure(_ kind: JobFailure.Kind, _ message: String, _ recovery: String, _ diagnostics: JobDiagnostics) -> JobOutcome {
        .failed(JobFailure(kind: kind, message: message, recovery: recovery, diagnostics: diagnostics))
    }

    private func destinationFailure(_ error: any Error, _ diagnostics: JobDiagnostics) -> JobOutcome {
        let areaError = error as? OutputAreaError
        return switch areaError {
        case .directoryMissing?:
            failure(.destinationMissing, "The destination folder no longer exists.", "Choose another destination.", diagnostics)
        case .directoryNotWritable?:
            failure(.destinationNotWritable, "Trimcode can't save files in the destination folder.",
                    "Choose a folder you can write to.", diagnostics)
        case .unsupportedVolume?:
            failure(.destinationUnsupported, areaError?.errorDescription ?? "",
                    "Export to a folder on this \(PlatformText.computer), then copy the file.", diagnostics)
        case .insufficientSpace(let available)?:
            failure(.insufficientSpace,
                    "There is not enough free space at the destination (\(ByteCountFormatter.string(fromByteCount: available, countStyle: .file)) available).",
                    "Free some space or choose another destination.", diagnostics)
        default:
            failure(.destinationNotWritable, "Trimcode couldn't prepare the destination folder.",
                    "Choose another destination.", diagnostics)
        }
    }
}
