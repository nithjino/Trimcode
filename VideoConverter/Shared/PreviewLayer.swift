import ConversionCore

/// An image overlay or blur as a rectangle to drag over the edited picture (D30, D31). `commit`
/// takes the new and the starting rectangle and returns whether anything changed.
struct PreviewLayer: Identifiable {
    enum Content {
        case image(opacity: Double)
        case blur(strength: Int)
    }

    var layer: EditRecipe.Layer
    var label: String
    var rect: CropRect
    var content: Content
    var minimumSide: Int
    var commit: (CropRect, CropRect) -> Bool
    var id: EditRecipe.Layer { layer }
    /// Image overlays keep their shape: only the bottom-right handle, which sets the width.
    var keepsAspect: Bool { if case .image = content { true } else { false } }

    /// Image overlays and blurs as rectangles to drag on the edited still (decision D30). Each
    /// finished drag is one undoable edit, like the inspector's fields.
    @MainActor
    static func items(_ edits: EditRecipe, compiled: CompiledEdits, preview: PreviewModel, model: AppModel, sourceID: String,
                      video: VideoProperties?) -> [PreviewLayer] {
        let time = preview.editedTime
        func timing(_ layer: EditRecipe.Layer) -> LayerTiming {
            LayerTiming(model: model, sourceID: sourceID, layer: layer, preview: preview, compiled: compiled, video: video)
        }
        let images = edits.overlays.enumerated().compactMap { index, overlay -> PreviewLayer? in
            guard overlay.interval?.contains(time) != false else { return nil }
            let timing = timing(.image(index))
            let position = timing.position(at: time, keys: overlay.keyframes, x: overlay.x, y: overlay.y,
                                           width: overlay.width, height: overlay.height)
            return PreviewLayer(layer: .image(index), label: "Image \(index + 1)",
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
        let blurs = edits.blurs.enumerated().compactMap { index, blur -> PreviewLayer? in
            guard blur.interval?.contains(time) != false else { return nil }
            let timing = timing(.blur(index))
            let position = timing.position(at: time, keys: blur.keyframes, x: blur.x, y: blur.y, width: blur.width, height: blur.height)
            return PreviewLayer(layer: .blur(index), label: "Blur \(index + 1)",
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
}
