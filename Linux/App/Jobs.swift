import Adwaita
import ConversionCore
import ConversionRuntime
import Foundation

extension JobSummary {
    static func icon(_ job: QueueJob) -> (String, CSSClass?) {
        switch job.state {
        case .queued: ("document-open-recent-symbolic", .dimLabel)
        case .running: ("emblem-system-symbolic", nil)
        case .completed: ("object-select-symbolic", .success)
        case .failed: ("dialog-error-symbolic", .error)
        case .canceled: ("process-stop-symbolic", .dimLabel)
        case .interrupted: ("dialog-warning-symbolic", .warning)
        }
    }
}

/// One conversion: its state, what can be done now, and why it failed if it did.
@MainActor
struct JobPage {
    private let model: AppModel
    private let id: String
    private let job: @MainActor () -> QueueJob
    /// A file is being inspected, checked, or saved.
    private let working = Observed(false)

    init?(model: AppModel, id: String) {
        guard var last = model.jobs.job(id) else { return nil }
        (self.model, self.id) = (model, id)
        job = {
            last = model.jobs.job(id) ?? last
            return last
        }
    }

    func view() -> Widget {
        let model = model, id = id, job = job
        var facts: [Widget] = [
            Row.value("Status") { JobSummary.status(job()) },
            Row.value("Source") { job().sourceName },
            Row.value("Settings") { job().plan.summary },
        ]
        facts.append(Row.value("Size") { job().plan.video.map { "\($0.width) × \($0.height)" } ?? "" }.shown(when: { job().plan.video != nil }))
        facts.append(Row.value("Attempts") { "\(job().attempts.count)" }.shown(when: { job().attempts.count > 1 }))
        facts.append(Row.note { model.jobs.commandMessages[id] })
        let state = Box(spacing: 18).rebuilding({ job().state }) { state in sections(state) }
        return Page.scrolling([PreferencesGroup("Conversion", facts), state])
    }

    /// What the list's menu offers for a job.
    static func menu(_ model: AppModel, _ job: QueueJob) -> [[MenuItem]] {
        let jobs = model.jobs, id = job.id
        let window = Application.current.flatMap { gtk_application_get_active_window($0.gtkApplicationPointer) }.map { GtkWindow(borrowing: $0) }
        let remove = [MenuItem(label: "Remove from List") { jobs.remove(id) }]
        switch job.state {
        case .queued:
            return [[MenuItem(label: "Move Up", enabled: jobs.canMove(id, by: -1)) { jobs.move(id, by: -1) },
                     MenuItem(label: "Move Down", enabled: jobs.canMove(id, by: 1)) { jobs.move(id, by: 1) }],
                    [MenuItem(label: "Cancel Conversion") { jobs.cancel(id) }]]
        case .running: return [[MenuItem(label: "Cancel Conversion") { jobs.requestCancellation([job]) }]]
        case .completed(let output):
            return [[MenuItem(label: "Open") { FileActions.open(output.path, from: window) },
                     MenuItem(label: "Show in Files") { FileActions.reveal(output.path, from: window) },
                     MenuItem(label: "Copy File") { FileActions.copy(output.path, from: window) }], remove]
        case .failed, .canceled, .interrupted: return [[MenuItem(label: "Retry") { jobs.retry(id) }], remove]
        }
    }

    private func sections(_ state: QueueJob.State) -> [Widget] {
        let model = model, jobs = model.jobs, id = id, job = job, working = working
        let retry = Button.text("Retry") { jobs.retry(id) }
        let remove = Button.text("Remove from List") { jobs.remove(id) }
        func busy(_ button: Button) -> Button { button.enabled(when: { !working.value }) }
        func reveal(_ path: String) -> Button { withSelf(Button.text("Show in Files") {}) { FileActions.reveal(path, from: $0) } }
        switch state {
        case .queued:
            return [PreferencesGroup("Waiting", [
                Row.note {
                    let position = (jobs.queued.firstIndex { $0.id == id } ?? 0) + 1
                    return jobs.paused ? "The queue is paused. This conversion is number \(position) in line."
                        : position <= jobs.maximumRunning - jobs.running.count ? "Starting…" : "Waiting for earlier conversions to finish (number \(position) in line)."
                },
                Row.note("These settings were frozen when the conversion was added. Changing the video's settings now makes a new conversion."),
                Row.buttons([
                    Button.text("Move Up") { jobs.move(id, by: -1) }.enabled(when: { jobs.canMove(id, by: -1) }),
                    Button.text("Move Down") { jobs.move(id, by: 1) }.enabled(when: { jobs.canMove(id, by: 1) }),
                    Button.text("Resume Queue") { jobs.setPaused(false) }.shown(when: { jobs.paused }),
                    Button.text("Cancel Conversion") { jobs.cancel(id) },
                ]),
            ])]
        case .running(let stage):
            let box = Box(spacing: 8)
            box.append(Progress.view({ jobs.progress[id]?.estimate.fraction }))
            box.append(Row.caption("").following { $0.text = JobSummary.long(job(), status: jobs.progress[id], stalled: jobs.stalled[id], pass: jobs.passes[id]) })
            return [PreferencesGroup(stage.title, [Row.custom(box), Row.buttons([Button.text("Cancel Conversion") { jobs.requestCancellation([job()]) }])])]
        case .completed(let output):
            return [PreferencesGroup("Result", [
                Row.value("Saved As", output.path),
                Row.value("File Size", Format.bytes(output.size)),
                Row.value("Length", output.duration.map(Format.duration) ?? "").visible(output.duration != nil),
                Row.note { output.renamedForCollision ? "Another file already had the planned name, so this one was saved under a new name." : nil },
                Row.note { output.exceededTargetBytes.map { "Saved at your request although it is larger than the \(TargetSizeBudget.describe($0)) target." } },
                Row.note { output.cancelArrivedDuringPublication ? "The conversion had already finished when it was canceled, so the file was kept." : nil },
                Row.buttons([
                    withSelf(Button.text("Open") {}) { FileActions.open(output.path, from: $0) }.cssClass(.suggestedAction),
                    reveal(output.path),
                    withSelf(Button.text("Copy File") {}) { FileActions.copy(output.path, from: $0) },
                ]),
            ])]
        case .failed(let failure):
            var actions = [retry] // Repeats the same frozen settings; changing them makes a new draft.
            switch failure.kind {
            case .sourceChanged:
                actions.append(busy(withSelf(Button.text("Locate File…") {}) { locate(from: $0) }))
                actions.append(busy(Button.text("Inspect Again") { whileWorking { await model.relink(id, to: URL(filePath: job().plan.source.path)) } }))
            case .toolsChanged: actions.append(Button.text("Update for Current FFmpeg") { model.replanForCurrentTools(id) })
            case .encodeFailed where job().plan.video?.encoder.isHardware == true:
                actions.append(Button.text("Retry with Software Encoder") { model.retryWithSoftware(id) })
            default: break
            }
            actions.append(Button.text("Change Settings") { model.editAsNewDraft(id) })
            var rows: [Widget] = [
                Row.custom(Row.iconLine("dialog-error-symbolic", style: .error, text: failure.message)),
                Row.note(failure.recovery),
                Row.note(failure.held == nil ? "No output was saved. Your source video was not changed."
                                             : "The larger file is kept privately until you decide. Your source video was not changed."),
            ]
            if let held = failure.held {
                let smaller = Button.text("Retry Smaller") { model.retrySmaller(id) }
                smaller.tooltipText = "Converts again at a lower bitrate based on the \(TargetSizeBudget.describe(held.bytes)) result, and deletes that result"
                rows.append(Row.buttons([busy(Button.text("Save Larger File") { whileWorking { await model.saveHeld(id) } }), smaller,
                                         Button.text("Discard") { jobs.discardHeld(.init(jobIDs: [id], retries: false)) }]))
            }
            rows.append(Row.buttons(actions))
            return [PreferencesGroup("Problem", rows), details(failure)]
        case .canceled:
            return [PreferencesGroup("Canceled", [Row.note("The conversion was canceled and its unfinished file was removed."), Row.buttons([retry, remove])])]
        case .interrupted(let interruption):
            var rows: [Widget]
            switch interruption.kind {
            case .stopped:
                rows = [Row.note("Conversion was interrupted. Restart from the beginning."), Row.note(interruption.detail), Row.buttons([retry, remove])]
            case .stillRunning:
                retry.tooltipText = "Starts again in a new folder; the earlier files are not touched."
                rows = [Row.note("Trimcode stopped while converting, and its FFmpeg process may still be running."), Row.note(interruption.detail),
                        Row.buttons([Button.text("Check Again") { jobs.recheck() }, retry])]
            case .outputFound:
                rows = [Row.note("The conversion had finished before Trimcode stopped.")]
                if let path = interruption.outputPath { rows.append(Row.value("File", path)) }
                rows += [Row.note("Keep it after a final check, or remove this entry; the file itself is never deleted."),
                         Row.buttons([busy(Button.text("Keep This File") { whileWorking { await model.adopt(id) } })]
                             + (interruption.outputPath.map { [reveal($0)] } ?? []) + [remove])]
            }
            return [PreferencesGroup("Interrupted", rows)]
        }
    }

    private func details(_ failure: JobFailure) -> Widget {
        let diagnostics = failure.diagnostics, job = job
        func code(_ text: String) -> Widget {
            let label = Row.caption(text).cssClass(.monospace)
            label.selectable = true
            return Row.custom(label)
        }
        var rows: [Widget] = [Row.value("Stage", diagnostics.stage.title)]
        if let status = diagnostics.exitStatus { rows.append(Row.value("Exit", status)) }
        if let version = diagnostics.toolVersion { rows.append(Row.value("FFmpeg", version)) }
        if !diagnostics.mismatches.isEmpty { rows.append(Row.note(diagnostics.mismatches.map { "• \($0)" }.joined(separator: "\n"))) }
        if !diagnostics.standardErrorTail.isEmpty { rows.append(code(String(diagnostics.standardErrorTail.suffix(4000)))) }
        if !diagnostics.arguments.isEmpty { rows.append(code(diagnostics.displayCommand)) }
        let expander = ExpanderRow(title: "Details")
        for row in rows { expander.addRow(row) }
        let copy = withSelf(Button.text("Copy Details") {}) { $0.clipboard.setText(JobSummary.failureReport(job(), failure)) }
        copy.tooltipText = "Copy the problem, its details, and the FFmpeg command for troubleshooting"
        return PreferencesGroup("", [expander, Row.buttons([copy])])
    }

    private func withSelf(_ button: Button, _ action: @escaping @MainActor (Button) -> Void) -> Button {
        button.onClicked { [weak button] in if let button { action(button) } }
        return button
    }

    private func locate(from widget: Widget) {
        let path = job().plan.source.path, model = model, id = id
        whileWorking {
            guard let url = await FilePicker.file(title: "Locate “\((path as NSString).lastPathComponent)”", startingAt: (path as NSString).deletingLastPathComponent,
                                                  parent: widget) else { return }
            await model.relink(id, to: url)
        }
    }

    private func whileWorking(_ work: @escaping @MainActor () async -> Void) {
        let working = working
        working.value = true
        Task {
            await work()
            working.value = false
        }
    }
}

/// Progress that is known, or a spinner when it isn't: never an invented number.
@MainActor
enum Progress {
    static func view(_ fraction: @escaping @MainActor () -> Double?) -> Widget {
        let bar = ProgressBar().shown(when: { fraction() != nil }).hexpand().valign(.center)
        bar.setAccessibleLabel("Conversion progress")
        bar.following { $0.fraction = fraction() ?? 0 }
        let box = Box(orientation: GTK_ORIENTATION_HORIZONTAL)
        box.append(bar)
        if let spinner = Spinner() {
            spinner.setAccessibleLabel("Conversion in progress")
            box.append(spinner.shown(when: { fraction() == nil }))
        }
        return box
    }
}

@MainActor
enum Page {
    /// Groups in a centered column that scrolls.
    static func scrolling(_ groups: [Widget]) -> Widget {
        let box = Box(spacing: 18).margins(18)
        for group in groups { box.append(group) }
        let clamp = Clamp()
        clamp.maximumSize = 720
        clamp.child = box
        let scroll = ScrolledWindow(child: clamp)
        scroll.setPolicy(horizontal: GTK_POLICY_NEVER, vertical: GTK_POLICY_AUTOMATIC)
        return scroll
    }
}

/// What startup recovery found.
@MainActor
struct RecoveryPage {
    let model: AppModel

    func view() -> Widget {
        let model = model
        return Page.scrolling([
            PreferencesGroup("After Restart", description: "Files that were not certainly created by Trimcode are never deleted.", model.jobs.recoveryNotes.map { note in
                let row = Row.value(note.message, note.detail ?? "")
                row.titleLines = 0
                row.removeCSSClass("property")
                return row
            } + [Row.buttons([Button.text("Dismiss") {
                model.jobs.dismissNotes()
                model.workspace.selection = nil
            }])]),
        ])
    }
}

/// The bottom line: progress, what finished last, or which FFmpeg is used.
@MainActor
struct ActivityBar {
    let model: AppModel

    func view() -> Widget {
        let model = model, jobs = model.jobs
        let box = Box(orientation: GTK_ORIENTATION_HORIZONTAL, spacing: 12).margins(6)
        let progress = Progress.view { jobs.active.flatMap { jobs.progress[$0.id]?.estimate.fraction } }.shown(when: { jobs.hasActiveJob })
        progress.setSizeRequest(width: 140, height: -1)
        progress.hexpand = false
        let icon = Image(iconName: "")
        icon.following { icon in
            let paused = jobs.paused && !jobs.queued.isEmpty
            let (name, style): (String, CSSClass?) = paused ? ("media-playback-pause-symbolic", nil) : jobs.latest.map(JobSummary.icon) ?? {
                if case .unavailable = model.toolState { ("dialog-warning-symbolic", .warning) } else { ("", nil) }
            }()
            icon.iconName = name
            icon.visible = !jobs.hasActiveJob && !name.isEmpty
            for old in [CSSClass.success, .warning, .error, .dimLabel] { icon.removeCSSClass(old) }
            if let style { icon.addCSSClass(style) }
        }
        let text = Label("").hexpand().halign(.start)
        text.ellipsize = PANGO_ELLIPSIZE_MIDDLE
        text.xalign = 0
        text.following { $0.text = summary() }
        let output: @MainActor () -> String? = {
            guard !jobs.hasActiveJob, !(jobs.paused && !jobs.queued.isEmpty), case .completed(let output)? = jobs.latest?.state else { return nil }
            return output.path
        }
        let reveal = Button(label: "Show in Files").shown(when: { output() != nil })
        reveal.onClicked { [weak reveal] in if let path = output() { FileActions.reveal(path, from: reveal) } }
        let isPaused: @MainActor () -> Bool = { !jobs.hasActiveJob && jobs.paused && !jobs.queued.isEmpty }
        let children: [Widget] = [
            progress, icon, text, reveal,
            Button(label: "Cancel") { if let job = jobs.active { jobs.requestCancellation([job]) } }.shown(when: { jobs.hasActiveJob }),
            Button(label: "Resume Queue") { jobs.setPaused(false) }.shown(when: isPaused),
            Button(label: "Details") { if let job = jobs.active ?? jobs.latest { model.workspace.selection = .job(job.id) } }
                .shown(when: { !isPaused() && (jobs.active ?? jobs.latest) != nil }),
        ]
        for child in children { box.append(child) }
        return box
    }

    private func summary() -> String {
        let jobs = model.jobs
        if let job = jobs.active {
            return JobSummary.long(job, status: jobs.progress[job.id], stalled: jobs.stalled[job.id], pass: jobs.passes[job.id])
                + (jobs.running.count > 1 ? " · \(jobs.running.count - 1) more converting" : "")
                + (jobs.queued.isEmpty ? "" : " · \(jobs.queued.count) waiting")
        }
        if jobs.paused, !jobs.queued.isEmpty { return "Queue paused · \(jobs.queued.count) waiting" }
        if let job = jobs.latest { return JobSummary.long(job, status: nil, stalled: nil) }
        return switch model.toolState {
        case .checking: "Checking for FFmpeg…"
        case .ready(let snapshot): "FFmpeg \(snapshot.ffmpeg?.version.versionText ?? "") · FFprobe \(snapshot.ffprobe?.version.versionText ?? "")"
        case .unavailable(let snapshot): snapshot.discovery.usedExplicitSelection ? "The FFmpeg installation you chose can't be used." : Planner.toolsNeededMessage
        }
    }
}
