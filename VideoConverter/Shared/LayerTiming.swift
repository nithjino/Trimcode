import ConversionCore

/// When and where one caption, image, or blur is shown, and how the playhead changes that.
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
              let updated = recipe?.splitting(layer, at: time, duration: duration, frame: frame) else { AppFeedback.beep(); return }
        model.workspace.setEdits(sourceID, undoName: "Split \(name)") { $0 = updated }
        preview?.selectedLayer = layer.following
        preview?.showEdited(at: time)
    }

    func setBoundary(start: Bool) {
        guard let time = livePlayhead, let recipe, let duration,
              let shown = recipe.shownRange(of: layer, duration: duration),
              let range = TimeRange(start: start ? time : shown.start, end: start ? shown.end : time),
              range.start >= .zero, range.end <= duration else { AppFeedback.beep(); return }
        model.workspace.setEdits(sourceID, undoName: "Set \(name) \(start ? "Start" : "End")") { $0.setShownRange(range, of: layer) }
        preview?.selectedLayer = layer
    }
}
