import AppKit
import ConversionCore
import SwiftUI

/// A time value typed as `m:ss.mmm` with a stepper (specification section 4.4: time controls
/// expose formatted values and increment/decrement actions to VoiceOver). Invalid text beeps
/// and reverts; the value is committed on Return or when focus leaves.
struct TimeField: View {
    let label: String
    var identifier: String?
    let time: MediaTime?
    var placeholder = "0:00.000"
    /// Step for the stepper and VoiceOver increment/decrement (one frame, or 0.1 s).
    let step: TimeStep
    let commit: (MediaTime) -> Void

    @State private var input = Input()
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 2) {
            TextField(label, text: $input.text, prompt: Text(placeholder))
                .labelsHidden()
                .font(.body.monospacedDigit())
                .frame(width: 92)
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .onSubmit {
                    commitText()
                    focused = false
                }
                .onChange(of: focused) { _, isFocused in
                    guard !isFocused else { return }
                    commitText()
                    input.display(time)
                }
                .accessibilityLabel(label)
                .accessibilityValue(time.map(Timecode.format) ?? placeholder)
                .accessibilityIdentifier(identifier ?? label)
                .help("\(label): type a time such as 1:02.500")
            Stepper(label, onIncrement: { nudge(by: 1) }, onDecrement: { nudge(by: -1) })
                .labelsHidden()
                .accessibilityLabel(label)
                .accessibilityHint("Steps by \(step.description)")
                .help("Step by \(step.description)")
        }
        .onAppear { input.display(time) }
        .onChange(of: time) { _, newTime in
            // End editing before updating the field so AppKit's text undo doesn't capture the change.
            if focused { focused = false } else { input.display(newTime) }
        }
    }

    private func commitText() {
        switch input.takeEdit(currentTime: time) {
        case .unchanged: break
        case .invalid: NSSound.beep()
        case .value(let time): commit(time)
        }
    }

    private func nudge(by direction: Int64) {
        let base = time ?? .zero
        let delta = step.step.multiplied(by: Rational(direction, 1)!) ?? .zero
        guard let next = base.adding(delta) else { return }
        commit(max(next, .zero))
    }

    struct Input {
        enum Edit: Equatable {
            case unchanged, invalid, value(MediaTime)
        }

        var text = ""
        private var displayedTime: MediaTime?
        private var settledText = ""

        mutating func display(_ time: MediaTime?) {
            displayedTime = time
            settledText = time.map(Timecode.format) ?? ""
            text = settledText
        }

        mutating func takeEdit(currentTime: MediaTime?) -> Edit {
            let value = text.trimmingCharacters(in: .whitespaces)
            guard currentTime == displayedTime, !value.isEmpty, value != settledText else { return .unchanged }
            settledText = value
            guard let time = Timecode.parse(value) else { return .invalid }
            return .value(time)
        }
    }
}

/// A whole-number field with optional live updates. Invalid text beeps and reverts on Return
/// or when focus leaves.
struct IntegerField: View {
    let label: String
    let identifier: String
    let value: Int
    var width: CGFloat = 56
    var validValues = 0...Int.max
    var updatesWhileTyping = false
    let commit: (Int) -> Void

    @State private var text = ""
    @State private var committedText = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: Binding(
            get: { text },
            set: {
                text = $0
                if updatesWhileTyping, let number = validNumber { commit(number) }
            }
        ))
            .labelsHidden()
            .font(.body.monospacedDigit())
            .multilineTextAlignment(.trailing)
            .frame(width: width)
            .focused($focused)
            .onSubmit(commitText)
            .onChange(of: focused) { _, isFocused in
                guard !isFocused else { return }
                commitText()
                display(value)
            }
            .onAppear { display(value) }
            .onChange(of: value) { _, newValue in
                if !focused {
                    display(newValue)
                } else if updatesWhileTyping, let number = validNumber, number != newValue {
                    display(newValue) // Reflect a draft undo while the field has focus.
                }
            }
            .accessibilityLabel(label)
            .accessibilityValue(String(value))
            .accessibilityIdentifier(identifier)
    }

    private var validNumber: Int? {
        guard let number = Int(text.trimmingCharacters(in: .whitespaces)), validValues.contains(number) else { return nil }
        return number
    }

    private func commitText() {
        // A moving playhead can change the displayed value without any new user input.
        guard text != committedText else { return }
        guard let number = validNumber else {
            if text.trimmingCharacters(in: .whitespaces) != String(value) { NSSound.beep() }
            display(value)
            return
        }
        committedText = text
        if !updatesWhileTyping, number != value { commit(number) }
    }

    private func display(_ number: Int) {
        text = String(number)
        committedText = text
    }
}

/// A time control's step and how VoiceOver and help describe it.
typealias TimeStep = (step: MediaTime, description: String)

extension MediaTime {
    /// A tenth of a second, for times not tied to frames (fades, caption and overlay intervals).
    static let tenthStep: TimeStep = (MediaTime.tenthOfASecond, "0.1 second")

    /// One nominal frame for stepping, or 0.1 s when the rate is unknown.
    static func stepFor(_ video: VideoProperties?) -> TimeStep {
        if let rate = video?.frameTiming.nominalRate, rate.isPositive,
           let frame = MediaTime(value: rate.denominator, timescale: rate.numerator) {
            if case .constant = video?.frameTiming { return (frame, "one frame") }
            return (frame, "about one frame (approximate: frame timing varies)")
        }
        return tenthStep
    }
}

/// Draggable crop rectangle over the upright source picture. Coordinates are translated
/// through the displayed content rect, so letterbox and pillarbox bars never shift the crop
/// (section 6.2). The inspector's Crop fields are the keyboard and VoiceOver alternative.
struct CropOverlay: View {
    let crop: CropRect
    let pictureWidth: Int
    let pictureHeight: Int
    let change: (CropRect) -> Void

    @State private var dragStart: CropRect?

    var body: some View {
        GeometryReader { proxy in
            let content = PreviewGeometry.contentRect(pictureWidth: pictureWidth, pictureHeight: pictureHeight,
                                                      viewWidth: proxy.size.width, viewHeight: proxy.size.height)
            let rect = PreviewGeometry.viewRect(for: crop, content: content, pictureWidth: pictureWidth, pictureHeight: pictureHeight)
            let scale = PreviewGeometry.pixelsPerPoint(content: content, pictureWidth: pictureWidth, pictureHeight: pictureHeight)
            ZStack(alignment: .topLeading) {
                // Dim what will be removed.
                Path { path in
                    path.addRect(CGRect(x: content.x, y: content.y, width: content.width, height: content.height))
                    path.addRect(CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height))
                }
                .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                Rectangle()
                    .strokeBorder(.white, lineWidth: 1.5)
                    .background(Color.white.opacity(0.001)) // Hit-testable interior.
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.x, y: rect.y)
                    .gesture(drag(.body, scale: scale))
                    .accessibilityElement()
                    .accessibilityLabel("Crop area")
                    .accessibilityValue("\(crop.width) by \(crop.height) pixels at \(crop.x), \(crop.y)")
                    .accessibilityHint("Use the Crop fields in the inspector to change it precisely.")

                ForEach(CropEditing.Handle.allCases.filter { $0 != .body }, id: \.self) { handle in
                    let point = corner(handle, of: rect)
                    Circle()
                        .fill(.white)
                        .overlay(Circle().strokeBorder(.black.opacity(0.4)))
                        .frame(width: 12, height: 12)
                        .contentShape(Rectangle().inset(by: -6))
                        .offset(x: point.x - 6, y: point.y - 6)
                        .gesture(drag(handle, scale: scale))
                        .accessibilityHidden(true)
                }
            }
        }
    }

    private func corner(_ handle: CropEditing.Handle, of rect: ViewRect) -> CGPoint {
        switch handle {
        case .topLeft: CGPoint(x: rect.x, y: rect.y)
        case .topRight: CGPoint(x: rect.x + rect.width, y: rect.y)
        case .bottomLeft: CGPoint(x: rect.x, y: rect.y + rect.height)
        case .bottomRight, .body: CGPoint(x: rect.x + rect.width, y: rect.y + rect.height)
        }
    }

    private func drag(_ handle: CropEditing.Handle, scale: (x: Double, y: Double)) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                let start = dragStart ?? crop
                if dragStart == nil { dragStart = crop }
                let dx = Int((value.translation.width * scale.x).rounded())
                let dy = Int((value.translation.height * scale.y).rounded())
                change(CropEditing.dragged(start, handle: handle, dx: dx, dy: dy, pictureWidth: pictureWidth, pictureHeight: pictureHeight))
            }
            .onEnded { _ in dragStart = nil }
    }
}

/// Image overlays and blurs as draggable rectangles over the edited picture (decisions D30, D31).
/// Positions are output pixels, translated through the displayed content rect like the crop.
/// While a layer is dragged, the view shows the edited still rendered without that layer
/// (`PreviewModel.LayerDrag.base`) and draws the layer itself under the pointer; the draft
/// changes once, when the drag ends, and the real edited still replaces the drawing. The
/// inspector's fields are the keyboard and VoiceOver alternative.
struct LayerRectOverlay: View {
    enum Content {
        case image(opacity: Double)
        case blur(strength: Int)
    }

    struct Item: Identifiable {
        var layer: EditRecipe.Layer
        var label: String
        var rect: CropRect
        var content: Content
        var minimumSide: Int
        var commit: (CropRect, CropRect) -> Bool
        var id: EditRecipe.Layer { layer }
        /// Image overlays keep their shape: only the bottom-right handle, which sets the width.
        var keepsAspect: Bool { if case .image = content { true } else { false } }
    }

    let items: [Item]
    let pictureWidth: Int
    let pictureHeight: Int
    let selected: EditRecipe.Layer?
    let drag: PreviewModel.LayerDrag?
    let begin: (EditRecipe.Layer) -> Void
    let end: (_ changed: Bool) -> Void

    @State private var live: (layer: EditRecipe.Layer, start: CropRect, rect: CropRect)?

    var body: some View {
        GeometryReader { proxy in
            let content = PreviewGeometry.contentRect(pictureWidth: pictureWidth, pictureHeight: pictureHeight,
                                                      viewWidth: proxy.size.width, viewHeight: proxy.size.height)
            let scale = PreviewGeometry.pixelsPerPoint(content: content, pictureWidth: pictureWidth, pictureHeight: pictureHeight)
            ZStack(alignment: .topLeading) {
                if let drag, let base = drag.base, let item = items.first(where: { $0.layer == drag.layer }) {
                    liveDrawing(item, base: base, image: drag.image, content: content)
                }
                ForEach(items) { item in
                    let shown = shownRect(item)
                    let rect = PreviewGeometry.viewRect(for: shown, content: content, pictureWidth: pictureWidth, pictureHeight: pictureHeight)
                    Rectangle()
                        .strokeBorder(selected == item.layer ? Color.accentColor : .white,
                                      style: StrokeStyle(lineWidth: 1.5, dash: item.keepsAspect ? [] : [5, 3]))
                        .background(Color.white.opacity(0.001)) // Hit-testable interior.
                        .frame(width: max(rect.width, 1), height: max(rect.height, 1))
                        .overlay(alignment: .topLeading) {
                            Text(item.label).font(.caption2.weight(.semibold))
                                .padding(.horizontal, 4).padding(.vertical, 2)
                                .foregroundStyle(.white).background(.black.opacity(0.75))
                                .fixedSize().allowsHitTesting(false).accessibilityHidden(true)
                        }
                        .offset(x: rect.x, y: rect.y)
                        .gesture(dragGesture(item, handle: .body, scale: scale))
                        .help("Drag to move \(item.label.lowercased())")
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(item.label)
                        .accessibilityValue("\(shown.width) by \(shown.height) pixels at \(shown.x), \(shown.y)")
                        .accessibilityHint("Use its fields in the inspector to change it precisely.")
                        .accessibilityAddTraits(selected == item.layer ? .isSelected : [])
                        .accessibilityIdentifier("previewLayer-\(item.label)")
                    ForEach(handles(item), id: \.self) { handle in
                        let point = corner(handle, of: rect)
                        Circle()
                            .fill(.white)
                            .overlay(Circle().strokeBorder(.black.opacity(0.4)))
                            .frame(width: 12, height: 12)
                            .contentShape(Rectangle().inset(by: -6))
                            .offset(x: point.x - 6, y: point.y - 6)
                            .gesture(dragGesture(item, handle: handle, scale: scale))
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }

    private func shownRect(_ item: Item) -> CropRect {
        live.flatMap { $0.layer == item.layer ? $0.rect : nil } ?? item.rect
    }

    /// The still without the dragged layer, and the layer drawn at its current rectangle. An
    /// approximation for placing only: the blur is SwiftUI's, not FFmpeg's boxblur.
    private func liveDrawing(_ item: Item, base: NSImage, image: NSImage?, content: ViewRect) -> some View {
        let rect = PreviewGeometry.viewRect(for: shownRect(item), content: content, pictureWidth: pictureWidth, pictureHeight: pictureHeight)
        let x = rect.x - content.x, y = rect.y - content.y
        let pointsPerPixel = content.width / Double(max(pictureWidth, 1))
        return ZStack(alignment: .topLeading) {
            Image(nsImage: base).resizable().allowedDynamicRange(.high).frame(width: content.width, height: content.height)
            switch item.content {
            case .image(let opacity):
                if let image {
                    Image(nsImage: image).resizable()
                        .frame(width: rect.width, height: rect.height)
                        .opacity(opacity)
                        .offset(x: x, y: y)
                }
            case .blur(let strength):
                let shown = shownRect(item)
                let radius = BlurRegion(x: shown.x, y: shown.y, width: shown.width, height: shown.height, strength: strength).radius
                Image(nsImage: base).resizable().allowedDynamicRange(.high)
                    .frame(width: content.width, height: content.height)
                    .blur(radius: Double(radius) * pointsPerPixel * 0.6, opaque: true)
                    .mask(alignment: .topLeading) {
                        Rectangle().frame(width: rect.width, height: rect.height).offset(x: x, y: y)
                    }
            }
        }
        .frame(width: content.width, height: content.height, alignment: .topLeading)
        .clipped()
        .offset(x: content.x, y: content.y)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func handles(_ item: Item) -> [CropEditing.Handle] {
        item.keepsAspect ? [.bottomRight] : [.topLeft, .topRight, .bottomLeft, .bottomRight]
    }

    private func corner(_ handle: CropEditing.Handle, of rect: ViewRect) -> CGPoint {
        switch handle {
        case .topLeft: CGPoint(x: rect.x, y: rect.y)
        case .topRight: CGPoint(x: rect.x + rect.width, y: rect.y)
        case .bottomLeft: CGPoint(x: rect.x, y: rect.y + rect.height)
        case .bottomRight, .body: CGPoint(x: rect.x + rect.width, y: rect.y + rect.height)
        }
    }

    private func dragGesture(_ item: Item, handle: CropEditing.Handle, scale: (x: Double, y: Double)) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                let start = live.flatMap { $0.layer == item.layer ? $0.start : nil } ?? item.rect
                if live?.layer != item.layer { begin(item.layer) }
                let dx = Int((value.translation.width * scale.x).rounded())
                let dy = Int((value.translation.height * scale.y).rounded())
                let rect = item.keepsAspect && handle != .body
                    ? CropEditing.resizedKeepingShape(start, dx: dx, minimumSide: item.minimumSide, pictureWidth: pictureWidth)
                    : CropEditing.dragged(start, handle: handle, dx: dx, dy: dy, pictureWidth: pictureWidth, pictureHeight: pictureHeight,
                                          minimumSide: item.minimumSide)
                live = (item.layer, start, rect)
            }
            .onEnded { _ in
                var changed = false
                if let live, live.layer == item.layer, live.rect != live.start {
                    changed = item.commit(live.rect, live.start)
                }
                live = nil
                end(changed)
            }
    }
}
