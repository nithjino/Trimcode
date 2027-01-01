import Adwaita
import ConversionCore
import ConversionRuntime
import Foundation

@MainActor
struct SettingsDialog {
    let model: AppModel

    func present(from parent: Widget) {
        let dialog = PreferencesDialog()
        for page in [general(dialog), tools(), subtitles(dialog), storage()] { dialog.add(page) }
        dialog.present(parent)
    }

    private func page(_ title: String, _ icon: String, _ groups: [PreferencesGroup]) -> PreferencesPage {
        let page = PreferencesPage(title: title, iconName: icon)
        for group in groups { page.add(group) }
        return page
    }

    // MARK: General

    private func general(_ dialog: PreferencesDialog) -> PreferencesPage {
        let model = model, preferences = model.preferences
        func choose() {
            Task { [weak dialog] in
                if let folder = await FilePicker.folder(title: "Choose Destination", startingAt: preferences.destinationFolder, parent: dialog) {
                    preferences.destination = .folder(folder)
                    model.applyPreferences()
                }
            }
        }
        let folder = Row.value("Folder") { preferences.destinationFolder?.tildePath ?? "" }
        folder.addSuffix(Button.icon("folder-open-symbolic", "Choose Folder", choose).valign(.center))
        let most = AppPreferences.maximumConcurrentConversions
        let concurrent = Row.number("Conversions at Once", caption: {
            "Each conversion already uses several cores, so more at once mostly helps short, audio-only, or hardware-encoded conversions. This computer allows up to \(most)."
        }, range: { 1...Double(most) }, get: { Double(preferences.concurrentConversions) }, set: {
            preferences.concurrentConversions = Int($0)
            model.jobs.setMaximumRunning(preferences.concurrentConversions)
        })
        concurrent.sensitive = most > 1
        let inputs = EditCompiler.timelineInputRange
        let presets = Box(spacing: 0).rebuilding({ model.customPresets }) { presets in
            guard !presets.isEmpty else { return [Row.caption("None yet. Choose Save as Preset… in a video's settings to save its format settings.")] }
            return [Row.list(presets.map { preset in
                let row = ActionRow(title: preset.name, subtitle: preset.summary)
                row.useMarkup = false
                row.addSuffix(Button.icon("user-trash-symbolic", "Delete \(preset.name)") { model.deleteCustomPreset(preset.id) }.valign(.center))
                return row
            })]
        }
        return page("General", "emblem-system-symbolic", [
            PreferencesGroup("New Conversions", description: "Applies to videos you add from now on. Videos already in the list keep their settings.", [
                Row.choice("Default Preset", options: {
                    (Inspector.builtInPresets.filter { model.unavailableReason($0) == nil || $0.id == preferences.defaultPresetID } + model.customPresets)
                        .map { Option($0.id, model.menuTitle($0)) }
                }, get: { preferences.defaultPresetID }, set: {
                    preferences.defaultPresetID = $0
                    model.applyPreferences()
                }),
                Row.choice("Save Converted Videos", options: {
                    [Option(false, "Next to the Original Video"), Option(true, preferences.destinationFolder == nil ? "In a Folder You Choose…" : "In One Folder")]
                }, get: { preferences.destinationFolder != nil }, set: { inFolder in
                    if inFolder { choose() }
                    preferences.destination = .besideSource
                    model.applyPreferences()
                }),
                folder.shown(when: { preferences.destinationFolder != nil }),
                Row.toggle("Play a Sound When a Conversion Finishes", get: { preferences.playsCompletionSound }, set: { preferences.playsCompletionSound = $0 }),
                Row.toggle("Notify When a Conversion Ends in the Background", get: { preferences.notifiesInBackground }, set: { preferences.notifiesInBackground = $0 }),
                Row.toggle("Convert at Lower Priority", help: "Keeps the computer responsive while converting. Conversions may take a little longer. Applies to conversions that start from now on.",
                           get: { preferences.lowPriorityConversions }, set: { preferences.lowPriorityConversions = $0 }),
                concurrent,
            ]),
            PreferencesGroup("Size Estimate", [
                Row.toggle("Estimate Output File Size", help: "Encodes a few short samples of the video each time you change its settings. This can use a lot of CPU, and the final file can be noticeably larger or smaller.",
                           get: { preferences.estimatesOutputSize }, set: { preferences.estimatesOutputSize = $0 }),
            ]),
            PreferencesGroup("Your Presets", [presets]),
            PreferencesGroup("Timeline Limits", description: "Each segment read, the replacement audio, and each caption or image is one FFmpeg input; FFmpeg opens them all at once. Higher limits allow longer loops but use more memory. Waiting conversions keep the limit they were planned with.", [
                Row.number("Most Inputs per Timeline", step: 8, caption: { "Default \(EditCompiler.defaultMaximumTimelineInputs), allowed \(inputs.lowerBound)–\(inputs.upperBound)" },
                           range: { Double(inputs.lowerBound)...Double(inputs.upperBound) },
                           get: { Double(preferences.maximumTimelineInputs) }, set: { preferences.maximumTimelineInputs = Int($0) }),
            ]),
        ])
    }

    // MARK: Tools

    private func tools() -> PreferencesPage {
        struct Key: Equatable {
            var isChecked: Bool
            var fingerprint: ToolchainFingerprint?
            var probed: Bool?
        }
        let model = model
        let found = Box(spacing: 18).rebuilding({
            Key(isChecked: model.toolState.snapshot != nil, fingerprint: model.toolState.snapshot?.fingerprint, probed: model.feasibility?.probe?.succeeded)
        }) { _ in
            guard let snapshot = model.toolState.snapshot else { return [Row.caption("Checking for FFmpeg and FFprobe…")] }
            return ToolKind.allCases.map { tool($0, snapshot.discovery.status(for: $0)) } + [installation(snapshot)] + capabilities(snapshot)
        }
        let locate = Button.text("Locate…") {}
        locate.onClicked { [weak locate] in ToolSetup.locate(model, parent: locate) }
        return page("Tools", "applications-utilities-symbolic", [
            PreferencesGroup("", description: "Trimcode uses FFmpeg and FFprobe that you install and maintain. It never downloads, installs, or modifies them.", [
                Row.buttons([locate, Button.text("Check Again") { Task { await model.checkTools() } },
                             Button.text("Use Automatic Discovery") { Task { await model.select(nil) } }.enabled(when: { model.explicitSelection != nil })]),
            ]),
            PreferencesGroup("", [found]),
        ])
    }

    private func tool(_ kind: ToolKind, _ status: ToolStatus) -> Widget {
        switch status {
        case .ready(let tool):
            var rows = [Row.value("Location", tool.path)]
            if tool.resolvedPath != tool.path { rows.append(Row.value("Resolves To", tool.resolvedPath)) }
            switch tool.versionSupport {
            case .tested: rows.append(Row.value("Version", tool.version.versionText))
            case .untested(let reason):
                let row = Row.value("Version", "\(tool.version.versionText) · untested")
                row.tooltipText = reason
                rows.append(row)
            }
            return PreferencesGroup(kind.displayName, rows)
        case .problem: return PreferencesGroup(kind.displayName, [Row.custom(ToolSetup.line(kind, status))])
        }
    }

    private func installation(_ snapshot: ToolchainSnapshot) -> Widget {
        let pairing = switch snapshot.discovery.pairing {
        case .sibling: "Found together"
        case .split: "Found in different folders"
        case .explicit: "Chosen by you"
        case .incomplete: "Incomplete"
        }
        var rows: [Widget] = [Row.value("Source", snapshot.discovery.usedExplicitSelection ? "Chosen by you" : "Found automatically"), Row.value("Pairing", pairing)]
        if let probe = model.feasibility?.probe { rows.append(Row.value("Test Inspection", probe.succeeded ? "Succeeded" : "Failed")) }
        switch model.configurationIssue {
        case .unreadable?: rows.append(Row.note("Your saved tool choice could not be read, so tools were found automatically."))
        case .unsupportedSchema?: rows.append(Row.note("Your saved tool choice came from a newer version of Trimcode, so tools were found automatically."))
        case nil: break
        }
        return PreferencesGroup("Installation", rows)
    }

    private func capabilities(_ snapshot: ToolchainSnapshot) -> [Widget] {
        switch snapshot.capabilities {
        case .available(let set)?:
            func list(_ title: String, _ names: [String], _ listed: (String) -> Bool) -> Widget {
                let row = ExpanderRow(title: title)
                for name in names { row.addRow(Row.value(name, listed(name) ? "Listed" : "Not in this build")) }
                return row
            }
            return [PreferencesGroup("Capabilities", description: "Listed means this FFmpeg build includes the component. Each preset still checks that its conversion works before it is offered.", [
                Row.value("Listed Components", "\(set.encoders.count) encoders · \(set.muxers.count) formats · \(set.filters.count) filters"),
                list("Encoders Used by Trimcode", CuratedCapabilities.encoders, set.listsEncoder), list("Filters Used for Editing", CuratedCapabilities.filters, set.listsFilter),
            ])]
        case .unavailable(let reason)?:
            return [PreferencesGroup("Capabilities", [
                Row.note("The list of components could not be read. Ordinary conversion stays available. Features that need a specific component will explain what is missing."),
                Row.note(reason),
            ])]
        case nil: return []
        }
    }

    // MARK: Subtitles

    private func subtitles(_ dialog: PreferencesDialog) -> PreferencesPage {
        let model = model, preferences = model.preferences
        let size = Format.bytes(SpeechModelFile.totalBytes), folder = model.speechModels.directory.path(percentEncoded: false).tildePath
        // Says what is downloaded, and that nothing is uploaded, before anything happens.
        let download: @MainActor () -> Void = { [weak dialog] in
            let alert = AlertDialog(heading: "Download the Speech Model?", body: "Creating subtitles needs a speech model. Trimcode will download \(size) from \(SpeechModelFile.host) once and keep it in:\n\n\(folder)\n\nAfter that everything happens offline on this computer. Your videos and audio are never uploaded. You can delete the model here at any time.")
            alert.addResponse("cancel", label: "Cancel")
            alert.addResponse("download", label: "Download \(size)", appearance: .suggested)
            alert.closeResponse = "cancel"
            alert.choose(parent: dialog) { response in
                guard response == "download" else { return }
                preferences.automaticSubtitles = true
                model.downloadSpeechModel()
            }
        }
        // A refused download turns the switch back off: the setting, not the click, decides.
        let asked = Observed(0)
        let isDownloading: @MainActor () -> Double? = { if case .downloading(let fraction) = model.speechModel { fraction } else { nil } }
        let bar = ProgressBar().shown(when: { isDownloading() != nil })
        bar.showText = true
        bar.following {
            $0.fraction = isDownloading() ?? 0
            $0.text = "Downloading \(size)…"
        }
        let get = Button.text("") { download() }.shown(when: { isDownloading() == nil && model.speechModel != .installed })
        get.following { button in if case .failed = model.speechModel { button.label = "Try Again…" } else { button.label = "Download \(size)…" } }
        return page("Subtitles", "media-view-subtitles-symbolic", [
            PreferencesGroup("", description: "Adds “Create Subtitles from Speech” to a video's Subtitles settings. It works offline: your videos, audio, and subtitles are never sent anywhere. It needs an FFmpeg with the whisper filter, which Fedora's and RPM Fusion's don't have.", [
                Row.toggle("Create Subtitles from Speech", get: {
                    _ = asked.value
                    return preferences.automaticSubtitles
                }, set: { on in
                    if on, model.speechModel != .installed {
                        download()
                        asked.value += 1
                    } else { preferences.automaticSubtitles = on }
                    if !on { model.cancelSpeechDownload() }
                }),
            ]),
            PreferencesGroup("Speech Model", description: "OpenAI's Whisper large-v3-turbo and Silero voice detection (both MIT licensed), downloaded from \(SpeechModelFile.host). The download is the only time this feature uses the internet.", [
                Row.value("Status") {
                    switch model.speechModel {
                    case .missing: "Not downloaded"
                    case .downloading: "Downloading"
                    case .installed: "Ready · \(size)"
                    case .failed(let message): message
                    }
                },
                Row.value("Kept In", folder),
                Row.custom(bar).shown(when: { isDownloading() != nil }),
                Row.buttons([
                    get,
                    Button.text("Cancel Download") { model.cancelSpeechDownload() }.shown(when: { isDownloading() != nil }),
                    Button.text("Delete Model") {
                        model.deleteSpeechModel()
                        if model.speechModel == .missing { preferences.automaticSubtitles = false }
                    }.shown(when: { model.speechModel == .installed }).enabled(when: { model.helper.running?.kind != .speech }),
                ]),
            ]).shown(when: { preferences.automaticSubtitles || model.speechModel != .missing }),
        ])
    }

    // MARK: Storage

    private func storage() -> PreferencesPage {
        let model = model, usage = Observed<Int64?>(nil), cleared = Observed<Int64?>(nil)
        let clear = Button.text("Clear Preview Cache") {
            Task {
                cleared.value = await model.previews.clear()
                usage.value = await model.previews.usage()
            }
        }.enabled(when: { usage.value != 0 })
        let row = Row.value("Preview Cache") { usage.value.map { "\(Format.bytes($0)) of \(Format.bytes(PreviewService.defaultLimitBytes))" } ?? "…" }
        return page("Storage", "drive-harddisk-symbolic", [
            PreferencesGroup("", description: "Still frames and short samples made for previews. The oldest are removed automatically when the cache is full. The preview currently shown is kept.", [
                row.working(on: { true }) { _ in usage.value = await model.previews.usage() },
                Row.value("Location", model.previews.directory.path(percentEncoded: false).tildePath),
                Row.buttons([clear]),
                Row.note { cleared.value.map { "Freed \(Format.bytes($0))." } },
            ]),
        ])
    }
}
