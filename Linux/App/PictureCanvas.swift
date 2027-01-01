import Adwaita
import ConversionCore

/// The crop rectangle, or the images and blurs, drawn over the picture and dragged there. The
/// settings have a field for each value, which is the way without a pointer.
@MainActor
struct PictureCanvas {
    let scope: SourceScope
    /// A drag ended: the picture can be asked for at once.
    let released: @MainActor () -> Void

    /// What is drawn now.
    private struct State {
        var crop: CropRect?
        var items: [PreviewLayer] = []
        var width = 1, height = 1
    }

    private struct Drag {
        var handle: CropEditing.Handle
        var item: PreviewLayer?
        var start: CropRect
        var rect: CropRect
    }

    @MainActor
    private final class Live {
        var state = State()
        var drag: Drag?
        var image: (texture: Texture, surface: ImageSurface)?
        var blurred: (texture: Texture, size: Int, surface: ImageSurface)?
    }

    private func state() -> State {
        let preview = scope.preview
        if preview.cropEditing, let size = scope.video?.displaySize {
            return State(crop: scope.edits.crop ?? .full(width: size.width, height: size.height), width: size.width, height: size.height)
        }
        guard preview.mode == .edited, preview.sample == nil, let compiled = scope.compiled else { return State() }
        return State(items: PreviewLayer.items(scope.edits, compiled: compiled, preview: preview, model: scope.model, sourceID: scope.sourceID, video: scope.video),
                     width: compiled.width, height: compiled.height)
    }

    func view() -> Widget {
        let scope = scope, preview = scope.preview, live = Live(), released = released
        let area = DrawingArea()
        area.setAccessibleLabel("Crop and layers on the picture")
        area.following { area in
            live.state = state()
            _ = (preview.selectedLayer, preview.layerDrag?.released, preview.layerDrag?.image)
            area.visible = live.state.crop != nil || !live.state.items.isEmpty
            area.queueDraw()
        }
        area.setDrawFunc { context, width, height in draw(live, context, width, height) }

        let gesture = GestureDrag()
        gesture.onDragBegin { [weak area] x, y in
            guard let area, let hit = hit(live.state, x: x, y: y, width: area.width, height: area.height) else { return }
            live.drag = hit
            if let item = hit.item { preview.beginLayerDrag(item.layer, model: scope.model) }
        }
        gesture.onDragUpdate { [weak area] x, y in
            guard let area, var drag = live.drag else { return }
            let state = live.state
            let scale = PreviewGeometry.pixelsPerPoint(content: content(state, area.width, area.height), pictureWidth: state.width, pictureHeight: state.height)
            let dx = Int((x * scale.x).rounded()), dy = Int((y * scale.y).rounded())
            drag.rect = if let item = drag.item, item.keepsAspect, drag.handle != .body {
                CropEditing.resizedKeepingShape(drag.start, dx: dx, minimumSide: item.minimumSide, pictureWidth: state.width)
            } else {
                CropEditing.dragged(drag.start, handle: drag.handle, dx: dx, dy: dy, pictureWidth: state.width, pictureHeight: state.height,
                                    minimumSide: drag.item?.minimumSide ?? CropRect.minimumSide)
            }
            live.drag = drag
            if drag.item == nil {
                scope.model.workspace.setCrop(scope.sourceID, drag.rect.isFullFrame(width: state.width, height: state.height) ? nil : drag.rect, coalescing: true)
            }
            area.queueDraw()
        }
        gesture.onDragEnd { [weak area] _, _ in
            guard let drag = live.drag else { return }
            live.drag = nil
            if let item = drag.item { preview.endLayerDrag(changed: drag.rect != drag.start && item.commit(drag.rect, drag.start)) }
            area?.queueDraw()
            released()
        }
        area.addController(gesture)
        return area
    }

    private func content(_ state: State, _ width: Int, _ height: Int) -> ViewRect {
        PreviewGeometry.contentRect(pictureWidth: state.width, pictureHeight: state.height, viewWidth: Double(width), viewHeight: Double(height))
    }

    private func handles(_ item: PreviewLayer?) -> [CropEditing.Handle] {
        item?.keepsAspect == true ? [.bottomRight] : [.topLeft, .topRight, .bottomLeft, .bottomRight]
    }

    private func corner(_ handle: CropEditing.Handle, of rect: ViewRect) -> (x: Double, y: Double) {
        (handle == .topLeft || handle == .bottomLeft ? rect.x : rect.x + rect.width, handle == .topLeft || handle == .topRight ? rect.y : rect.y + rect.height)
    }

    /// The corner or rectangle under the pointer; the one drawn last is on top.
    private func hit(_ state: State, x: Double, y: Double, width: Int, height: Int) -> Drag? {
        let content = content(state, width, height)
        let boxes: [(PreviewLayer?, CropRect)] = state.crop.map { [(nil, $0)] } ?? state.items.reversed().map { ($0, $0.rect) }
        for (item, box) in boxes {
            let rect = PreviewGeometry.viewRect(for: box, content: content, pictureWidth: state.width, pictureHeight: state.height)
            for handle in handles(item) {
                let corner = corner(handle, of: rect)
                if abs(corner.x - x) <= 12, abs(corner.y - y) <= 12 { return Drag(handle: handle, item: item, start: box, rect: box) }
            }
            if x >= rect.x, x <= rect.x + rect.width, y >= rect.y, y <= rect.y + rect.height { return Drag(handle: .body, item: item, start: box, rect: box) }
        }
        return nil
    }

    private func draw(_ live: Live, _ context: CairoContext, _ width: Int, _ height: Int) {
        let state = live.state, content = content(state, width, height)
        func view(_ rect: CropRect) -> ViewRect { PreviewGeometry.viewRect(for: rect, content: content, pictureWidth: state.width, pictureHeight: state.height) }
        func outline(_ rect: ViewRect, _ handles: [CropEditing.Handle], selected: Bool) {
            // Dark under light, so the line shows on any picture.
            for (size, shade) in [(3.0, 0.0), (1.5, 1.0)] {
                context.setLineWidth(size)
                if selected, shade == 1 { context.setSourceRGB(0.38, 0.63, 0.92) } else { context.setSourceRGBA(shade, shade, shade, shade == 0 ? 0.6 : 1) }
                context.rectangle(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
                context.stroke()
            }
            for handle in handles {
                let corner = corner(handle, of: rect)
                context.newSubPath()
                context.arc(centerX: corner.x, centerY: corner.y, radius: 6, startAngle: 0, endAngle: 2 * .pi)
                context.setSourceRGB(1, 1, 1)
                context.fillPreserve()
                context.setSourceRGBA(0, 0, 0, 0.5)
                context.setLineWidth(1)
                context.stroke()
            }
        }
        if let crop = state.crop {
            let rect = view(live.drag?.rect ?? crop)
            context.setSourceRGBA(0, 0, 0, 0.55) // What will be removed.
            context.rectangle(x: content.x, y: content.y, width: content.width, height: rect.y - content.y)
            context.rectangle(x: content.x, y: rect.y + rect.height, width: content.width, height: content.y + content.height - rect.y - rect.height)
            context.rectangle(x: content.x, y: rect.y, width: rect.x - content.x, height: rect.height)
            context.rectangle(x: rect.x + rect.width, y: rect.y, width: content.x + content.width - rect.x - rect.width, height: rect.height)
            context.fill()
            return outline(rect, handles(nil), selected: false)
        }
        let preview = scope.preview
        for item in state.items {
            let rect = view(live.drag?.item?.layer == item.layer ? live.drag!.rect : item.rect)
            if let drag = preview.layerDrag, drag.layer == item.layer, let base = drag.base { standIn(item, base, drag.image, rect, content, live, context) }
            outline(rect, handles(item), selected: preview.selectedLayer == item.layer)
            cairo_select_font_face(context.pointer, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
            cairo_set_font_size(context.pointer, 11)
            context.setSourceRGBA(0, 0, 0, 0.75)
            context.rectangle(x: rect.x, y: rect.y, width: Double(item.label.count) * 7 + 8, height: 18)
            context.fill()
            context.setSourceRGB(1, 1, 1)
            context.moveTo(x: rect.x + 4, y: rect.y + 13)
            cairo_show_text(context.pointer, item.label)
        }
    }

    /// The dragged layer itself, until FFmpeg has drawn the new picture. For placing only: a blur is
    /// the picture made small and stretched again, not FFmpeg's `boxblur`.
    private func standIn(_ item: PreviewLayer, _ base: Texture, _ image: Texture?, _ rect: ViewRect, _ content: ViewRect, _ live: Live, _ context: CairoContext) {
        guard case .image(let opacity) = item.content else {
            guard case .blur(let strength) = item.content else { return }
            let shown = live.drag?.rect ?? item.rect
            let radius = BlurRegion(x: shown.x, y: shown.y, width: shown.width, height: shown.height, strength: strength).radius
            let size = max(live.state.width / max(radius, 1), 2)
            if live.blurred?.texture !== base || live.blurred?.size != size {
                live.blurred = ImageSurface(base)?.scaled(toWidth: size).map { (base, size, $0) }
            }
            guard let surface = live.blurred?.surface else { return }
            context.save()
            context.rectangle(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            cairo_clip(context.pointer)
            surface.paint(context.pointer, x: content.x, y: content.y, width: content.width, height: content.height)
            return context.restore()
        }
        guard let image else { return }
        if live.image?.texture !== image { live.image = ImageSurface(image).map { (image, $0) } }
        guard let surface = live.image?.surface else { return }
        surface.paint(context.pointer, x: rect.x, y: rect.y, width: rect.width, height: rect.height, opacity: opacity)
    }
}

/// A picture as cairo draws it.
private final class ImageSurface {
    nonisolated(unsafe) let pointer: OpaquePointer

    @MainActor
    init?(_ texture: Texture) {
        guard let surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, Int32(texture.width), Int32(texture.height)) else { return nil }
        pointer = surface
        guard let data = cairo_image_surface_get_data(surface) else { return nil }
        cairo_surface_flush(surface)
        gdk_texture_download(texture.opaquePointer, data, gsize(cairo_image_surface_get_stride(surface)))
        cairo_surface_mark_dirty(surface)
    }

    private init(width: Int32, height: Int32) { pointer = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height) }

    func scaled(toWidth width: Int) -> ImageSurface? {
        let full = (width: cairo_image_surface_get_width(pointer), height: cairo_image_surface_get_height(pointer))
        let small = (width: Int32(min(width, Int(full.width))), height: max(Int32(Int(full.height) * min(width, Int(full.width)) / max(Int(full.width), 1)), 1))
        let result = ImageSurface(width: small.width, height: small.height)
        guard let context = cairo_create(result.pointer) else { return nil }
        defer { cairo_destroy(context) }
        paint(context, x: 0, y: 0, width: Double(small.width), height: Double(small.height))
        return result
    }

    func paint(_ context: OpaquePointer, x: Double, y: Double, width: Double, height: Double, opacity: Double = 1) {
        cairo_save(context)
        cairo_translate(context, x, y)
        cairo_rectangle(context, 0, 0, width, height)
        cairo_clip(context)
        cairo_scale(context, width / Double(max(cairo_image_surface_get_width(pointer), 1)), height / Double(max(cairo_image_surface_get_height(pointer), 1)))
        cairo_set_source_surface(context, pointer, 0, 0)
        cairo_pattern_set_extend(cairo_get_source(context), CAIRO_EXTEND_PAD) // No see-through edge.
        cairo_paint_with_alpha(context, opacity)
        cairo_restore(context)
    }

    deinit { cairo_surface_destroy(pointer) }
}
