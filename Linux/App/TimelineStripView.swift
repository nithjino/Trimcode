import Adwaita
import ConversionCore

/// The whole video as a row of pictures with its waveform (D53). A click or drag moves the
/// playhead; the yellow handles trim. The fields around it do the same without a pointer.
@MainActor
struct TimelineStripView {
    let scope: SourceScope
    let duration: MediaTime
    /// A drag ended: the picture can be asked for at once.
    let released: @MainActor () -> Void

    private static let height = 52
    private static let handle = 10.0

    private enum Target { case start, end, playhead }

    private var editing: TimelineEditing {
        TimelineEditing(model: scope.model, sourceID: scope.sourceID, asset: scope.asset, duration: duration, edits: scope.edits,
                        compiled: scope.compiled, video: scope.video, preview: scope.preview)
    }

    func view() -> Widget {
        let scope = scope, model = scope.model, released = released
        let pictures = Box(orientation: GTK_ORIENTATION_HORIZONTAL).cssClass("timeline-strip")
        pictures.homogeneous = true
        for index in 0..<TimelineStrip.frameCount {
            let picture = Picture()
            picture.canShrink = true
            picture.contentFit = GTK_CONTENT_FIT_COVER
            picture.following { $0.setPaintable(model.strips[scope.sourceID]?.frames[index]) }
            pictures.append(picture)
        }
        let waveform = Picture().cssClass("timeline-waveform").valign(.end)
        waveform.canShrink = true
        waveform.contentFit = GTK_CONTENT_FIT_FILL
        waveform.setSizeRequest(width: -1, height: 24)
        waveform.following {
            let image = model.strips[scope.sourceID]?.waveform
            $0.setPaintable(image)
            $0.visible = image != nil
        }
        for widget in [pictures, waveform] as [Widget] {
            widget.marginStart = Int(Self.handle)
            widget.marginEnd = Int(Self.handle)
        }
        let marks = DrawingArea()
        marks.following { marks in
            _ = (scope.edits.trim, scope.edits.segments, scope.preview.stripPlayhead(edits: scope.compiled), scope.preview.canEditTrim)
            marks.queueDraw()
        }
        marks.setDrawFunc { context, width, height in draw(context, Double(width), Double(height)) }
        marks.tooltipText = "Click to move the playhead. Drag a handle to trim."

        var target = Target.playhead
        let move: @MainActor (Double, Int) -> Void = { x, width in
            let time = editing.time(atFraction: (x - Self.handle) / max(Double(width) - 2 * Self.handle, 1))
            switch target {
            case .start: editing.setTrim(start: time)
            case .end: editing.setTrim(end: time)
            case .playhead: editing.seek(to: time)
            }
        }
        let gesture = GestureDrag()
        gesture.onDragBegin { [weak marks] x, _ in
            guard let marks else { return }
            target = under(x, Double(marks.width))
            if target == .playhead { move(x, marks.width) }
        }
        gesture.onDragUpdate { [weak marks, weak gesture] offset, _ in
            if let marks, let start = gesture?.startPoint { move(start.x + offset, marks.width) }
        }
        gesture.onDragEnd { _, _ in released() }
        marks.addController(gesture)
        let motion = EventControllerMotion()
        motion.onMotion { [weak marks] x, _ in
            if let marks { gtk_widget_set_cursor_from_name(marks.widgetPointer, under(x, Double(marks.width)) == .playhead ? nil : "ew-resize") }
        }
        marks.addController(motion)

        let strip = Overlay()
        strip.child = pictures
        strip.addOverlay(waveform)
        strip.addOverlay(marks)
        strip.setSizeRequest(width: -1, height: Self.height)
        strip.setAccessibleLabel("Timeline")
        return strip.working(on: { model.stripKey(scope.sourceID) }) { if let key = $0 { await model.loadStrip(key, sourceID: scope.sourceID) } }
    }

    private func x(_ time: MediaTime, _ width: Double) -> Double { Self.handle + time.seconds / duration.seconds * (width - 2 * Self.handle) }

    private func under(_ x: Double, _ width: Double) -> Target {
        let editing = editing
        guard editing.trimEditable else { return .playhead }
        let start = self.x(editing.start, width), end = self.x(editing.end, width)
        if x >= end - 2, x <= end + Self.handle + 4 { return .end }
        return x >= start - Self.handle - 4 && x <= start + 2 ? .start : .playhead
    }

    private func draw(_ context: CairoContext, _ width: Double, _ height: Double) {
        let editing = editing, kept = editing.kept
        func box(_ range: TimeRange) -> (x: Double, width: Double) { (x(range.start, width), max(x(range.end, width) - x(range.start, width), 2)) }
        // What the edits leave out is dimmed: everything except the kept parts.
        context.setSourceRGBA(0, 0, 0, 0.65)
        cairo_set_fill_rule(context.pointer, CAIRO_FILL_RULE_WINDING)
        var from = Self.handle
        for part in kept.map(box).sorted(by: { $0.x < $1.x }) {
            if part.x > from { context.rectangle(x: from, y: 0, width: part.x - from, height: height) }
            from = max(from, part.x + part.width)
        }
        if from < width - Self.handle { context.rectangle(x: from, y: 0, width: width - Self.handle - from, height: height) }
        context.fill()
        let yellow = editing.trimEditable || scope.edits.segments.count > 1
        if yellow { context.setSourceRGB(0.96, 0.76, 0.07) } else { context.setSourceRGB(0.6, 0.6, 0.6) }
        if scope.edits.segments.isEmpty {
            for (edge, direction) in [(x(editing.start, width) - Self.handle, -1.0), (x(editing.end, width), 1.0)] {
                if yellow { context.setSourceRGB(0.96, 0.76, 0.07) } else { context.setSourceRGB(0.6, 0.6, 0.6) }
                context.roundedRectangle(x: edge, y: 0, width: Self.handle, height: height, radius: 3)
                context.fill()
                context.setSourceRGB(0.1, 0.1, 0.1)
                context.setLineWidth(1.5)
                context.moveTo(x: edge + Self.handle / 2 - direction * 1.5, y: height / 2 - 5)
                context.lineTo(x: edge + Self.handle / 2 + direction * 1.5, y: height / 2)
                context.lineTo(x: edge + Self.handle / 2 - direction * 1.5, y: height / 2 + 5)
                context.stroke()
            }
        } else if kept.count > 1 {
            context.setLineWidth(2)
            for part in kept.map(box) { context.rectangle(x: part.x, y: 1, width: part.width, height: height - 2) }
            context.stroke()
        }
        if let playhead = scope.preview.stripPlayhead(edits: scope.compiled) {
            let x = x(min(playhead, duration), width)
            context.setSourceRGBA(0, 0, 0, 0.6)
            context.rectangle(x: x - 2, y: 0, width: 4, height: height)
            context.fill()
            context.setSourceRGB(1, 1, 1)
            context.rectangle(x: x - 1, y: 0, width: 2, height: height)
            context.fill()
        }
    }
}
