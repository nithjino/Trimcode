import ConversionCore
import SwiftUI

/// Inspector › Edits (specification sections 4.2, M5): numeric crop, rotation and flips, size
/// with aspect lock, and frame rate. These are the keyboard and VoiceOver alternatives to the
/// graphical crop editor; all of them undo with ⌘Z.
struct EditsSection: View {
    let model: AppModel
    let sourceID: String
    let asset: MediaAsset
    let settings: ConversionDraft.Settings
    let compiled: CompiledEdits?
    /// Findings from the inspector's single planning pass (code review R14).
    let issues: [ValidationIssue]

    private var video: VideoProperties? { settings.selectedVideo(in: asset)?.video }
    private var edits: EditRecipe { settings.edits }

    var body: some View {
        CollapsibleSection("Edits") {
            if let video {
                cropControls(reference: video.displaySize)
                rotationControls
                frameRatePicker(video: video)
                // Every other part of the editing UI shows its own issues (M8, M9).
                let elsewhere = issues.under(EditIssueFields.shownElsewhere)
                ForEach(issues.under(["edits."]).filter { !elsewhere.contains($0) }) { IssueRow(issue: $0) }
                Button("Reset All Edits") { model.workspace.resetEdits(sourceID) }
                    .disabled(edits.isEmpty)
                    .accessibilityIdentifier("resetEditsButton")
            } else {
                Text("Choose a video track to edit.").foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Crop

    @ViewBuilder
    private func cropControls(reference: (width: Int, height: Int)) -> some View {
        let crop = edits.crop ?? .full(width: reference.width, height: reference.height)
        Group {
            LabeledContent("Crop Position") {
                HStack(spacing: 10) {
                    pixelField("X", "x", crop.x) { setCrop(crop, \.x, $0, reference) }
                    pixelField("Y", "y", crop.y) { setCrop(crop, \.y, $0, reference) }
                }
            }
            LabeledContent("Crop Size") {
                HStack(spacing: 10) {
                    pixelField("W", "width", crop.width) { setCrop(crop, \.width, $0, reference) }
                    pixelField("H", "height", crop.height) { setCrop(crop, \.height, $0, reference) }
                }
            }
            HStack {
                Text("Of \(reference.width) × \(reference.height) source pixels")
                    .secondaryNote(wraps: true)
                Spacer(minLength: 8)
                Button("Reset Crop") { model.workspace.setCrop(sourceID, nil) }
                    .disabled(edits.crop == nil)
            }
        }
        .help("Crop is measured on the original picture, upright and with square pixels, before rotation and resizing.")
    }

    private func setCrop(_ crop: CropRect, _ keyPath: WritableKeyPath<CropRect, Int>, _ value: Int, _ reference: (width: Int, height: Int)) {
        var changed = crop
        changed[keyPath: keyPath] = value
        setCrop(changed, reference)
    }

    private func setCrop(_ crop: CropRect, _ reference: (width: Int, height: Int)) {
        let clamped = CropEditing.clamped(crop, pictureWidth: reference.width, pictureHeight: reference.height)
        model.workspace.setCrop(sourceID, clamped.isFullFrame(width: reference.width, height: reference.height) ? nil : clamped)
    }

    /// Keeps the `crop<Name>Field` identifiers and "Crop x" labels the UI tests and VoiceOver use.
    private func pixelField(_ short: String, _ name: String, _ value: Int, _ commit: @escaping (Int) -> Void) -> some View {
        LayerField(short: short, label: "Crop \(name)", identifier: "crop\(name.capitalized)Field", value: value, commit: commit)
    }

    // MARK: Rotation

    private var rotationControls: some View {
        LabeledContent("Rotation") {
            HStack(spacing: 6) {
                Button("Rotate Left", systemImage: "rotate.left") { model.workspace.rotate(sourceID, clockwise: false) }
                    .labelStyle(.iconOnly).help("Rotate 90° counterclockwise")
                    .accessibilityIdentifier("rotateLeftButton")
                Button("Rotate Right", systemImage: "rotate.right") { model.workspace.rotate(sourceID, clockwise: true) }
                    .labelStyle(.iconOnly).help("Rotate 90° clockwise")
                    .accessibilityIdentifier("rotateRightButton")
                Toggle(isOn: Binding(get: { edits.flipHorizontal }, set: { _ in model.workspace.flip(sourceID, horizontal: true) })) {
                    Label("Flip Horizontal", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                }
                .toggleStyle(.button).labelStyle(.iconOnly).help("Flip horizontally (mirror)")
                Toggle(isOn: Binding(get: { edits.flipVertical }, set: { _ in model.workspace.flip(sourceID, horizontal: false) })) {
                    Label("Flip Vertical", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                }
                .toggleStyle(.button).labelStyle(.iconOnly).help("Flip vertically")
                Text(edits.rotation == .none ? "None" : "\(edits.rotation.rawValue)°")
                    .monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel("Rotation \(edits.rotation.rawValue) degrees clockwise")
            }
        }
    }

    // MARK: Frame rate

    private func frameRatePicker(video: VideoProperties) -> some View {
        Picker("Frame Rate", selection: Binding<Rational?>(
            get: { if case .constant(let rate) = edits.frameRate { rate } else { nil } },
            set: { model.workspace.setFrameRate(sourceID, $0.map(FrameRateChoice.constant) ?? .preserve) }
        )) {
            Text("Same as Source").tag(Rational?.none)
            Divider()
            ForEach(FrameRateChoice.offered, id: \.self) { rate in
                Text(FrameRateChoice.label(rate)).tag(Optional(rate))
            }
        }
        .help("Same as Source keeps the original frame timing. A constant rate repeats or drops frames as needed.")
        .accessibilityIdentifier("frameRatePicker")
    }
}

/// Output size: same as the picture, a common smaller size (D37), or custom with aspect lock.
/// Shown in the Video section, where the output size is read.
struct SizeControls: View {
    let model: AppModel
    let sourceID: String
    let video: VideoProperties
    let edits: EditRecipe
    /// The display plan, sampled for the estimated file size.
    let plan: ConversionPlan?

    var body: some View {
        // Size after crop and rotation, before encoder alignment: what resizing starts from.
        let reference = video.displaySize
        let cropped = edits.crop.map { ($0.width, $0.height) } ?? (reference.width, reference.height)
        let base = edits.rotation.swapsDimensions ? (cropped.1, cropped.0) : cropped
        let requested = edits.resize.size(forWidth: base.0, height: base.1)
        let presets = ResizeChoice.smallerPresets(forWidth: base.0, height: base.1)
        // Tags: 0 = same as picture, -1 = custom, otherwise a preset's short side. A preset the
        // picture has shrunk below (after a crop) reads as custom, so its numbers stay visible.
        let tag: Int = switch edits.resize {
        case .original: 0
        case .shortSide(let side) where presets.contains(side): side
        default: -1
        }
        Picker("Resolution", selection: Binding(
            get: { tag },
            set: { model.workspace.setResize(sourceID, $0 == 0 ? .original : $0 > 0 ? .shortSide($0) : .width(requested.width)) }
        )) {
            Text("Same as Picture").tag(0)
            ForEach(presets, id: \.self) { Text(verbatim: "\($0)p").tag($0) }
            Text("Custom").tag(-1)
        }
        .accessibilityIdentifier("sizePicker")
        if tag == -1 {
            LabeledContent("Custom Size") {
                HStack(spacing: 6) {
                    IntegerField(label: "Width", identifier: "resizeWidthField", value: requested.width, width: 60) { width in
                        model.workspace.setResize(sourceID, edits.resize.isAspectLocked ? .width(width) : .exact(width: width, height: requested.height))
                    }
                    Text("×").foregroundStyle(.secondary)
                    IntegerField(label: "Height", identifier: "resizeHeightField", value: requested.height, width: 60) { height in
                        model.workspace.setResize(sourceID, edits.resize.isAspectLocked ? .height(height) : .exact(width: requested.width, height: height))
                    }
                    Toggle(isOn: Binding(
                        get: { edits.resize.isAspectLocked },
                        set: { locked in
                            model.workspace.setResize(sourceID, locked ? .width(requested.width) : .exact(width: requested.width, height: requested.height))
                        }
                    )) {
                        Label("Keep Aspect Ratio", systemImage: edits.resize.isAspectLocked ? "lock" : "lock.open")
                    }
                    .toggleStyle(.button).labelStyle(.iconOnly)
                    .help(edits.resize.isAspectLocked ? "Aspect ratio locked: the other side follows" : "Aspect ratio unlocked: the picture may stretch")
                    .accessibilityIdentifier("aspectLockToggle")
                }
            }
        }
        if let video = plan?.video {
            LabeledContent("Dimensions", value: "\(video.width) × \(video.height)")
                .accessibilityIdentifier("outputDimensionsLabel")
        }
        let estimateKey = plan.map(SizeEstimate.Key.init)
        LabeledContent("Output Size", value: estimateText(estimateKey))
            .accessibilityIdentifier("outputSizeLabel")
            .help("Estimated from short test encodes of this video with these settings")
            .task(id: model.jobs.hasActiveJob || !model.preferences.estimatesOutputSize ? nil : estimateKey) {
                if let plan, let estimateKey { await model.estimateSize(plan, key: estimateKey, sourceID: sourceID) }
            }
    }

    private func estimateText(_ key: SizeEstimate.Key?) -> String {
        guard model.preferences.estimatesOutputSize else { return "Enable in Settings" }
        guard let key else { return "—" }
        switch model.sizeEstimate(key, sourceID: sourceID) {
        case .some(.some(let bytes)): return "About " + Format.bytes(bytes)
        case .some(.none): return "Unknown"
        case .none: return model.jobs.hasActiveJob ? "Estimated after conversions finish" : "Estimating…"
        }
    }
}
