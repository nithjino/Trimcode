import AppKit
import ConversionCore
import ConversionRuntime
import SwiftUI

/// Inspector › Subtitles, Captions, Image Overlays, and Blur (section 6.4, M9, D29). All
/// positions and times are numeric fields (keyboard and VoiceOver alternatives to dragging);
/// every change is one undoable edit.
struct AccessorySections: View, EditRecipeSection {
    let model: AppModel
    let sourceID: String
    let asset: MediaAsset
    let settings: ConversionDraft.Settings
    let compiled: CompiledEdits?
    /// Findings from the inspector's single planning pass (code review R14).
    let allIssues: [ValidationIssue]

    @State private var message: String?
    @State private var speechLanguage = SpeechLanguage.automatic
    @FocusedValue(\.framePreview) private var focusedPreview

    private var preview: PreviewModel? { focusedPreview?.sourceID == sourceID ? focusedPreview : nil }

    private func timing(_ layer: EditRecipe.Layer) -> LayerTiming {
        LayerTiming(model: model, sourceID: sourceID, layer: layer, preview: preview, compiled: compiled,
                    video: settings.selectedVideo(in: asset)?.video)
    }

    var body: some View {
        if settings.videoStreamIndex != nil {
            subtitles
            if settings.video.encoder != .copy {
                captions
                overlays
                blurs
            }
        }
    }

    // MARK: Subtitles

    private enum SubtitleSelection: Hashable {
        case none
        case embedded(Int)
        case file
    }

    @ViewBuilder
    private var subtitles: some View {
        let text = asset.subtitleStreams.filter { $0.subtitle?.isBitmap != true }
        let bitmap = asset.subtitleStreams.filter { $0.subtitle?.isBitmap == true }
        CollapsibleSection("Subtitles") {
            Picker("Subtitles", selection: Binding<SubtitleSelection>(
                get: {
                    switch edits.subtitles?.source {
                    case nil: .none
                    case .embedded(let index, _)?: .embedded(index)
                    case .external?: .file
                    }
                },
                set: { selection in
                    switch selection {
                    case .none: set("Subtitles") { $0.subtitles = nil }
                    case .embedded(let index):
                        let codec = asset.stream(at: index)?.codecName ?? "subrip"
                        let mode = edits.subtitles?.mode ?? SubtitleChoice.defaultMode(for: settings.container)
                        set("Subtitles") { $0.subtitles = SubtitleChoice(source: .embedded(streamIndex: index, codecName: codec), mode: mode) }
                    case .file: chooseSubtitleFile()
                    }
                }
            )) {
                Text("None").tag(SubtitleSelection.none)
                ForEach(text) { stream in
                    Text("Track \(stream.index) · \(stream.language.map(Format.language) ?? "Unknown language") · \(stream.codecName?.uppercased() ?? "")")
                        .tag(SubtitleSelection.embedded(stream.index))
                }
                if case .external(let source, _, _)? = edits.subtitles?.source {
                    Text(source.fileName).tag(SubtitleSelection.file)
                } else {
                    Text("Choose File…").tag(SubtitleSelection.file)
                }
            }
            .accessibilityIdentifier("subtitlePicker")
            if edits.subtitles != nil {
                Picker("Show as", selection: Binding(get: { edits.subtitles?.mode ?? .softTrack }, set: { mode in set("Subtitle Mode") { $0.subtitles?.mode = mode } })) {
                    if SubtitleChoice.defaultMode(for: settings.container) == .softTrack { Text("Subtitle Track").tag(SubtitleChoice.Mode.softTrack) }
                    Text("Burn In").tag(SubtitleChoice.Mode.burnIn)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("subtitleModePicker")
                Text(edits.subtitles?.mode == .burnIn
                     ? "Drawn into the picture at the source's times, so they follow trims, segments, and speed."
                     : "A track viewers can turn on or off. Needs the video's timing unchanged.")
                    .secondaryNote(wraps: true)
            }
            if !bitmap.isEmpty {
                Text("\(bitmap.count == 1 ? "One picture-based subtitle track" : "\(bitmap.count) picture-based subtitle tracks") can't be converted or burned in by this version.")
                    .secondaryNote(wraps: true)
            }
            if let missing = missingFonts, !missing.isEmpty {
                Label("These fonts aren't installed and will be replaced: \(missing.joined(separator: ", ")).", systemImage: "textformat")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fontSubstitutionNote")
            }
            if let message { Label(message, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true) }
            speech
            ForEach(allIssues.under(EditIssueFields.subtitles)) { IssueRow(issue: $0) }
        }
        // The file is read once per identity, off the main actor; the view only shows the result.
        .task(id: assFile) {
            if let assFile { await model.inspectSubtitleFonts(assFile) }
        }
    }

    /// Subtitles from speech (D56): only a pointer to Settings until the person turns it on.
    @ViewBuilder
    private var speech: some View {
        if model.preferences.automaticSubtitles {
            Picker("Spoken language", selection: $speechLanguage) {
                Text("Detect").tag(SpeechLanguage.automatic)
                ForEach(SpeechLanguage.offered.sorted { Format.language($0.code) < Format.language($1.code) }, id: \.self) {
                    Text(Format.language($0.code)).tag($0)
                }
            }
            .help("Choosing the language is more reliable than detecting it, above all for short sentences.")
            .accessibilityIdentifier("speechLanguagePicker")
            HelperControls(model: model, sourceID: sourceID, kind: .speech, identifier: "createSubtitlesButton",
                           title: "Create Subtitles from Speech", blocked: model.transcribeBlockedReason(sourceID)) {
                model.transcribe(sourceID, language: speechLanguage)
            }
            Text("Runs offline on this Mac. Saves a new .srt file in the destination folder.").secondaryNote(wraps: true)
        } else {
            Text("Subtitles can also be created from speech, offline on this Mac. Turn it on in Settings › Subtitles.").secondaryNote(wraps: true)
            SettingsLink { Text("Open Settings…") }
        }
    }

    /// The external ASS/SSA subtitle file, if one is chosen.
    private var assFile: SourceIdentity? {
        guard case .external(let source, _, let codec)? = edits.subtitles?.source, SubtitleChoice.isASS(codec) else { return nil }
        return source
    }

    /// Fonts an external ASS file asks for that this Mac lacks (shown before converting).
    private var missingFonts: [String]? {
        guard edits.subtitles?.mode == .burnIn, let assFile else { return nil }
        return model.missingSubtitleFonts[assFile]
    }

    private func chooseSubtitleFile() {
        guard let url = FilePanel.choose(title: "Choose Subtitles") else { return }
        Task { message = await model.chooseSubtitleFile(sourceID, url: url) }
    }

    // MARK: Captions

    @ViewBuilder
    private var captions: some View {
        CollapsibleSection("Captions") {
            ForEach(Array(edits.captions.enumerated()), id: \.offset) { index, caption in
                CaptionEditor(index: index, caption: caption, timing: timing(.caption(index))) { updated in
                    preview?.selectedLayer = .caption(index)
                    // Typing coalesces into one undo step per caption.
                    model.workspace.setEdits(sourceID, undoName: "Caption", coalescing: "caption\(index)") {
                        if $0.captions.indices.contains(index) { $0.captions[index] = updated }
                    }
                } remove: {
                    preview?.selectedLayer = nil
                    set("Remove Caption") { if $0.captions.indices.contains(index) { $0.captions.remove(at: index) } }
                }
            }
            Button("Add Caption") {
                set("Add Caption") { $0.captions.append(Caption(text: "Caption")) }
                preview?.selectedLayer = .caption(edits.captions.count)
            }
                .accessibilityIdentifier("addCaptionButton")
            ForEach(allIssues.under(EditIssueFields.captions)) { IssueRow(issue: $0) }
        }
    }

    // MARK: Image overlays

    @ViewBuilder
    private var overlays: some View {
        CollapsibleSection("Image Overlays") {
            ForEach(Array(edits.overlays.enumerated()), id: \.offset) { index, overlay in
                OverlayEditor(index: index, overlay: overlay, timing: timing(.image(index))) { updated in
                    preview?.selectedLayer = .image(index)
                    set("Image Overlay") { if $0.overlays.indices.contains(index) { $0.overlays[index] = updated } }
                } remove: {
                    preview?.selectedLayer = nil
                    set("Remove Image") { if $0.overlays.indices.contains(index) { $0.overlays.remove(at: index) } }
                }
            }
            Button("Add Image…") { chooseImage() }
                .accessibilityIdentifier("addOverlayButton")
            ForEach(allIssues.under(EditIssueFields.overlays)) { IssueRow(issue: $0) }
            if !edits.overlays.isEmpty { layerFooter }
        }
    }

    // MARK: Blur

    @ViewBuilder
    private var blurs: some View {
        CollapsibleSection("Blur") {
            ForEach(Array(edits.blurs.enumerated()), id: \.offset) { index, blur in
                BlurEditor(index: index, blur: blur, timing: timing(.blur(index))) { updated in
                    preview?.selectedLayer = .blur(index)
                    set("Blur") { if $0.blurs.indices.contains(index) { $0.blurs[index] = updated } }
                } remove: {
                    preview?.selectedLayer = nil
                    set("Remove Blur") { if $0.blurs.indices.contains(index) { $0.blurs.remove(at: index) } }
                }
            }
            Button("Add Blur") {
                let region = BlurRegion.centered(width: compiled?.width ?? 1920, height: compiled?.height ?? 1080)
                set("Add Blur") { $0.blurs.append(region) }
                preview?.selectedLayer = .blur(edits.blurs.count)
            }
            .disabled(compiled == nil)
            .help("Blur a rectangle, such as a license plate or a face")
            .accessibilityIdentifier("addBlurButton")
            ForEach(allIssues.under(EditIssueFields.blurs)) { IssueRow(issue: $0) }
            if !edits.blurs.isEmpty { layerFooter }
        }
    }

    @ViewBuilder
    private var layerFooter: some View {
        if let compiled {
            Text("Pixels from the top-left of the \(compiled.width) × \(compiled.height) output. In the Edited view, drag a box to move it or a corner to resize it.")
                .secondaryNote(wraps: true)
        }
    }

    private func chooseImage() {
        guard let url = FilePanel.choose(title: "Add Image", prompt: "Add", contentTypes: [.image]) else { return }
        let width = compiled?.width ?? 1920
        Task {
            message = await model.addOverlayImage(sourceID, url: url, outputWidth: width)
            if message == nil, let count = model.workspace.draft(for: sourceID)?.settings.edits.overlays.count, count > 0 {
                preview?.selectedLayer = .image(count - 1)
            }
        }
    }
}

@MainActor
struct LayerTiming {
    let model: AppModel
    let sourceID: String
    let layer: EditRecipe.Layer
    let preview: PreviewModel?
    let compiled: CompiledEdits?
    let video: VideoProperties?

    var duration: MediaTime? { compiled?.duration }
    var playhead: MediaTime? { preview?.playheadEditedTime(edits: compiled, observingPlayback: true) }
    var livePlayhead: MediaTime? { preview?.playheadEditedTime(edits: compiled) }
    var frame: MediaTime { PreviewModel.editedFrameStep(edits: compiled, video: video) }
    private var recipe: EditRecipe? { model.workspace.draft(for: sourceID)?.settings.edits }

    var name: String {
        switch layer {
        case .blur: "Blur"
        case .image: "Image"
        case .caption: "Caption"
        }
    }

    var canSplit: Bool {
        guard let time = playhead, let duration, let recipe,
              let range = recipe.shownRange(of: layer, duration: duration),
              let before = time.subtracting(range.start), let after = range.end.subtracting(time) else { return false }
        return before >= frame && after >= frame
    }

    /// Where the layer is drawn at `time`, clamped by its edge rule (`EditRecipe.Layer.maxPosition`).
    func position(at time: MediaTime, keys: [LayerKey], x: Int, y: Int, width: Int, height: Int) -> (x: Int, y: Int) {
        let limit = layer.maxPosition(width: width, height: height, frameWidth: compiled?.width ?? width, frameHeight: compiled?.height ?? height)
        return LayerKey.position(at: time, in: keys, x: x, y: y, maxX: limit.x, maxY: limit.y)
    }

    /// `keys` with the key at `time` set to `x`, `y`; `nil`, with a message, past the key limit.
    func keys(_ keys: [LayerKey], settingAt time: MediaTime, x: Int, y: Int) -> [LayerKey]? {
        if let updated = LayerKey.setting(LayerKey(time: time, x: x, y: y), in: keys, within: frame) { return updated }
        preview?.layerMessage = "This \(name.lowercased()) already has \(LayerKey.limit) keys. Remove a key before adding another."
        return nil
    }

    /// A drag on the Edited still from `start` to `rect` at `time`: the fixed position without keys,
    /// else a key at `time` if the box moved (a resize alone keeps the keys).
    func dragged(x: Int, y: Int, keys: [LayerKey], to rect: CropRect, from start: CropRect, at time: MediaTime)
        -> (x: Int, y: Int, keys: [LayerKey])? {
        if keys.isEmpty { return (rect.x, rect.y, keys) }
        guard rect.x != start.x || rect.y != start.y else { return (x, y, keys) }
        return self.keys(keys, settingAt: time, x: rect.x, y: rect.y).map { (x, y, $0) }
    }

    func split() {
        guard let time = livePlayhead, let duration,
              let updated = recipe?.splitting(layer, at: time, duration: duration, frame: frame) else { NSSound.beep(); return }
        model.workspace.setEdits(sourceID, undoName: "Split \(name)") { $0 = updated }
        preview?.selectedLayer = layer.following
        preview?.showEdited(at: time)
    }

    func setBoundary(start: Bool) {
        guard let time = livePlayhead, let recipe, let duration,
              let shown = recipe.shownRange(of: layer, duration: duration),
              let range = TimeRange(start: start ? time : shown.start, end: start ? shown.end : time),
              range.start >= .zero, range.end <= duration else { NSSound.beep(); return }
        model.workspace.setEdits(sourceID, undoName: "Set \(name) \(start ? "Start" : "End")") { $0.setShownRange(range, of: layer) }
        preview?.selectedLayer = layer
    }
}

/// Optional output-time interval, with exact fields and playhead actions.
struct IntervalFields: View {
    let label: String
    let interval: TimeRange?
    let timing: LayerTiming
    let change: (TimeRange?) -> Void

    var body: some View {
        HStack {
            Toggle("Whole video", isOn: Binding(get: { interval == nil }, set: { whole in
                if whole { change(nil) } else if let duration = timing.duration { change(TimeRange(start: .zero, end: duration)) }
            }))
            .disabled(timing.duration == nil && interval == nil)
            .accessibilityLabel("\(label): show for the whole video")
            if interval == nil {
                Spacer()
                playheadButton(start: true)
                playheadButton(start: false)
            }
        }
        if let interval {
            LabeledContent("Shown Start") {
                HStack(spacing: 4) {
                    TimeField(label: "\(label) start", time: interval.start, step: MediaTime.tenthStep) {
                        if let range = TimeRange(start: $0, end: interval.end) { change(range) } else { NSSound.beep() }
                    }
                    playheadButton(start: true)
                }
            }
            LabeledContent("Shown End") {
                HStack(spacing: 4) {
                    TimeField(label: "\(label) end", time: interval.end, step: MediaTime.tenthStep) {
                        if let range = TimeRange(start: interval.start, end: $0) { change(range) } else { NSSound.beep() }
                    }
                    playheadButton(start: false)
                }
            }
        }
    }

    private func playheadButton(start: Bool) -> some View {
        let action = start ? "Set Start" : "Set End"
        let available = timing.playhead != nil && timing.duration != nil
        return Button(action, systemImage: start ? "arrow.right.to.line" : "arrow.left.to.line") {
            timing.setBoundary(start: start)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .disabled(!available)
        .accessibilityLabel("\(label): \(action) at Playhead")
        .help(available ? "\(action) at the current preview position." : "Move the preview playhead inside the output.")
    }
}

private extension Binding {
    /// One property of a layer; `adjust` corrects a value before the changed layer is applied.
    @MainActor init<Layer>(_ layer: Layer, _ keyPath: WritableKeyPath<Layer, Value>, adjust: @escaping (Value) -> Value = { $0 }, update: @escaping (Layer) -> Void) {
        self.init(get: { layer[keyPath: keyPath] }, set: { value in
            var changed = layer
            changed[keyPath: keyPath] = adjust(value)
            update(changed)
        })
    }
}

struct CaptionEditor: View {
    let index: Int
    let caption: Caption
    let timing: LayerTiming
    let update: (Caption) -> Void
    let remove: () -> Void

    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LayerHeader(title: "Caption \(index + 1)", systemImage: "text.bubble", removeLabel: "Remove caption \(index + 1)", timing: timing, remove: remove)
            TextField("Caption \(index + 1) text", text: $text, axis: .vertical)
                .lineLimit(1...4)
                .onSubmit { commit() }
                .onChange(of: text) { commit() }
                .accessibilityIdentifier("caption\(index)Text")
            Picker("Position", selection: binding(\.position)) {
                Text("Top").tag(CaptionPosition.top)
                Text("Middle").tag(CaptionPosition.middle)
                Text("Bottom").tag(CaptionPosition.bottom)
            }
            Picker("Color", selection: binding(\.color)) {
                Text("White").tag(CaptionColor.white)
                Text("Yellow").tag(CaptionColor.yellow)
                Text("Black").tag(CaptionColor.black)
            }
            LabeledContent("Size") {
                Stepper("\(Int((caption.size * 100).rounded()))% of the height", value: binding(\.size) {
                    min(max($0, Caption.sizeRange.lowerBound), Caption.sizeRange.upperBound)
                }, in: Caption.sizeRange, step: 0.01)
            }
            Toggle("Outline", isOn: binding(\.outline))
            IntervalFields(label: "Caption \(index + 1)", interval: caption.interval, timing: timing) { binding(\.interval).wrappedValue = $0 }
        }
        .onAppear { text = caption.text }
        .onChange(of: caption.text) { if text != caption.text { text = caption.text } } // Undo/redo.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Caption \(index + 1)")
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<Caption, Value>, adjust: @escaping (Value) -> Value = { $0 }) -> Binding<Value> {
        Binding(caption, keyPath, adjust: adjust, update: update)
    }

    private func commit() {
        guard text != caption.text else { return }
        var changed = caption
        changed.text = text
        update(changed)
    }
}

/// Header, Position, Size, Opacity, and time rows: one Form row each, like the rest of the inspector.
struct OverlayEditor: View {
    let index: Int
    let overlay: ImageOverlay
    let timing: LayerTiming
    let update: (ImageOverlay) -> Void
    let remove: () -> Void

    var body: some View {
        LayerHeader(title: "Image \(index + 1) · \(overlay.source.fileName)", systemImage: "photo", removeLabel: "Remove image \(index + 1)",
                    timing: timing, remove: remove)
        LayerPositionFields(label: "Image \(index + 1)", identifier: "overlay\(index)", timing: timing,
                            rect: CropRect(x: overlay.x, y: overlay.y, width: overlay.width, height: overlay.height),
                            interval: overlay.interval, keys: overlay.keyframes) { x, y, keys in
            var changed = overlay
            changed.x = x
            changed.y = y
            changed.keyframes = keys
            update(changed)
        }
        LabeledContent("Size") {
            HStack(spacing: 4) {
                LayerField(short: "W", label: "Image \(index + 1) width", identifier: "overlay\(index)Width", value: overlay.width) {
                    binding(\.width) { max($0, 1) }.wrappedValue = $0
                }
                Text("× \(overlay.height)").monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel("Height \(overlay.height) pixels, set by the width")
            }
        }
        .help("The height follows the width, keeping the image's shape.")
        LabeledContent("Opacity") {
            HStack(spacing: 8) {
                Slider(value: binding(\.opacity) { ($0 * 100).rounded() / 100 }, in: 0...1, step: 0.05) {
                    Text("Opacity")
                }
                .labelsHidden()
                .accessibilityValue("\(Int((overlay.opacity * 100).rounded())) percent")
                Text("\(Int((overlay.opacity * 100).rounded()))%")
                    .monospacedDigit().foregroundStyle(.secondary)
                    .fixedSize().frame(minWidth: 40, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        IntervalFields(label: "Image \(index + 1)", interval: overlay.interval, timing: timing) { binding(\.interval).wrappedValue = $0 }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<ImageOverlay, Value>, adjust: @escaping (Value) -> Value = { $0 }) -> Binding<Value> {
        Binding(overlay, keyPath, adjust: adjust, update: update)
    }
}

struct BlurEditor: View {
    let index: Int
    let blur: BlurRegion
    let timing: LayerTiming
    let update: (BlurRegion) -> Void
    let remove: () -> Void

    var body: some View {
        LayerHeader(title: "Blur \(index + 1)", systemImage: "square.dashed", removeLabel: "Remove blur \(index + 1)", timing: timing, remove: remove)
        LayerPositionFields(label: "Blur \(index + 1)", identifier: "blur\(index)", timing: timing,
                            rect: CropRect(x: blur.x, y: blur.y, width: blur.width, height: blur.height),
                            interval: blur.interval, keys: blur.keyframes) { x, y, keys in
            var changed = blur
            changed.x = x
            changed.y = y
            changed.keyframes = keys
            update(changed)
        }
        LabeledContent("Size") {
            HStack(spacing: 10) {
                LayerField(short: "W", label: "Blur \(index + 1) width", identifier: "blur\(index)Width", value: blur.width) { binding(\.width).wrappedValue = $0 }
                LayerField(short: "H", label: "Blur \(index + 1) height", identifier: "blur\(index)Height", value: blur.height) { binding(\.height).wrappedValue = $0 }
            }
        }
        Picker("Strength", selection: binding(\.strength)) {
            Text("Light").tag(1)
            Text("Medium").tag(2)
            Text("Strong").tag(3)
        }
        IntervalFields(label: "Blur \(index + 1)", interval: blur.interval, timing: timing) { binding(\.interval).wrappedValue = $0 }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<BlurRegion, Value>) -> Binding<Value> {
        Binding(blur, keyPath, update: update)
    }
}

/// Shared motion controls for image and blur layers, including keyboard editing of key coordinates.
struct LayerPositionFields: View {
    let label: String
    let identifier: String
    let timing: LayerTiming
    let rect: CropRect
    let interval: TimeRange?
    let keys: [LayerKey]
    let update: (Int, Int, [LayerKey]) -> Void

    var body: some View {
        let time = timing.playhead
        let shownHere = time.map { interval?.contains($0) != false } ?? false
        let currentKey = time.flatMap { LayerKey.index(near: $0, in: keys, within: timing.frame) }
        let shownPosition = time.map(position(at:)) ?? (x: rect.x, y: rect.y)
        LabeledContent("Position") {
            HStack(spacing: 10) {
                LayerField(short: "X", label: "\(label) X", identifier: identifier + "X", value: shownPosition.x) { setPosition(x: $0) }
                LayerField(short: "Y", label: "\(label) Y", identifier: identifier + "Y", value: shownPosition.y) { setPosition(y: $0) }
            }
            .disabled(!keys.isEmpty && !shownHere)
        }
        HStack {
            Button("Add Key at Playhead", systemImage: "plus.diamond") {
                guard let time = timing.livePlayhead, interval?.contains(time) != false else { return }
                let point = position(at: time)
                setKey(at: time, x: point.x, y: point.y)
            }
            .buttonStyle(.borderless)
            .disabled(!shownHere || currentKey != nil || keys.count >= LayerKey.limit)
            .help("Add a position key on a frame where \(label) is shown.")
            .accessibilityIdentifier(identifier + "AddKey")
            if !keys.isEmpty {
                Spacer(minLength: 2)
                Button("Remove Key", systemImage: "minus.diamond") {
                    guard let time = timing.livePlayhead,
                          let index = LayerKey.index(near: time, in: keys, within: timing.frame) else { return }
                    var updated = keys
                    updated.remove(at: index)
                    timing.preview?.layerMessage = nil
                    if updated.isEmpty, let compiled = timing.compiled {
                        let limit = timing.layer.maxPosition(width: rect.width, height: rect.height,
                                                             frameWidth: compiled.width, frameHeight: compiled.height)
                        update(min(max(rect.x, 0), max(limit.x, 0)), min(max(rect.y, 0), max(limit.y, 0)), updated)
                    } else {
                        update(rect.x, rect.y, updated)
                    }
                }
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
                .disabled(currentKey == nil)
                .help("Remove the position key at the playhead.")
                .accessibilityLabel("Remove \(label) key at playhead")
                .accessibilityIdentifier(identifier + "RemoveKey")
            }
        }
        if !keys.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(keys, id: \.time) { key in
                        Button {
                            NSApp.keyWindow?.makeFirstResponder(nil)
                            timing.preview?.selectedLayer = timing.layer
                            timing.preview?.showEdited(at: key.time)
                        } label: {
                            Text(Timecode.format(key.time)).monospacedDigit()
                        }
                        .buttonStyle(.link)
                        .disabled(timing.preview == nil || timing.compiled.map { !PreviewArguments.isWithinOutput(key.time, edits: $0) } != false)
                        .accessibilityLabel("\(label) key at \(Timecode.format(key.time))")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: Double(min(keys.count, 4)) * 23)
            .accessibilityLabel("\(label) position keys")
        }
        if keys.count >= LayerKey.limit {
            Text("Up to \(LayerKey.limit) position keys. Remove a key before adding another.").secondaryNote(wraps: true)
        }
    }

    private func position(at time: MediaTime) -> (x: Int, y: Int) {
        timing.position(at: time, keys: keys, x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    private func setPosition(x: Int? = nil, y: Int? = nil) {
        if keys.isEmpty {
            update(x ?? rect.x, y ?? rect.y, keys)
        } else if let time = timing.livePlayhead, interval?.contains(time) != false {
            let point = position(at: time)
            setKey(at: time, x: x ?? point.x, y: y ?? point.y)
        }
    }

    private func setKey(at time: MediaTime, x: Int, y: Int) {
        if let updated = timing.keys(keys, settingAt: time, x: x, y: y) { update(rect.x, rect.y, updated) }
    }
}

/// A layer's title and actions.
struct LayerHeader: View {
    let title: String
    let systemImage: String
    let removeLabel: String
    let timing: LayerTiming
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Label {
                Text(title).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: systemImage).foregroundStyle(.secondary)
            }
            .font(.headline)
            Spacer(minLength: 8)
            Menu {
                Button("Split at Playhead", systemImage: "scissors", action: timing.split)
                    .disabled(!timing.canSplit)
                    .help("Move the playhead at least one frame inside the layer to split it.")
            } label: {
                Label("Actions for \(title)", systemImage: "ellipsis.circle")
            }
            .labelStyle(.iconOnly)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            Button("Remove", systemImage: "minus.circle", action: remove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(removeLabel)
                .accessibilityLabel(removeLabel)
        }
        .help(title)
    }
}

/// A short axis label and a bordered whole-number field ("X [ 14 ]"), so values read as editable.
struct LayerField: View {
    let short: String
    let label: String
    let identifier: String
    let value: Int
    let commit: (Int) -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(short).foregroundStyle(.secondary).accessibilityHidden(true)
            IntegerField(label: label, identifier: identifier, value: value, width: 56, commit: commit)
                .textFieldStyle(.roundedBorder)
        }
    }
}
