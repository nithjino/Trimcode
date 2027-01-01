import Adwaita
import ConversionCore
import ConversionRuntime
import Foundation

/// Shown when FFmpeg or FFprobe can't be used: what was tried, and what to do.
@MainActor
struct ToolSetup {
    let model: AppModel

    func view() -> Widget {
        let report = model.toolState.report, chosen = report?.usedExplicitSelection == true, model = model
        let page = MainWindow.status(chosen ? "The FFmpeg Installation You Chose Can't Be Used" : Planner.toolsNeededMessage,
                                     chosen ? "Trimcode keeps using the programs you chose and does not switch to another installation on its own."
                                            : "They are installed separately from Trimcode, for example with dnf. Trimcode never installs or changes them.",
                                     icon: "applications-utilities-symbolic")
        let box = Box(spacing: 18)
        if let report { box.append(Row.list(ToolKind.allCases.map { Row.custom(Self.line($0, report.status(for: $0))) })) }
        let buttons = Box(spacing: 12).halign(.center)
        buttons.append(Button(label: "Check Again") { Task { await model.checkTools() } }.cssClass(.pill).cssClass(.suggestedAction))
        let locate = Button(label: "Locate Tools…").cssClass(.pill)
        locate.onClicked { [weak locate] in Self.locate(model, parent: locate) }
        buttons.append(locate)
        if chosen { buttons.append(Button(label: "Use Automatic Discovery") { Task { await model.select(nil) } }.cssClass(.pill)) }
        let help = Button(label: "How to Install FFmpeg").cssClass(.pill).cssClass(.flat)
        help.onClicked { [weak help] in UriLauncher(uri: "https://rpmfusion.org/Howto/Multimedia").launch(parent: help) }
        buttons.append(help)
        box.append(buttons)
        let clamp = Clamp()
        clamp.maximumSize = 560
        clamp.child = box
        page.child = clamp
        return page
    }

    static func line(_ kind: ToolKind, _ status: ToolStatus) -> Widget {
        switch status {
        case .ready(let tool):
            return Row.iconLine("object-select-symbolic", style: .success, text: "\(kind.displayName) \(tool.version.versionText) found")
        case .problem(let problem):
            return Row.iconLine("dialog-error-symbolic", style: .error, text: "\(kind.displayName): \(problem.summary)", note: problem.recovery)
        }
    }

    /// Asks for ffmpeg, and for ffprobe only if it isn't beside it.
    static func locate(_ model: AppModel, parent: Widget?) {
        Task {
            guard let ffmpeg = await FilePicker.file(title: "Locate the ffmpeg Program", startingAt: "/usr/bin", parent: parent) else { return }
            let folder = ffmpeg.deletingLastPathComponent()
            var ffprobe = folder.appending(path: "ffprobe")
            if !FileManager.default.isExecutableFile(atPath: ffprobe.path(percentEncoded: false)) {
                guard let chosen = await FilePicker.file(title: "Locate the ffprobe Program", startingAt: folder.path(percentEncoded: false), parent: parent) else { return }
                ffprobe = chosen
            }
            await model.select(ToolSelection(ffmpegPath: ffmpeg.path(percentEncoded: false), ffprobePath: ffprobe.path(percentEncoded: false)))
        }
    }
}

/// Several videos selected (D52): what each will become, why any can't be converted, and the
/// actions that apply to all of them. Every video keeps its own settings.
@MainActor
struct Batch {
    let model: AppModel

    func view() -> Widget {
        let model = model, workspace = model.workspace, message = Observed<String?>(nil)
        let summary = Row.caption("").following { label in
            let count = workspace.selectedSources.count, ready = model.convertibleCount
            label.text = ready == count ? "All are ready. Each is converted with its own settings." : "\(ready) of \(count) are ready. Videos that aren't are skipped."
        }
        let title = Label("").cssClass(.title2).halign(.start).following { $0.text = "\(workspace.selectedSources.count) Videos Selected" }
        let heading = Box(spacing: 4)
        heading.append(title)
        heading.append(summary)
        let list = Box().rebuilding({ workspace.selectedSources.map(\.id) }) { ids in
            message.value = nil
            return [Row.list(ids.compactMap(row))]
        }
        let presets = Button(label: "Apply Preset")
        presets.onClicked { [weak presets] in
            presets?.showMenu([(Inspector.builtInPresets + model.customPresets).map { preset in
                MenuItem(label: model.menuTitle(preset), enabled: model.unavailableReason(preset) == nil) {
                    for source in workspace.selectedSources where source.asset != nil { workspace.applyPreset(source.id, preset) }
                }
            }], x: 0, y: presets?.height ?? 0)
        }
        let paste = Button(label: "Paste Settings").runs("app.paste-settings")
        paste.following {
            $0.tooltipText = workspace.copiedSettings == nil ? "Select one video and choose Copy Settings in the menu first"
                : "Apply the copied format, quality, and edits. Trims, subtitles, and file names stay as they are."
        }
        let convert = Button(label: "") {
            let added = model.convertSelection()
            guard added > 0 else { return }
            message.value = "Added \(added) \(added == 1 ? "conversion" : "conversions") to the queue."
            AppFeedback.announce(message.value ?? "")
        }.cssClass(.suggestedAction).enabled(when: { model.canConvert })
        convert.following {
            $0.label = model.primaryActionTitle
            $0.tooltipText = model.primaryActionHelp
        }
        let actions = WrapBox()! // Since libadwaita 1.7; the app needs 1.9.
        actions.childSpacing = 8
        actions.lineSpacing = 8
        for button in [convert, presets, paste, Button(label: "Join Into One Video").runs("app.join").shown(when: { workspace.selectedJoin != nil })] { actions.append(button) }
        let added = Row.caption("").following {
            $0.text = message.value ?? ""
            $0.visible = message.value != nil
        }
        return Page.scrolling([heading, actions, added, list])
    }

    private func row(_ id: String) -> Widget? {
        guard let name = model.workspace.source(id)?.fileName else { return nil }
        let model = model
        let blocked: @MainActor () -> String? = { model.workspace.source(id).flatMap(model.convertBlockedReason(for:)) }
        let row = ActionRow(title: name)
        row.useMarkup = false
        row.titleLines = 1
        let icon = Image(iconName: "")
        icon.following { $0.iconName = blocked() == nil ? "object-select-symbolic" : "dialog-warning-symbolic" }
        row.addPrefix(icon)
        return row.following { $0.subtitle = blocked() ?? model.analysis(for: id)?.plan?.summary ?? "" }
    }
}
