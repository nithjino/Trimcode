import AppKit
import AVKit
import ConversionCore
import SwiftUI

/// Selected source: Source/Edited preview, trim, crop editing, and inspected facts
/// (specification sections 4.2, 10, M5).
struct SourceDetailView: View {
    let model: AppModel
    let sourceID: String
    let asset: MediaAsset
    @State private var preview: PreviewModel
    @State private var trimKeyMonitor: Any?
    @Environment(\.undoManager) private var undoManager
    /// Source or Edited stays as chosen when another source is selected.
    @SceneStorage("previewMode") private var lastMode: PreviewModel.Mode = .source

    init(model: AppModel, sourceID: String, asset: MediaAsset, url: URL) {
        self.model = model
        self.sourceID = sourceID
        self.asset = asset
        _preview = State(initialValue: PreviewModel(sourceID: sourceID, sourceURL: url))
    }

    private var draft: ConversionDraft? { model.workspace.draft(for: sourceID) }
    private var video: VideoProperties? { draft?.settings.selectedVideo(in: asset)?.video }

    var body: some View {
        // One analysis per evaluation (code review H20), handed to the parts that show it.
        let analysis = model.analysis(for: sourceID)
        let compiled = analysis?.compiledEdits
        let stillKey = preview.currentStillKey(model: model)
        VStack(spacing: 10) {
            header
            previewArea(compiled: compiled, stillKey: stillKey)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let draft {
                if let duration = asset.duration, duration.isPositive, video != nil {
                    TimelineStripView(model: model, sourceID: sourceID, asset: asset, duration: duration, edits: draft.settings.edits,
                                      compiled: compiled, video: video, preview: preview)
                }
                if draft.settings.edits.segments.isEmpty {
                    TrimBar(model: model, sourceID: sourceID, asset: asset, draft: draft, video: video,
                            issues: analysis?.issues.under(EditIssueFields.trim) ?? [], preview: preview)
                } else {
                    // Several segments: edited in the inspector's Timeline section (M8).
                    HStack {
                        Label("\(draft.settings.edits.segments.count) segments", systemImage: "rectangle.split.3x1")
                        if let duration = compiled?.duration {
                            Text("· output \(Timecode.format(duration))").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("Edit them in the inspector's Timeline section.").secondaryNote()
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("segmentsSummary")
                }
            }
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                if let reason = model.convertBlockedReason {
                    Text(reason).secondaryNote(wraps: true).multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("convertBlockedReason")
                }
                // Same action as the toolbar button, placed where editing ends.
                Button { model.convertSelection() } label: {
                    Text(model.primaryActionTitle).frame(minWidth: actionButtonLabelWidth)
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canConvert)
                    .help(model.primaryActionHelp)
                    .accessibilityIdentifier("previewConvertButton")
            }
        }
        .padding(16)
        .task { await preview.loadPlayer() }
        .task(id: preview.playheadPlayer) { await preview.observePlayback() }
        .task(id: stillKey) {
            await preview.refreshStill(stillKey, model: model)
        }
        .onChange(of: draft?.revision) {
            preview.draftChanged()
            if let duration = model.analysis(for: sourceID)?.compiledEdits?.duration, preview.editedTime >= duration {
                preview.editedTime = .zero
            }
        }
        .onChange(of: preview.mode) { old, new in
            preview.carryPlayhead(from: old, edits: compiled, video: video)
            preview.pause()
            if new == .source { preview.closeSample() }
            lastMode = new
        }
        .onChange(of: preview.editedTime) { preview.layerMessage = nil }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange, object: undoManager)) { _ in
            preview.selectedLayer = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidRedoChange, object: undoManager)) { _ in
            preview.selectedLayer = nil
        }
        .focusedSceneValue(\.framePreview, preview)
        // A change to the picture (an image, a blur, a caption, a crop, ...) is only visible in
        // Edited, so the preview switches there (decision D31).
        .onChange(of: draft.map { PreviewModel.pictureEdits($0.settings.edits) }) { old, new in
            if old != nil, old != new, preview.mode == .source, !preview.cropEditing { preview.mode = .edited }
        }
        .onAppear {
            if lastMode == .edited, preview.mode == .source {
                preview.showEdited(at: preview.editedTime)
            } else {
                preview.mode = lastMode
            }
            trimKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                // Local monitors run on the main thread.
                MainActor.assumeIsolated { handleTrimKey(event) } ? nil : event
            }
        }
        .onDisappear {
            if let trimKeyMonitor { NSEvent.removeMonitor(trimKeyMonitor) }
            trimKeyMonitor = nil
            preview.disappear()
        }
    }

    /// I and O set the trim start and end at the playhead, as in video editors. A local monitor,
    /// not a key equivalent, so the letters still reach any text field being edited.
    /// Returns whether the key was used.
    private func handleTrimKey(_ event: NSEvent) -> Bool {
        guard let key = event.charactersIgnoringModifiers?.lowercased(),
              let window = event.window, window.isKeyWindow, window == NSApp.mainWindow,
              !(window.firstResponder is NSText) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let setsBoundary = modifiers == .shift && (key == "i" || key == "o")
        let splitsLayer = modifiers == [.command, .shift] && key == "k"
        if let layer = preview.selectedLayer, setsBoundary || splitsLayer {
            let timing = LayerTiming(model: model, sourceID: sourceID, layer: layer, preview: preview,
                                     compiled: model.analysis(for: sourceID)?.compiledEdits, video: video)
            if splitsLayer { timing.split() } else { timing.setBoundary(start: key == "i") }
            return true
        }
        guard modifiers.isEmpty, key == "i" || key == "o", draft?.settings.edits.segments.isEmpty == true,
              let time = preview.trimPlayhead else { return false }
        if key == "i" {
            TrimBar.setStart(time, preview: preview, model: model, sourceID: sourceID, asset: asset)
        } else {
            TrimBar.setEnd(time, preview: preview, model: model, sourceID: sourceID, asset: asset)
        }
        return true
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Picker("Preview", selection: $preview.mode) {
                ForEach(PreviewModel.Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 180)
            .help("Source shows the original video. Edited shows the result of your edits, as it will be converted.")
            .accessibilityLabel("Preview")
            .accessibilityIdentifier("previewModePicker")
            .disabled(preview.cropEditing)

            Toggle(isOn: $preview.cropEditing) {
                Label("Edit Crop", systemImage: "crop")
            }
            .toggleStyle(.button)
            .help("Drag the crop rectangle on the original picture. The Crop fields in the inspector set it precisely.")
            .accessibilityIdentifier("editCropToggle")

            let saveFrameReason = preview.saveFrameBlockedReason(model: model)
            Button("Save Frame", systemImage: "camera") { saveFrame() }
                .disabled(saveFrameReason != nil)
                .help(saveFrameReason ?? "Save the frame under the playhead as a full-size PNG in the destination folder.")
                .accessibilityIdentifier("saveFrameButton")
            savedFrameStatus

            Spacer()
            if preview.mode == .edited && !preview.cropEditing {
                sampleControls
                    .lineLimit(1)
            }
        }
    }

    private func saveFrame() {
        Task { await preview.saveFrame(model: model) }
    }

    @ViewBuilder
    private var savedFrameStatus: some View {
        switch preview.savedFrame {
        case .saving?:
            ProgressView().controlSize(.small).accessibilityLabel("Saving frame")
        case .saved(let path)?:
            Button("Saved", systemImage: "checkmark.circle") { FinderActions.reveal(path) }
                .buttonStyle(.borderless)
                .help("Reveal “\(OutputNaming.fileName(ofPath: path))” in Finder")
                .accessibilityLabel("Frame saved. Reveal in Finder")
                .accessibilityIdentifier("revealSavedFrameButton")
        case .failed(let message)?:
            Label("Not saved", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .help(message)
                .accessibilityLabel("Frame not saved: \(message)")
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private var sampleControls: some View {
        if let sample = preview.sample {
            Text("Sample \(Timecode.format(sample.window.start))–\(Timecode.format(sample.window.end))")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Button("Close Sample") { preview.closeSample() }
                .accessibilityIdentifier("closeSampleButton")
        } else if preview.sampleState == .preparing {
            ProgressView().controlSize(.small)
            Text("Preparing sample…").foregroundStyle(.secondary)
            Button("Cancel") { preview.closeSample() }
        } else {
            let reason = preview.sampleBlockedReason(model: model) ?? preview.editedUnavailableReason(model: model)
            Button {
                preview.playSample(model: model)
            } label: {
                Label("Play \(PreviewArguments.defaultSampleSeconds)-Second Sample", systemImage: "play.rectangle")
            }
            .disabled(reason != nil)
            .help(reason ?? "Encode a short sample of the edited video from this position and play it.")
            .accessibilityIdentifier("playSampleButton")
        }
    }

    // MARK: Preview

    @ViewBuilder
    private func previewArea(compiled: CompiledEdits?, stillKey: PreviewModel.StillKey?) -> some View {
        let still = preview.still(for: stillKey)
        let showsSourcePlayer = preview.player != nil && preview.mode == .source && !preview.cropEditing
        VStack(spacing: 8) {
            // Clipped as a whole: clipping the content rounded the corners of a fitted still.
            ZStack {
                // Cover the paused Source player while editing so AVKit keeps its presentation surface.
                if let player = preview.player {
                    VideoPlayer(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.black)
                        .disabled(!showsSourcePlayer)
                        .allowsHitTesting(showsSourcePlayer)
                        .accessibilityHidden(!showsSourcePlayer)
                        .accessibilityLabel("Source preview")
                }
                if !showsSourcePlayer {
                    Color.black
                    content(compiled: compiled, still: still)
                }
                statusOverlay(stillKey: stillKey, hasImage: still != nil)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contextMenu {
                Button("Save Frame") { saveFrame() }
                    .disabled(preview.saveFrameBlockedReason(model: model) != nil)
            }
            // Keep playback and stills in the same rectangle when their controls differ.
            ZStack(alignment: .leading) {
                TimeScrubber(label: "Preview position", time: .constant(.zero), duration: asset.duration,
                             step: MediaTime.stepFor(video))
                    .hidden()
                    .accessibilityHidden(true)
                scrubber(compiled: compiled)
            }
        }
    }

    @ViewBuilder
    private func content(compiled: CompiledEdits?, still: NSImage?) -> some View {
        if preview.cropEditing, let video {
            let reference = video.displaySize
            ZStack {
                stillImage(still)
                CropOverlay(crop: draft?.settings.edits.crop ?? .full(width: reference.width, height: reference.height),
                            pictureWidth: reference.width, pictureHeight: reference.height) { crop in
                    model.workspace.setCrop(sourceID, crop.isFullFrame(width: reference.width, height: reference.height) ? nil : crop,
                                            coalescing: true)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Crop editor on the original picture, \(reference.width) by \(reference.height) pixels")
        } else if preview.mode == .edited, let sample = preview.sample {
            VideoPlayer(player: sample.player)
                .accessibilityLabel("Edited sample from \(Timecode.format(sample.window.start)) to \(Timecode.format(sample.window.end))")
        } else if preview.mode == .source && preview.playability == .checking {
            ProgressView().tint(.white)
        } else {
            let time = preview.mode == .source ? preview.sourceTime : preview.editedTime
            ZStack {
                stillImage(still).accessibilityLabel("\(preview.mode.rawValue) frame at \(Timecode.format(time))")
                if preview.mode == .edited, let compiled, let edits = draft?.settings.edits,
                   !edits.overlays.isEmpty || !edits.blurs.isEmpty {
                    LayerRectOverlay(items: layerItems(edits, compiled: compiled), pictureWidth: compiled.width, pictureHeight: compiled.height,
                                     selected: preview.selectedLayer, drag: preview.layerDrag) {
                        preview.beginLayerDrag($0, model: model)
                    } end: { preview.endLayerDrag(changed: $0) }
                }
            }
        }
    }

    /// Image overlays and blurs as rectangles to drag on the edited still (decision D30). Each
    /// finished drag is one undoable edit, like the inspector's fields.
    private func layerItems(_ edits: EditRecipe, compiled: CompiledEdits) -> [LayerRectOverlay.Item] {
        let time = preview.editedTime
        func timing(_ layer: EditRecipe.Layer) -> LayerTiming {
            LayerTiming(model: model, sourceID: sourceID, layer: layer, preview: preview, compiled: compiled, video: video)
        }
        let images = edits.overlays.enumerated().compactMap { index, overlay -> LayerRectOverlay.Item? in
            guard overlay.interval?.contains(time) != false else { return nil }
            let timing = timing(.image(index))
            let position = timing.position(at: time, keys: overlay.keyframes, x: overlay.x, y: overlay.y,
                                           width: overlay.width, height: overlay.height)
            return LayerRectOverlay.Item(layer: .image(index), label: "Image \(index + 1)",
                                  rect: CropRect(x: position.x, y: position.y, width: overlay.width, height: overlay.height),
                                  content: .image(opacity: overlay.opacity), minimumSide: 8) { rect, start in
                guard let moved = timing.dragged(x: overlay.x, y: overlay.y, keys: overlay.keyframes, to: rect, from: start, at: time) else {
                    return false
                }
                var changed = overlay
                (changed.x, changed.y, changed.keyframes) = moved
                changed.width = rect.width
                model.workspace.setEdits(sourceID, undoName: "Image Overlay") {
                    if $0.overlays.indices.contains(index) { $0.overlays[index] = changed }
                }
                return true
            }
        }
        let blurs = edits.blurs.enumerated().compactMap { index, blur -> LayerRectOverlay.Item? in
            guard blur.interval?.contains(time) != false else { return nil }
            let timing = timing(.blur(index))
            let position = timing.position(at: time, keys: blur.keyframes, x: blur.x, y: blur.y, width: blur.width, height: blur.height)
            return LayerRectOverlay.Item(layer: .blur(index), label: "Blur \(index + 1)",
                                  rect: CropRect(x: position.x, y: position.y, width: blur.width, height: blur.height),
                                  content: .blur(strength: blur.strength), minimumSide: BlurRegion.minimumSide) { rect, start in
                guard let moved = timing.dragged(x: blur.x, y: blur.y, keys: blur.keyframes, to: rect, from: start, at: time) else {
                    return false
                }
                var changed = blur
                (changed.x, changed.y, changed.keyframes) = moved
                changed.width = rect.width
                changed.height = rect.height
                changed.x = min(changed.x, compiled.width - rect.width)
                changed.y = min(changed.y, compiled.height - rect.height)
                model.workspace.setEdits(sourceID, undoName: "Blur") {
                    if $0.blurs.indices.contains(index) { $0.blurs[index] = changed }
                }
                return true
            }
        }
        var items = images + blurs
        if let index = items.firstIndex(where: { $0.layer == preview.selectedLayer }) {
            let selected = items.remove(at: index)
            items.append(selected)
        }
        return items
    }

    @ViewBuilder
    private func stillImage(_ still: NSImage?) -> some View {
        if let still {
            Image(nsImage: still)
                .resizable()
                .allowedDynamicRange(.high) // HDR stills as HDR on screens that can (D42); SDR stills are unaffected.
                .interpolation(.medium)
                .aspectRatio(contentMode: .fit)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func statusOverlay(stillKey: PreviewModel.StillKey?, hasImage: Bool) -> some View {
        if stillKey != nil {
            switch preview.stillStatus(for: stillKey) {
            case .preparing where !hasImage:
                ProgressView("Preparing preview…").tint(.white).foregroundStyle(.white)
            case .preparing:
                ProgressView().controlSize(.small).tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(10)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle").previewBanner(.bottom)
            default:
                EmptyView()
            }
        }
        if preview.mode == .source, preview.playability == .unplayable, !preview.cropEditing {
            Text("This video can't be played here. Showing still frames.")
                .font(.caption).previewBanner(.top, padding: 6)
        }
        if case .failed(let message) = preview.sampleState, preview.mode == .edited {
            Label(message, systemImage: "exclamationmark.triangle").previewBanner(.top)
        }
        if let message = preview.layerMessage, preview.mode == .edited {
            Label(message, systemImage: "exclamationmark.triangle").previewBanner(.bottom)
        }
    }

    /// Still-frame scrubbing: source time (unplayable source or crop editing) or edited time.
    @ViewBuilder
    private func scrubber(compiled: CompiledEdits?) -> some View {
        let step = MediaTime.stepFor(video)
        if preview.cropEditing || (preview.mode == .source && preview.playability == .unplayable) {
            TimeScrubber(label: "Source position", time: $preview.sourceTime, duration: asset.duration, step: step)
        } else if preview.mode == .edited, preview.sample == nil {
            if let compiled {
                TimeScrubber(label: "Edited position", time: $preview.editedTime, duration: compiled.duration, step: step)
            } else if let reason = preview.editedUnavailableReason(model: model) {
                Text(reason).font(.callout).foregroundStyle(.secondary).lineLimit(1).help(reason)
            }
        }
    }
}

/// A slider plus an exact time field over `[0, duration)`.
struct TimeScrubber: View {
    let label: String
    @Binding var time: MediaTime
    let duration: MediaTime?
    let step: (step: MediaTime, description: String)

    var body: some View {
        HStack(spacing: 8) {
            if let duration, duration.isPositive {
                let last = max(duration.seconds - 0.001, 0)
                Slider(value: Binding(
                    get: { min(time.seconds, last) },
                    set: { time = MediaTime(value: Int64(($0 * 1000).rounded(.down)), timescale: 1000)! }
                ), in: 0...max(last, 0.001)) { Text(label) }
                .labelsHidden()
                .accessibilityLabel(label)
                .accessibilityValue(Timecode.format(time))
                TimeField(label: label, time: time, step: step) { newTime in
                    time = min(newTime, duration.subtracting(MediaTime(value: 1, timescale: 1000)!) ?? newTime)
                }
                Text("of \(Timecode.format(duration))").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                Text(label).foregroundStyle(.secondary)
                TimeField(label: label, time: time, step: step) { time = $0 }
            }
        }
    }
}

/// Clear Trim and the Convert button below it share this label width so they line up.
/// shortcut: fits "Add to Queue" in English; measure the labels if the app is localized.
private let actionButtonLabelWidth: CGFloat = 84

/// Single-range trim (section 6.2): half-open `[start, end)` in source time.
struct TrimBar: View {
    let model: AppModel
    let sourceID: String
    let asset: MediaAsset
    let draft: ConversionDraft
    let video: VideoProperties?
    /// Trim findings from the view's analysis.
    let issues: [ValidationIssue]
    let preview: PreviewModel

    private var trim: TimeRange? { draft.settings.edits.trim }
    private var start: MediaTime { trim?.start ?? .zero }
    private var end: MediaTime? { trim?.end ?? asset.duration }
    private let sourceHelp = "Switch to Source to edit the trim."

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // One row when it fits; otherwise Start and End take a row each, so no label wraps.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    startControls
                    Divider().frame(height: 16)
                    endControls
                    Spacer()
                    lengthLabel
                    clearButton
                }
                // A grid keeps the Start and End fields in one column despite their label widths.
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow { startControls; Spacer(minLength: 0); lengthLabel.gridColumnAlignment(.trailing) }
                    GridRow { endControls; Spacer(minLength: 0); clearButton }
                }
            }
            .disabled(!preview.canEditTrim)
            ForEach(issues) { IssueRow(issue: $0) }
        }
        // A Spacer in a Grid also stretches vertically; without this the trim bar takes height
        // from the preview, and the preview resizes whenever its frame re-renders.
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Trim")
        .accessibilityHint(preview.canEditTrim ? "" : sourceHelp)
    }

    @ViewBuilder private var startControls: some View {
        Text("Start").foregroundStyle(.secondary).fixedSize()
        TimeField(label: "Start time", identifier: "trimStartField", time: start, step: MediaTime.stepFor(video), commit: setStart)
        Button("Set Start", systemImage: "arrow.right.to.line") { if let time = preview.trimPlayhead { setStart(time) } }
            .labelStyle(.iconOnly)
            .help(preview.canEditTrim ? "Start the trim at the playhead (I)" : sourceHelp)
            .accessibilityLabel("Set start to the current position")
    }

    @ViewBuilder private var endControls: some View {
        Text("End").foregroundStyle(.secondary).fixedSize()
        TimeField(label: "End time", identifier: "trimEndField", time: end, placeholder: "End", step: MediaTime.stepFor(video), commit: setEnd)
        Button("Set End", systemImage: "arrow.left.to.line") { if let time = preview.trimPlayhead { setEnd(time) } }
            .labelStyle(.iconOnly)
            .help(preview.canEditTrim ? "End the trim before the frame at the playhead (O)" : sourceHelp)
            .accessibilityLabel("Set end to the current position")
    }

    @ViewBuilder private var lengthLabel: some View {
        if let length = end.flatMap({ $0.subtracting(start) }) {
            Text("Length \(Timecode.format(length))")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityLabel("Length \(Timecode.format(length))")
        }
    }

    private var clearButton: some View {
        Button {
            if preview.canEditTrim { model.workspace.setTrim(sourceID, nil) }
        } label: {
            Text("Clear Trim").frame(minWidth: actionButtonLabelWidth)
        }
        .fixedSize() // A crowded row would otherwise squeeze it narrower than Convert below.
        .disabled(trim == nil)
        .help(preview.canEditTrim ? "Remove the trim." : sourceHelp)
        .accessibilityIdentifier("clearTrimButton")
    }

    private func setStart(_ time: MediaTime) { Self.setStart(time, preview: preview, model: model, sourceID: sourceID, asset: asset) }
    private func setEnd(_ time: MediaTime) { Self.setEnd(time, preview: preview, model: model, sourceID: sourceID, asset: asset) }

    /// Static so the I and O keys (`SourceDetailView`) apply the same rules to the current draft.
    static func setStart(_ time: MediaTime, preview: PreviewModel, model: AppModel, sourceID: String, asset: MediaAsset) {
        guard preview.canEditTrim else { return }
        guard let end = model.workspace.draft(for: sourceID)?.settings.edits.trim?.end ?? asset.duration else {
            NSSound.beep() // Unknown length: choose an end first.
            return
        }
        store(TimeRange(start: time, end: end), model: model, sourceID: sourceID, asset: asset)
    }

    static func setEnd(_ time: MediaTime, preview: PreviewModel, model: AppModel, sourceID: String, asset: MediaAsset) {
        guard preview.canEditTrim else { return }
        let start = model.workspace.draft(for: sourceID)?.settings.edits.trim?.start ?? .zero
        let clamped = asset.duration.map { min(time, $0) } ?? time
        store(TimeRange(start: start, end: clamped), model: model, sourceID: sourceID, asset: asset)
    }

    /// End must follow start; a range covering the whole known video is no trim.
    static func store(_ range: TimeRange?, model: AppModel, sourceID: String, asset: MediaAsset, coalescing: Bool = false) {
        guard let range else {
            NSSound.beep()
            return
        }
        let whole = range.start == .zero && asset.duration.map { range.end == $0 } == true
        model.workspace.setTrim(sourceID, whole ? nil : range, coalescing: coalescing)
    }
}

extension FocusedValues {
    /// The shown source preview, for File › Save Frame (D33).
    @Entry var framePreview: PreviewModel?
}

/// File › Save Frame (⇧⌘S), the menu form of the preview's Save Frame button.
struct SaveFrameCommand: Commands {
    let model: AppModel
    @FocusedValue(\.framePreview) private var preview

    var body: some Commands {
        CommandGroup(after: .saveItem) {
            Button("Save Frame") {
                guard let preview else { return }
                Task { await preview.saveFrame(model: model) }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(preview.map { $0.saveFrameBlockedReason(model: model) != nil } ?? true)
        }
    }
}
