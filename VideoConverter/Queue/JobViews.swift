import ConversionCore
import ConversionRuntime
import SwiftUI

struct JobRow: View {
    let job: QueueJob
    let status: EncodingStatus?

    var body: some View {
        // Same anatomy as SourceRow: dated output names differ only in the middle, so the name
        // gets the full width and two lines, and the status moves under it.
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(job.plan.outputFileName).lineLimit(2).truncationMode(.middle)
                Text(JobSummary.short(job, status: status)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        } icon: {
            JobSummary.icon(job)
        }
        .help(job.plan.outputFileName)
        .accessibilityElement(children: .combine)
    }
}

enum JobSummary {
    static func short(_ job: QueueJob, status: EncodingStatus?) -> String {
        switch job.state {
        case .queued: "Waiting"
        case .running(.encoding):
            status?.estimate.fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "Encoding"
        case .running(let stage): stage.title
        case .completed: "Saved"
        case .failed: "Failed"
        case .canceled: "Canceled"
        case .interrupted(let interruption): interruption.kind == .outputFound ? "File found" : "Interrupted"
        }
    }

    /// Full status for the detail view and VoiceOver.
    static func status(_ job: QueueJob) -> String {
        switch job.state {
        case .queued: "Waiting"
        case .running(let stage): stage.title
        case .completed: "Completed"
        case .failed: "Failed"
        case .canceled: "Canceled"
        case .interrupted(let interruption):
            switch interruption.kind {
            case .stopped: "Interrupted"
            case .stillRunning: "Interrupted · FFmpeg still running"
            case .outputFound: "Interrupted · converted file found"
            }
        }
    }

    @ViewBuilder
    static func icon(_ job: QueueJob) -> some View {
        switch job.state {
        case .queued: Image(systemName: "clock")
        case .running: Image(systemName: "gearshape.2")
        case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .canceled: Image(systemName: "xmark.circle").foregroundStyle(.secondary)
        case .interrupted: Image(systemName: "exclamationmark.arrow.circlepath").foregroundStyle(.orange)
        }
    }

    /// "Encoding clip.mp4 · 42% · about 1 min left" (specification section 4.2).
    static func long(_ job: QueueJob, status: EncodingStatus?, stalled: Int?, pass: (number: Int, count: Int)? = nil) -> String {
        if case .running(.encoding) = job.state, status == nil, let pass, pass.count > 1 {
            return "Encoding \(job.plan.outputFileName) · Pass \(pass.number) of \(pass.count)"
        }
        let name = job.plan.outputFileName
        switch job.state {
        case .queued: return "\(name) is waiting"
        case .running(.encoding):
            var parts = ["Encoding \(name)"]
            if let status, status.passCount > 1 { parts.append("Pass \(status.pass) of \(status.passCount)") }
            if let fraction = status?.estimate.fraction { parts.append(fraction.formatted(.percent.precision(.fractionLength(0)))) }
            if let remaining = status?.estimate.remainingSeconds { parts.append(remainingText(remaining)) }
            if let stalled { parts.append("no progress for \(stalled) s, still working") }
            return parts.joined(separator: " · ")
        case .running(let stage): return "\(stage.title) \(name)…"
        case .completed(let output): return "Saved \(output.fileName)"
        case .failed(let failure): return "Conversion failed: \(failure.message)"
        case .canceled: return "Conversion of \(name) canceled"
        case .interrupted: return "Conversion of \(name) was interrupted"
        }
    }

    static func remainingText(_ seconds: Double) -> String {
        if seconds < 60 { return "less than a minute left" }
        let minutes = Int((seconds / 60).rounded())
        guard minutes >= 60 else { return "about \(minutes) min left" }
        return "about \(minutes / 60) hr" + (minutes % 60 == 0 ? "" : " \(minutes % 60) min") + " left"
    }
}

/// Bottom status area: stable location for progress and the queue summary (section 4.4).
struct ActivityBar: View {
    let model: AppModel

    var body: some View {
        let jobs = model.jobs
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                if let job = jobs.active {
                    progress(job)
                    Text(JobSummary.long(job, status: jobs.progress[job.id], stalled: jobs.stalled[job.id], pass: jobs.passes[job.id]))
                        .lineLimit(1).truncationMode(.middle)
                        .accessibilityLabel(JobSummary.long(job, status: jobs.progress[job.id], stalled: jobs.stalled[job.id], pass: jobs.passes[job.id]))
                        .accessibilityIdentifier("activityStatus")
                    if jobs.running.count > 1 {
                        Text("· \(jobs.running.count - 1) more converting").foregroundStyle(.secondary).fixedSize()
                    }
                    if !jobs.queued.isEmpty {
                        Text("· \(jobs.queued.count) waiting").foregroundStyle(.secondary).fixedSize()
                    }
                    Spacer()
                    Button("Cancel") { jobs.requestCancellation([job]) }
                        .accessibilityIdentifier("cancelConversionButton")
                    Button("Show Details") { model.workspace.selection = .job(job.id) }
                } else if jobs.paused, !jobs.queued.isEmpty {
                    Image(systemName: "pause.circle")
                    Text("Queue paused · \(jobs.queued.count) waiting")
                        .accessibilityIdentifier("activityStatus")
                    Spacer()
                    Button("Resume Queue") { jobs.setPaused(false) }
                        .accessibilityIdentifier("resumeQueueButton")
                } else if let job = jobs.latest {
                    JobSummary.icon(job)
                    Text(JobSummary.long(job, status: nil, stalled: nil)).lineLimit(1).truncationMode(.middle)
                        .accessibilityLabel(JobSummary.long(job, status: nil, stalled: nil))
                        .accessibilityIdentifier("activityStatus")
                    Spacer()
                    if case .completed(let output) = job.state {
                        Button("Reveal in Finder") { FinderActions.reveal(output.path) }
                        ShareLink(item: URL(filePath: output.path)) { Label("Share", systemImage: "square.and.arrow.up").labelStyle(.iconOnly) }
                            .help("Share the converted file")
                    }
                    Button("Show Details") { model.workspace.selection = .job(job.id) }
                } else {
                    ToolSummary(state: model.toolState)
                    Spacer()
                }
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
        }
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activityBar")
        .confirmationDialog(cancelTitle, isPresented: Binding(
            get: { jobs.pendingCancellation != nil },
            set: { if !$0 { jobs.pendingCancellation = nil } }
        ), presenting: jobs.pendingCancellation) { targets in
            Button(targets.count == 1 ? "Cancel Conversion" : "Cancel Conversions", role: .destructive) {
                jobs.cancelAttempts(targets)
            }
            Button("Keep Converting", role: .cancel) {}
        } message: { _ in
            Text("The unfinished file will be removed. Your original video is not affected.")
        }
        .confirmationDialog(discardTitle, isPresented: Binding(
            get: { jobs.pendingDiscard != nil },
            set: { if !$0 { jobs.pendingDiscard = nil } }
        ), presenting: jobs.pendingDiscard) { discard in
            Button(discard.retries ? "Delete and Retry" : "Delete", role: .destructive) { jobs.discardHeld(discard) }
            Button("Keep", role: .cancel) {}
        } message: { _ in
            Text("It is larger than the target size and hasn't been saved. To save it, choose Save Larger File in its details. Your original video is not affected.")
        }
    }

    private var discardTitle: String {
        let ids = model.jobs.pendingDiscard?.jobIDs ?? []
        guard ids.count == 1, let job = model.jobs.job(ids[0]) else { return "Delete \(ids.count) converted files?" }
        return "Delete the converted file “\(job.plan.outputFileName)”?"
    }

    private var cancelTitle: String {
        guard let targets = model.jobs.pendingCancellation, let first = targets.first else { return "Cancel Conversion?" }
        return targets.count == 1 ? "Cancel converting “\(first.name)”?" : "Cancel \(targets.count) conversions?"
    }

    @ViewBuilder
    private func progress(_ job: QueueJob) -> some View {
        Group {
            if case .running(.encoding) = job.state, let fraction = model.jobs.progress[job.id]?.estimate.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView() // Unknown duration or a non-encoding stage: indeterminate, never invented.
                    .progressViewStyle(.linear)
            }
        }
        .frame(width: 160)
        .accessibilityLabel("Conversion progress")
        .accessibilityIdentifier("conversionProgress")
    }
}

struct ToolSummary: View {
    let state: AppModel.ToolState

    var body: some View {
        switch state {
        case .checking:
            Label("Checking for FFmpeg…", systemImage: "hourglass").foregroundStyle(.secondary)
        case .ready(let snapshot):
            Label("FFmpeg \(snapshot.ffmpeg?.version.versionText ?? "") · FFprobe \(snapshot.ffprobe?.version.versionText ?? "")",
                  systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .unavailable(let snapshot):
            Label(snapshot.discovery.usedExplicitSelection
                  ? "The FFmpeg installation you chose can't be used."
                  : Planner.toolsNeededMessage,
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
        }
    }
}

struct JobContextMenu: View {
    let model: AppModel
    let job: QueueJob

    var body: some View {
        let jobs = model.jobs
        switch job.state {
        case .queued:
            Button("Move Up") { jobs.move(job.id, by: -1) }.disabled(!jobs.canMove(job.id, by: -1))
            Button("Move Down") { jobs.move(job.id, by: 1) }.disabled(!jobs.canMove(job.id, by: 1))
            Divider()
            Button("Cancel Conversion") { jobs.cancel(job.id) }
        case .running:
            Button("Cancel Conversion") { jobs.requestCancellation([job]) }
        case .completed(let output):
            Button("Open") { FinderActions.open(output.path) }
            Button("Reveal in Finder") { FinderActions.reveal(output.path) }
            Button("Copy File") { FinderActions.copy(output.path) }
            ShareLink(item: URL(filePath: output.path))
            Divider()
            Button("Remove from List") { jobs.remove(job.id) }
        case .failed, .canceled, .interrupted:
            Button("Retry") { jobs.retry(job.id) }
            Divider()
            Button("Remove from List") { jobs.remove(job.id) }
        }
    }
}

struct JobDetailView: View {
    let model: AppModel
    let job: QueueJob
    @State private var working = false

    var body: some View {
        let jobs = model.jobs
        Form {
            Section("Conversion") {
                LabeledContent("Status") {
                    Label { Text(JobSummary.status(job)) } icon: { JobSummary.icon(job) }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Status: \(JobSummary.status(job))")
                        .accessibilityIdentifier("jobStatus")
                }
                LabeledContent("Source", value: job.sourceName)
                LabeledContent("Settings", value: job.plan.summary)
                // One static text with the value in its label: a grouped LabeledContent exposed only
                // "Size" to accessibility on macOS (UI test finding; VoiceOver would miss the value).
                if let video = job.plan.video {
                    LabeledContent("Size", value: "\(video.width) × \(video.height)")
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Size: \(video.width) × \(video.height)")
                        .accessibilityAddTraits(.isStaticText)
                        .accessibilityIdentifier("jobDetailSize")
                }
                if job.attempts.count > 1 {
                    LabeledContent("Attempts", value: "\(job.attempts.count)")
                }
            }
            if let message = jobs.commandMessages[job.id] {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("jobMessage")
                }
            }
            stateSections
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private var stateSections: some View {
        let jobs = model.jobs
        switch job.state {
        case .queued:
            Section("Waiting") {
                let position = (jobs.queued.firstIndex { $0.id == job.id } ?? 0) + 1
                Text(jobs.paused ? "The queue is paused. This conversion is number \(position) in line."
                                 : position <= jobs.maximumRunning - jobs.running.count ? "Starting…" : "Waiting for earlier conversions to finish (number \(position) in line).")
                Text("These settings were frozen when the conversion was added. Changing the video's settings now makes a new conversion.")
                    .secondaryNote()
                HStack {
                    Button("Move Up") { jobs.move(job.id, by: -1) }.disabled(!jobs.canMove(job.id, by: -1))
                    Button("Move Down") { jobs.move(job.id, by: 1) }.disabled(!jobs.canMove(job.id, by: 1))
                    if jobs.paused {
                        Button("Resume Queue") { jobs.setPaused(false) }
                    }
                    Button("Cancel Conversion") { jobs.cancel(job.id) }
                }
            }
        case .running(let stage):
            Section(stage.title) {
                let status = jobs.progress[job.id]
                if stage == .encoding, let fraction = status?.estimate.fraction {
                    ProgressView(value: fraction) { Text(JobSummary.long(job, status: status, stalled: jobs.stalled[job.id], pass: jobs.passes[job.id])) }
                        .accessibilityLabel("Conversion progress")
                } else {
                    ProgressView { Text(JobSummary.long(job, status: status, stalled: jobs.stalled[job.id], pass: jobs.passes[job.id])) }
                }
                Button("Cancel Conversion") { jobs.requestCancellation([job]) }
            }
        case .completed(let output):
            Section("Result") {
                LabeledContent("Saved as", value: output.path).textSelection(.enabled)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Saved as \(output.path)")
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityIdentifier("jobOutputPath")
                LabeledContent("File size", value: Format.bytes(output.size))
                if let duration = output.duration { LabeledContent("Length", value: Format.duration(duration)) }
                if output.renamedForCollision {
                    Text("Another file already had the planned name, so this one was saved under a new name.")
                        .foregroundStyle(.secondary)
                }
                if let target = output.exceededTargetBytes {
                    Text("Saved at your request although it is larger than the \(TargetSizeBudget.describe(target)) target.")
                        .foregroundStyle(.secondary)
                }
                if output.cancelArrivedDuringPublication {
                    Text("The conversion had already finished when it was canceled, so the file was kept.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Open") { FinderActions.open(output.path) }
                        .accessibilityIdentifier("openOutputButton")
                    Button("Reveal in Finder") { FinderActions.reveal(output.path) }
                        .accessibilityIdentifier("revealOutputButton")
                    Button("Copy File") { FinderActions.copy(output.path) }
                        .help("Copy the file to paste it into Messages, Mail, or a chat")
                        .accessibilityIdentifier("copyOutputButton")
                    ShareLink(item: URL(filePath: output.path))
                        .accessibilityIdentifier("shareOutputButton")
                }
            }
        case .failed(let failure):
            Section("Problem") {
                Text(failure.message)
                    .accessibilityLabel(failure.message)
                    .accessibilityIdentifier("failureMessage")
                Text(failure.recovery).foregroundStyle(.secondary)
                Text(failure.held == nil ? "No output was saved. Your source video was not changed."
                                         : "The larger file is kept privately until you decide. Your source video was not changed.")
                    .foregroundStyle(.secondary)
                if let held = failure.held {
                    HStack {
                        Button("Save Larger File") { whileWorking { await model.saveHeld(job.id) } }
                        .disabled(working)
                        .accessibilityIdentifier("saveLargerButton")
                        Button("Retry Smaller") { model.retrySmaller(job.id) }
                            .help("Converts again at a lower bitrate based on the \(TargetSizeBudget.describe(held.bytes)) result, and deletes that result")
                            .accessibilityIdentifier("retrySmallerButton")
                        Button("Discard") { jobs.discardHeld(.init(jobIDs: [job.id], retries: false)) }
                    }
                }
                HStack {
                    // A retry repeats the same frozen settings; changing them makes a new draft.
                    Button("Retry") { jobs.retry(job.id) }
                    switch failure.kind {
                    case .sourceChanged:
                        Button("Locate File…") { locate() }
                        Button("Inspect Again") { reinspect() }.disabled(working)
                    case .toolsChanged:
                        Button("Update for Current FFmpeg") { model.replanForCurrentTools(job.id) }
                    case .encodeFailed where job.plan.video?.encoder.isHardware == true:
                        Button("Retry with Software Encoder") { model.retryWithSoftware(job.id) }
                            .accessibilityIdentifier("softwareRetryButton")
                    default:
                        EmptyView()
                    }
                    Button("Change Settings") { model.editAsNewDraft(job.id) }
                }
            }
            Section {
                DisclosureGroup("Details") { DiagnosticsView(diagnostics: failure.diagnostics) }
                Button("Copy Details") { FinderActions.copyText(failureReport(failure)) }
                    .help("Copy the problem, its details, and the FFmpeg command for troubleshooting")
                    .accessibilityIdentifier("copyDetailsButton")
            }
        case .canceled:
            Section("Canceled") {
                Text("The conversion was canceled and its unfinished file was removed.")
                HStack {
                    Button("Retry") { jobs.retry(job.id) }
                    Button("Remove from List") { jobs.remove(job.id) }
                }
            }
        case .interrupted(let interruption):
            interruptedSection(interruption)
        }
    }

    @ViewBuilder
    private func interruptedSection(_ interruption: Interruption) -> some View {
        let jobs = model.jobs
        Section("Interrupted") {
            switch interruption.kind {
            case .stopped:
                Text("Conversion was interrupted. Restart from the beginning.")
                    .accessibilityIdentifier("interruptionMessage")
                Text(interruption.detail).foregroundStyle(.secondary)
                HStack {
                    Button("Retry") { jobs.retry(job.id) }
                        .accessibilityIdentifier("retryButton")
                    Button("Remove from List") { jobs.remove(job.id) }
                }
            case .stillRunning:
                Text("Trimcode stopped while converting, and its FFmpeg process may still be running.")
                    .accessibilityIdentifier("interruptionMessage")
                Text(interruption.detail).foregroundStyle(.secondary)
                HStack {
                    Button("Check Again") { jobs.recheck() }
                        .accessibilityIdentifier("checkAgainButton")
                    Button("Retry") { jobs.retry(job.id) }
                        .help("Starts again in a new folder; the earlier files are not touched.")
                }
            case .outputFound:
                Text("The conversion had finished before Trimcode stopped.")
                    .accessibilityIdentifier("interruptionMessage")
                if let path = interruption.outputPath {
                    LabeledContent("File", value: path).textSelection(.enabled)
                }
                Text("Keep it after a final check, or remove this entry; the file itself is never deleted.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Keep This File") { whileWorking { await model.adopt(job.id) } }
                    .disabled(working)
                    .accessibilityIdentifier("keepFileButton")
                    if let path = interruption.outputPath {
                        Button("Reveal in Finder") { FinderActions.reveal(path) }
                    }
                    Button("Remove from List") { jobs.remove(job.id) }
                    if working { ProgressView().controlSize(.small) }
                }
            }
        }
    }

    /// Everything the failed job's page shows, as plain text.
    private func failureReport(_ failure: JobFailure) -> String {
        let d = failure.diagnostics
        var lines = ["Status: Failed", "Source: \(job.plan.source.path)", "Settings: \(job.plan.summary)"]
        if let video = job.plan.video { lines.append("Size: \(video.width) × \(video.height)") }
        lines += ["Attempts: \(job.attempts.count)", "", failure.message, failure.recovery, "",
                  "Stage: \(d.stage.title)", "Attempt: \(d.attemptID)"]
        if let status = d.exitStatus { lines.append("Exit: \(status)") }
        if let version = d.toolVersion { lines.append("FFmpeg: \(version)") }
        lines += d.mismatches.map { "• \($0)" }
        if !d.cleanup.isEmpty { lines.append("Cleanup: \(d.cleanup)") }
        if !d.arguments.isEmpty { lines += ["", d.displayCommand] }
        if !d.standardErrorTail.isEmpty { lines += ["", d.standardErrorTail] }
        return lines.joined(separator: "\n")
    }

    private func locate() {
        guard let url = SourcePanel.choose(startingAt: job.plan.source.path) else { return }
        whileWorking { await model.relink(job.id, to: url) }
    }

    private func reinspect() {
        whileWorking { await model.relink(job.id, to: URL(filePath: job.plan.source.path)) }
    }

    /// Disables the job's actions while `work` runs.
    private func whileWorking(_ work: @escaping @MainActor () async -> Void) {
        working = true
        Task {
            await work()
            working = false
        }
    }
}

/// Findings from startup recovery (corrupt or newer saved data, leftovers, found files).
struct RecoveryNotesView: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                ForEach(model.jobs.recoveryNotes) { note in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(note.message)
                        if let detail = note.detail {
                            Text(detail).secondaryNote().textSelection(.enabled)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("recoveryNote")
                }
            } header: {
                Text("After Restart")
            } footer: {
                Text("Files that were not certainly created by Trimcode are never deleted.")
            }
            Section {
                Button("Dismiss") {
                    model.jobs.dismissNotes()
                    model.workspace.selection = nil
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct DiagnosticsView: View {
    let diagnostics: JobDiagnostics

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Stage", value: diagnostics.stage.title)
            if let status = diagnostics.exitStatus { LabeledContent("Exit", value: status) }
            if let version = diagnostics.toolVersion { LabeledContent("FFmpeg", value: version) }
            ForEach(diagnostics.mismatches, id: \.self) { Text("• \($0)") }
            if !diagnostics.standardErrorTail.isEmpty {
                Text(diagnostics.standardErrorTail.suffix(4000)).font(.caption.monospaced()).textSelection(.enabled)
            }
            if !diagnostics.arguments.isEmpty {
                Text(diagnostics.displayCommand).font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
            }
        }
    }
}
