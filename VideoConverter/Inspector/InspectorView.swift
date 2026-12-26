import ConversionCore
import ConversionRuntime
import SwiftUI

/// Draft settings for the selected source (specification sections 4.2, 5). Every change goes
/// through the draft (revisioned). Pickers offer only curated combinations; format changes
/// adjust incompatible choices visibly, and the pure planner still blocks anything invalid.
struct InspectorView: View {
    enum Pane: String {
        case settings, fileInfo
    }

    let model: AppModel
    let sourceID: String
    @State private var savingPreset = false
    @State private var presetName = ""
    /// Settings, or the read-only File Info for the selected source (D21); kept per window.
    @SceneStorage("inspectorPane") private var pane: Pane = .settings

    private var capabilities: CapabilitySet? { model.capabilities }

    var body: some View {
        if let asset = model.workspace.source(sourceID)?.asset, let draft = model.workspace.draft(for: sourceID) {
            VStack(spacing: 0) {
                // Outside the Form, at its natural width: it can't widen the inspector.
                Picker("Inspector Pane", selection: $pane) {
                    Text("Settings").tag(Pane.settings)
                    Text("File Info").tag(Pane.fileInfo)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(.vertical, 8)
                .help("Settings for the conversion, or details of the source file")
                .accessibilityIdentifier("inspectorPanePicker")
                Divider()
                switch pane {
                case .settings:
                    // One planning pass for the whole form (code review R14); none for File Info.
                    if let analysis = model.analysis(for: sourceID) {
                        settingsForm(asset: asset, draft: draft, analysis: analysis)
                    }
                case .fileInfo:
                    FileInfoView(asset: asset)
                }
            }
            .sheet(isPresented: $savingPreset) {
                SavePresetSheet(name: $presetName, existing: model.customPresets.map(\.name)) { name in
                    if let preset = model.saveCustomPreset(named: name, from: draft.settings) {
                        model.workspace.applyPreset(sourceID, preset)
                    }
                }
            }
        }
    }

    private func settingsForm(asset: MediaAsset, draft: ConversionDraft, analysis: AppModel.DraftAnalysis) -> some View {
        let plan = analysis.plan
        let issues = analysis.issues
        let compiled = analysis.compiledEdits
        return Form {
            outputSection(draft.settings)
            videoSection(asset: asset, settings: draft.settings, plan: plan)
            EditsSection(model: model, sourceID: sourceID, asset: asset, settings: draft.settings, compiled: compiled, issues: issues)
            TimelineSections(model: model, sourceID: sourceID, asset: asset, settings: draft.settings, compiled: compiled, allIssues: issues)
            AccessorySections(model: model, sourceID: sourceID, asset: asset, settings: draft.settings, compiled: compiled, allIssues: issues)
            audioSection(asset: asset, settings: draft.settings, plan: plan)
            let notes = model.workspace.formatChangeNotes[sourceID] ?? []
            if !notes.isEmpty || !issues.isEmpty {
                Section("Before Converting") {
                    ForEach(notes, id: \.self) { note in
                        Label(note, systemImage: "arrow.triangle.2.circlepath").fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(issues) { IssueRow(issue: $0) }
                }
            }
            if let plan {
                CollapsibleSection("Advanced") {
                    DisclosureGroup("FFmpeg Command") {
                        Text(commandPreview(plan))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                        Text("Shown for reference. Trimcode runs FFmpeg directly, never through a shell.")
                            .secondaryNote()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func presetRow(_ preset: Preset, unavailable: Bool) -> some View {
        Text(unavailable ? "\(preset.name) (unavailable)" : preset.name)
            .tag(Optional(preset.id))
            .disabled(unavailable)
    }

    /// `undoName` registers the change for ⌘Z; text fields pass `nil` and keep their own typing undo.
    ///
    /// SwiftUI can read a control's binding once more after Remove from List drops the draft and
    /// before the inspector goes away, so the getter falls back to `settings`, the value the
    /// control was built with.
    private func binding<Value>(_ keyPath: WritableKeyPath<ConversionDraft.Settings, Value>, in settings: ConversionDraft.Settings,
                                undoName: String?) -> Binding<Value> {
        Binding(
            get: { (model.workspace.draft(for: sourceID)?.settings ?? settings)[keyPath: keyPath] },
            set: { value in model.workspace.editDraft(sourceID, undoName: undoName) { $0[keyPath: keyPath] = value } }
        )
    }

    // MARK: Output

    /// Always present, so editing a setting (which turns the preset into Custom) doesn't remove
    /// a row and shift everything below it under the pointer. While custom, the base preset's
    /// summary stays hidden underneath to hold the same height.
    @ViewBuilder
    private func presetSummary(current: Preset?, settings: ConversionDraft.Settings) -> some View {
        let base = current ?? settings.presetID.flatMap(model.preset)
        ZStack(alignment: .topLeading) {
            if let base {
                Text(base.summary)
                    .opacity(current == nil ? 0 : 1)
                    .accessibilityHidden(current == nil)
            }
            if current == nil {
                Text(base.map { "Changed from \($0.name). Save as a preset to reuse these settings." }
                     ?? "Custom settings. Save as a preset to reuse them.")
            }
        }
        .secondaryNote(wraps: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func outputSection(_ settings: ConversionDraft.Settings) -> some View {
        let currentPreset = model.matchingPreset(settings)
        // Why each built-in preset can't be used here, worked out once per evaluation.
        let unavailable = PresetRegistry.builtIn.reduce(into: [PresetID: String]()) { reasons, preset in
            reasons[preset.id] = PresetRegistry.unavailableReason(preset, capabilities: capabilities, hardware: model.hardware)
        }
        CollapsibleSection("Output") {
            Picker("Preset", selection: Binding<PresetID?>(
                get: { currentPreset?.id },
                set: { id in if let preset = id.flatMap(model.preset) { model.workspace.applyPreset(sourceID, preset) } }
            )) {
                ForEach(PresetRegistry.builtIn) { presetRow($0, unavailable: unavailable[$0.id] != nil) }
                if !model.customPresets.isEmpty {
                    Divider()
                    ForEach(model.customPresets) { preset in
                        presetRow(preset, unavailable: PresetRegistry.unavailableReason(preset, capabilities: capabilities,
                                                                                        hardware: model.hardware) != nil)
                    }
                }
                if currentPreset == nil {
                    Text("Custom").tag(PresetID?.none)
                }
            }
            .accessibilityIdentifier("presetPicker")
            presetSummary(current: currentPreset, settings: settings)
            Button("Save as Preset…") { savingPreset = true }
                .accessibilityIdentifier("savePresetButton")
                .help("Save this format and its encoding settings to use for other videos")
            if !unavailable.isEmpty {
                DisclosureGroup("Unavailable presets") {
                    ForEach(PresetRegistry.builtIn.filter { unavailable[$0.id] != nil }) { preset in
                        Text("\(preset.name): \(unavailable[preset.id] ?? "")").secondaryNote()
                    }
                }
            }

            Picker("Format", selection: Binding(
                get: { settings.container },
                set: { model.workspace.changeContainer(sourceID, to: $0, capabilities: capabilities) }
            )) {
                ForEach(ProfileRegistry.orderedContainers) { container in
                    Text(container.displayName).tag(container.id)
                }
            }
            .accessibilityIdentifier("formatPicker")
            TextField("File name", text: binding(\.outputFileName, in: settings, undoName: nil))
                .accessibilityIdentifier("outputFileName")
            TextField("Title", text: Binding(
                get: { settings.title ?? "" },
                set: { value in model.workspace.editDraft(sourceID) { $0.title = value.isEmpty ? nil : value } }
            ), prompt: Text("None"))
            .help("Written into the file's metadata. Other metadata from the source is not copied.")
            LabeledContent("Destination") {
                HStack {
                    Text((settings.outputDirectory as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .help(settings.outputDirectory)
                    Button("Choose…") {
                        if let folder = DestinationPanel.choose(startingAt: settings.outputDirectory) {
                            model.workspace.editDraft(sourceID, undoName: "Destination") { $0.outputDirectory = folder }
                        }
                    }
                }
            }
        }
    }

    // MARK: Video

    @ViewBuilder
    private func videoSection(asset: MediaAsset, settings: ConversionDraft.Settings, plan: ConversionPlan?) -> some View {
        let container = ProfileRegistry.containers[settings.container]
        let profile = ProfileRegistry.videoEncoders[settings.video.encoder]
        // Audio-only formats (D36) leave the picture out.
        if let container, container.audioOnly {
            CollapsibleSection("Video") {
                Text("\(container.displayName) files have no picture.").secondaryNote()
            }
        } else {
            CollapsibleSection("Video") {
                if asset.videoStreams.count > 1 {
                    Picker("Track", selection: Binding(
                        get: { settings.videoStreamIndex },
                        set: { model.workspace.selectVideoStream(sourceID, $0) }
                    )) {
                        ForEach(asset.videoStreams) { stream in
                            Text("Track \(stream.index) · \(Format.codec(stream.codecName))").tag(Optional(stream.index))
                        }
                    }
                }
                // Shown only for HDR and Dolby Vision sources (D51).
                if let video = settings.selectedVideo(in: asset)?.video, video.hdrName != nil {
                    HDRRows(video: video, settings: settings, toneMap: binding(\.edits.toneMapHDR, in: settings, undoName: "Dynamic Range")) {
                        model.workspace.changeVideoEncoder(sourceID, to: $0)
                    }
                }
                Picker("Codec", selection: Binding(
                    get: { settings.video.encoder },
                    set: { model.workspace.changeVideoEncoder(sourceID, to: $0) }
                )) {
                    ForEach(container?.videoEncoders ?? [], id: \.self) { encoder in
                        let label = videoEncoderLabel(encoder)
                        Text(label.text).tag(encoder).disabled(!label.enabled)
                    }
                    // Stream copy only where the source's codec fits the container as it is (M7).
                    let sourceCodec = settings.videoStreamIndex.flatMap { asset.stream(at: $0) }?.codecName
                    if StreamCopy.canCopyVideo(sourceCodec, into: settings.container) || settings.video.encoder == .copy {
                        Divider()
                        Text("Keep Original (\(Format.codec(sourceCodec)), no re-encoding)").tag(EncoderID.copy)
                    }
                }
                .accessibilityIdentifier("videoCodecPicker")
                if settings.video.encoder == .copy {
                    Text("The video is kept exactly as it is: faster and lossless, but trimming, cropping, resizing, rotating, and frame rate changes aren't available.")
                        .secondaryNote(wraps: true)
                }
                if let profile {
                    rateControls(profile, settings: settings, plan: plan)
                    // Only codecs with a fine quality scale (D55).
                    if QualitySearch(encoder: profile.encoder) != nil {
                        HelperControls(model: model, sourceID: sourceID, kind: .quality, identifier: "findQualityButton",
                                       title: "Find Smallest Size That Looks the Same",
                                       blocked: model.qualitySearchBlockedReason(plan)) {
                            if let plan { model.findQuality(sourceID, plan: plan) }
                        }
                        .help("Encodes short samples at several qualities, compares each with the original, and sets the smallest that still looks the same. Can take a few minutes.")
                    }
                    if profile.speeds.count > 1 {
                        Picker("Speed", selection: binding(\.video.speed, in: settings, undoName: "Speed")) {
                            ForEach(profile.speeds, id: \.value) { Text($0.label).tag($0.value) }
                        }
                        .help("Slower encoding usually gives a smaller file at the same quality.")
                    }
                }
                if let video = settings.selectedVideo(in: asset)?.video {
                    SizeControls(model: model, sourceID: sourceID, video: video, edits: settings.edits, plan: plan)
                }
            }
        }
    }

    /// "H.264 (Apple hardware)" plus why it can't be chosen right now, if so.
    private func videoEncoderLabel(_ encoder: EncoderID) -> (text: String, enabled: Bool) {
        guard let profile = ProfileRegistry.videoEncoders[encoder] else { return (encoder.rawValue, false) }
        if !(capabilities?.listsEncoder(encoder.rawValue) ?? true) { return ("\(profile.displayName) (not in this FFmpeg)", false) }
        guard profile.isHardware else { return (profile.displayName, true) }
        switch model.hardware[encoder] ?? .unchecked {
        case .usable: return (profile.displayName, true)
        case .unchecked: return ("\(profile.displayName) (checking…)", false)
        case .unusable: return ("\(profile.displayName) (unavailable on this Mac)", false)
        }
    }

    private func ratePicker(_ profile: VideoEncoderProfile, settings: ConversionDraft.Settings) -> some View {
        Picker("Rate", selection: Binding(
            get: { settings.video.rateControl.mode ?? .quality },
            set: { mode in
                model.workspace.editDraft(sourceID, undoName: "Rate Mode") {
                    switch mode {
                    case .quality: $0.video.rateControl = .quality(profile.defaultQuality ?? 0)
                    case .averageBitrate: $0.video.rateControl = .averageBitrate(bitsPerSecond: profile.defaultBitrate)
                    case .targetSize: $0.video.rateControl = .targetSize(bytes: 25 * TargetSizeBudget.bytesPerMiB)
                    }
                }
            }
        )) {
            ForEach(profile.rateModes, id: \.self) { mode in
                switch mode {
                case .quality: Text("Quality").tag(mode)
                case .averageBitrate: Text("Bitrate").tag(mode)
                case .targetSize: Text("Target Size").tag(mode)
                }
            }
        }
        // A pop-up like Codec and Speed. A segmented control needs 275 pt, more than the row has at
        // the inspector's default width, and any later layout pass widened the inspector to fit it.
        .accessibilityIdentifier("rateModePicker")
    }

    @ViewBuilder
    private func rateControls(_ profile: VideoEncoderProfile, settings: ConversionDraft.Settings, plan: ConversionPlan?) -> some View {
        if profile.rateModes.count > 1 {
            ratePicker(profile, settings: settings)
        }
        switch settings.video.rateControl {
        case .quality(let value):
            if let scale = profile.quality {
                if scale.valueNames.isEmpty {
                    RateRow(label: "Quality",
                            caption: "\(scale.describe(value)) · \(scale.lowerIsBetter ? "lower is higher quality" : "higher is higher quality")") {
                        Slider(value: Binding(
                            get: { value },
                            set: { newValue in model.workspace.editDraft(sourceID, undoName: "Quality", coalescing: "quality") { $0.video.rateControl = .quality(newValue.rounded()) } }
                        ), in: scale.range, step: scale.step) { Text("Quality") }
                            .labelsHidden()
                            .accessibilityValue(scale.describe(value))
                    }
                } else {
                    Picker("Profile", selection: Binding(
                        get: { value },
                        set: { newValue in model.workspace.editDraft(sourceID, undoName: "Profile") { $0.video.rateControl = .quality(newValue) } }
                    )) {
                        ForEach(scale.valueNames.keys.sorted(), id: \.self) { key in
                            Text(scale.valueNames[key]!).tag(key)
                        }
                    }
                }
            }
        case .averageBitrate(let bitsPerSecond):
            RateRow(label: "Bitrate",
                    caption: "Allowed: \(profile.bitrateRange.lowerBound / 1000)–\(profile.bitrateRange.upperBound / 1000) kb/s") {
                HStack(spacing: 4) {
                    TextField("Bitrate", value: Binding(
                        get: { bitsPerSecond / 1000 },
                        set: { kilobits in model.workspace.editDraft(sourceID, undoName: "Bitrate") { $0.video.rateControl = .averageBitrate(bitsPerSecond: kilobits * 1000) } }
                    ), format: .number)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 90)
                    Text("kb/s").foregroundStyle(.secondary)
                }
            }
        case .targetSize(let bytes):
            let budget: String = if let budget = plan?.video?.budget {
                "Two passes · about \(budget.videoBitsPerSecond / 1000) kb/s video"
            } else {
                "Two passes"
            }
            RateRow(label: "Target Size", caption: budget, captionIdentifier: "targetSizeBudget") {
                HStack(spacing: 4) {
                    IntegerField(label: "Target size in MiB", identifier: "targetSizeField",
                                 value: Int(max(1, bytes / TargetSizeBudget.bytesPerMiB)), width: 70,
                                 validValues: 1...Int(Int64.max / TargetSizeBudget.bytesPerMiB),
                                 updatesWhileTyping: true) { mebibytes in
                        model.workspace.editDraft(sourceID, undoName: "Target Size", coalescing: "targetSize") {
                            $0.video.rateControl = .targetSize(bytes: Int64(mebibytes) * TargetSizeBudget.bytesPerMiB)
                        }
                    }
                    Text("MiB").foregroundStyle(.secondary)
                    Menu {
                        ForEach([10, 25, 50, 100], id: \.self) { megabytes in
                            Button("\(megabytes) MB") {
                                // Sharing limits are decimal MB; round down to whole MiB to stay under them.
                                let mebibytes = Int64(megabytes) * 1_000_000 / TargetSizeBudget.bytesPerMiB
                                model.workspace.editDraft(sourceID, undoName: "Target Size") {
                                    $0.video.rateControl = .targetSize(bytes: mebibytes * TargetSizeBudget.bytesPerMiB)
                                }
                            }
                        }
                    } label: {
                        Label("Size Limits", systemImage: "list.bullet").labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Common sharing limits, in decimal megabytes, rounded down to whole MiB")
                    .accessibilityIdentifier("targetSizeLimitsMenu")
                }
            }
            .help("The whole file, audio included. Two passes aim for it; a larger result is never saved without asking.")
        case .copy:
            EmptyView()
        }
    }

    // MARK: Audio

    @ViewBuilder
    private func audioSection(asset: MediaAsset, settings: ConversionDraft.Settings, plan: ConversionPlan?) -> some View {
        let container = ProfileRegistry.containers[settings.container]
        let profile = ProfileRegistry.audioEncoders[settings.audioEncoding.encoder]
        if let container, container.audioEncoders.isEmpty {
            CollapsibleSection("Audio") {
                Text("\(container.displayName) files have no sound.").secondaryNote()
            }
        } else {
            CollapsibleSection("Audio") {
                Picker("Track", selection: binding(\.audio, in: settings, undoName: "Audio Track")) {
                    ForEach(asset.audioStreams) { stream in
                        Text(audioLabel(stream)).tag(AudioChoice.stream(index: stream.index))
                    }
                    Text("None").tag(AudioChoice.none)
                }
                .accessibilityIdentifier("audioTrackPicker")
                if settings.audio != .none {
                    Picker("Codec", selection: Binding(
                        get: { settings.audioEncoding.encoder },
                        set: { model.workspace.changeAudioEncoder(sourceID, to: $0) }
                    )) {
                        ForEach(container?.audioEncoders ?? [], id: \.self) { encoder in
                            let listed = capabilities?.listsEncoder(encoder.rawValue) ?? true
                            Text(ProfileRegistry.audioEncoders[encoder].map { listed ? $0.displayName : "\($0.displayName) (not in this FFmpeg)" } ?? encoder.rawValue)
                                .tag(encoder)
                                .disabled(!listed)
                        }
                        let sourceCodec = settings.selectedAudio(in: asset)?.codecName
                        if StreamCopy.canCopyAudio(sourceCodec, into: settings.container) || settings.audioEncoding.encoder == .copy {
                            Divider()
                            Text("Keep Original (\(Format.codec(sourceCodec)))").tag(EncoderID.copy)
                        }
                        // Shown so the choice is visible; the format decides which can be used (D21).
                        let elsewhere = ProfileRegistry.audioEncoderOrder.filter { !(container?.audioEncoders.contains($0) ?? false) }
                        if let container, !elsewhere.isEmpty {
                            Divider()
                            ForEach(elsewhere, id: \.self) { encoder in
                                Text("\(ProfileRegistry.audioEncoders[encoder]?.displayName ?? encoder.rawValue) (not in \(container.displayName))")
                                    .tag(encoder)
                                    .disabled(true)
                            }
                        }
                    }
                    .accessibilityIdentifier("audioCodecPicker")
                    if let profile {
                        let sourceChannels = settings.selectedAudio(in: asset)?.audio?.channels
                        Picker("Channels", selection: binding(\.audioEncoding.channels, in: settings, undoName: "Audio Channels")) {
                            ForEach(AudioChannels.allCases, id: \.self) { choice in
                                Text(channelsLabel(choice, source: sourceChannels, maximum: profile.maximumChannels)).tag(choice)
                            }
                        }
                        .help("Original keeps a mono or stereo source as it is; more channels are mixed down to stereo.")
                        .accessibilityIdentifier("audioChannelsPicker")
                        if let range = profile.bitrates {
                            let current = settings.audioEncoding.bitrate ?? profile.defaultBitrate ?? range.lowerBound
                            RateRow(label: "Bitrate", caption: "Allowed: \(range.lowerBound / 1000)–\(range.upperBound / 1000) kb/s") {
                                HStack(spacing: 4) {
                                    IntegerField(label: "Audio bitrate in kilobits per second", identifier: "audioBitrateField",
                                                 value: current / 1000, width: 60) { kilobits in
                                        let value = min(max(kilobits * 1000, range.lowerBound), range.upperBound)
                                        model.workspace.editDraft(sourceID, undoName: "Audio Bitrate") { $0.audioEncoding.bitrate = value }
                                    }
                                    Text("kb/s").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    Toggle("Even Out Loudness", isOn: binding(\.edits.normalizeLoudness, in: settings, undoName: "Even Out Loudness"))
                        .disabled(settings.audioEncoding.encoder == .copy)
                        .help(settings.audioEncoding.encoder == .copy
                              ? "Choose an audio codec to change the audio's loudness."
                              : "Makes quiet and loud recordings play at a similar, standard volume (EBU R128, −16 LUFS).")
                        .accessibilityIdentifier("normalizeLoudnessToggle")
                    if let audio = plan?.audio {
                        LabeledContent("Output", value: "\(audio.codec.displayName) · \(audio.bitrate.map { "\($0 / 1000) kb/s · " } ?? "")\(Format.channels(audio.channels))")
                    }
                }
            }
        }
    }

    /// "Original (Stereo)", or "Original (6 → Stereo)" when the encoder mixes the source down.
    private func channelsLabel(_ choice: AudioChannels, source: Int?, maximum: Int) -> String {
        guard choice == .original, let source else { return choice.displayName }
        let output = choice.count(source: source, maximum: maximum)
        return output == source ? "Original (\(Format.channels(source)))" : "Original (\(source) → \(Format.channels(output)))"
    }

    private func audioLabel(_ stream: MediaStream) -> String {
        var parts = ["Track \(stream.index)"]
        if let language = stream.language { parts.append(Format.language(language)) }
        parts.append(Format.channels(stream.audio?.channels))
        return parts.joined(separator: " · ")
    }

    private func commandPreview(_ plan: ConversionPlan) -> String {
        let staging = plan.outputDirectory + "/.VideoConverter-<attempt>/output." + plan.container.fileExtension
        let arguments = FFmpegArguments.encode(plan, inputPath: plan.source.path, outputPath: staging) ?? []
        return (["ffmpeg"] + arguments).map(JobDiagnostics.quoted).joined(separator: " ")
    }
}

/// One rate-mode row: a control on one line and a caption beneath it. Every mode uses this
/// shape and a fixed control height, so switching Quality / Bitrate / Target Size or dragging the
/// slider doesn't change the row's height and shift the controls below it.
private struct RateRow<Control: View>: View {
    let label: String
    let caption: String
    var captionIdentifier: String? = nil
    @ViewBuilder let control: Control

    var body: some View {
        LabeledContent(label) {
            VStack(alignment: .trailing, spacing: 2) {
                control.frame(height: 22)
                Text(caption)
                    .secondaryNote()
                    .monospacedDigit()
                    .lineLimit(1)
                    .accessibilityIdentifier(captionIdentifier ?? "rateCaption")
            }
        }
    }
}

struct IssueRow: View {
    let issue: ValidationIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label {
                Text(issue.message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                switch issue.severity {
                case .error: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                case .info: Image(systemName: "info.circle").foregroundStyle(.secondary)
                }
            }
            if let recovery = issue.recovery {
                Text(recovery).secondaryNote().padding(.leading, 26)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(issue.severity == .error ? "Problem" : issue.severity == .warning ? "Warning" : "Note"): \(issue.message)")
    }
}

/// Names a new preset made from the current format and encoding settings.
struct SavePresetSheet: View {
    @Binding var name: String
    let existing: [String]
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save as Preset").font(.headline)
            Text("Saves this video's format, codecs, and quality. Tracks, edits, and the destination are not part of a preset.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Preset name", text: $name)
                .accessibilityIdentifier("presetNameField")
                .onSubmit(commit)
            if existing.contains(where: { $0.compare(trimmed, options: .caseInsensitive) == .orderedSame }) {
                Text("A preset with this name exists and will be replaced.").secondaryNote()
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
                    .accessibilityIdentifier("savePresetConfirmButton")
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func commit() {
        guard !trimmed.isEmpty else { return }
        save(trimmed)
        name = ""
        dismiss()
    }
}

/// What an HDR source is and what this conversion makes of it (D51), with a note when the
/// window's screen can't show HDR (D42): there macOS adapts HDR to the screen, so only an
/// Edited preview converted to SDR is exact.
private struct HDRRows: View {
    let video: VideoProperties
    let settings: ConversionDraft.Settings
    let toneMap: Binding<Bool>
    let changeEncoder: (EncoderID) -> Void
    @State private var screenShowsHDR = HDRRows.screenShowsHDR

    var body: some View {
        let copies = settings.video.encoder == .copy
        let choosesOutput = video.isHDR && !copies && !video.lacksUsableBaseLayer
        let codecKeepsHDR = ProfileRegistry.videoEncoders[settings.video.encoder]?.hdrPixelFormat != nil
        Group {
            LabeledContent("Source", value: video.hdrName ?? "SDR")
                .accessibilityIdentifier("hdrSourceLabel")
            if choosesOutput {
                Picker("Dynamic Range", selection: toneMap) {
                    Text("Keep HDR").tag(false)
                    Text("Convert to SDR").tag(true)
                }
                .help("Keep HDR saves 10-bit HDR and needs HEVC, AV1, VP9, or ProRes. Convert to SDR remaps brightness and colors (tone mapping) for screens and apps without HDR.")
                .accessibilityIdentifier("hdrOutputPicker")
            }
            if choosesOutput, !settings.edits.toneMapHDR, !codecKeepsHDR {
                if let encoder = HDRPolicy.encoder(keepingHDRIn: settings.container),
                   let name = ProfileRegistry.videoEncoders[encoder]?.codec.displayName {
                    Text("The chosen codec can't store HDR.").secondaryNote(wraps: true)
                    Button("Use \(name) to Keep HDR") { changeEncoder(encoder) }
                        .accessibilityIdentifier("keepHDRCodecButton")
                } else {
                    Text("This format can't store HDR. Choose MP4, MOV, MKV, or WebM, or Convert to SDR.").secondaryNote(wraps: true)
                }
            } else if let outcome = HDRPolicy.outcome(video, settings: settings) {
                Text(outcome).secondaryNote(wraps: true)
                    .accessibilityIdentifier("hdrOutcomeNote")
            }
            if video.isHDR, !screenShowsHDR {
                Text("This screen can't show HDR, so HDR previews are an approximation. With Convert to SDR, the Edited preview shows exactly how the converted video will look.")
                    .secondaryNote(wraps: true)
                    .accessibilityIdentifier("sdrScreenNote")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in refresh() }
    }

    private func refresh() { screenShowsHDR = Self.screenShowsHDR }

    /// Whether the main window's screen can show values brighter than SDR white at all (an
    /// HDR or XDR display), not whether it does right now.
    private static var screenShowsHDR: Bool {
        ((NSApp.mainWindow?.screen ?? NSScreen.main)?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1
    }
}
