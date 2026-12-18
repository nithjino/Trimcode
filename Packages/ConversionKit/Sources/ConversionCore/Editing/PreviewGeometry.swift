/// A rectangle in view points (preview coordinates).
public struct ViewRect: Sendable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Mapping between preview view points and source pixels (specification section 6.2: translate
/// from preview coordinates using the displayed content rect, excluding letterboxing).
public enum PreviewGeometry {
    /// Where a `pictureWidth × pictureHeight` picture appears when aspect-fit and centered in a
    /// `viewWidth × viewHeight` view. Bars (letterbox or pillarbox) are outside this rect.
    public static func contentRect(pictureWidth: Int, pictureHeight: Int, viewWidth: Double, viewHeight: Double) -> ViewRect {
        guard pictureWidth > 0, pictureHeight > 0, viewWidth > 0, viewHeight > 0 else {
            return ViewRect(x: 0, y: 0, width: 0, height: 0)
        }
        let scale = min(viewWidth / Double(pictureWidth), viewHeight / Double(pictureHeight))
        let width = Double(pictureWidth) * scale
        let height = Double(pictureHeight) * scale
        return ViewRect(x: (viewWidth - width) / 2, y: (viewHeight - height) / 2, width: width, height: height)
    }

    /// Where a crop rectangle appears in the view.
    public static func viewRect(for crop: CropRect, content: ViewRect, pictureWidth: Int, pictureHeight: Int) -> ViewRect {
        guard pictureWidth > 0, pictureHeight > 0 else { return content }
        let sx = content.width / Double(pictureWidth)
        let sy = content.height / Double(pictureHeight)
        return ViewRect(x: content.x + Double(crop.x) * sx, y: content.y + Double(crop.y) * sy,
                        width: Double(crop.width) * sx, height: Double(crop.height) * sy)
    }

    /// Pixels per view point along each axis (to turn a drag distance into pixels).
    public static func pixelsPerPoint(content: ViewRect, pictureWidth: Int, pictureHeight: Int) -> (x: Double, y: Double) {
        guard content.width > 0, content.height > 0 else { return (0, 0) }
        return (Double(pictureWidth) / content.width, Double(pictureHeight) / content.height)
    }
}

/// Pure crop adjustments used by dragging and by the numeric fields; results always fit the
/// picture and respect the minimum size.
public enum CropEditing {
    public enum Handle: Sendable, Hashable, CaseIterable {
        case body, topLeft, topRight, bottomLeft, bottomRight
    }

    /// Applies a drag of `dx, dy` source pixels on `handle` to the crop as it was when the drag began.
    /// `minimumSide` lets blur rectangles (D30) use their own smallest size.
    public static func dragged(_ crop: CropRect, handle: Handle, dx: Int, dy: Int,
                               pictureWidth: Int, pictureHeight: Int, minimumSide: Int = CropRect.minimumSide) -> CropRect {
        let minimum = min(minimumSide, pictureWidth, pictureHeight)
        var left = crop.x, top = crop.y, right = crop.x + crop.width, bottom = crop.y + crop.height
        switch handle {
        case .body:
            let x = clamp(crop.x + dx, 0, pictureWidth - crop.width)
            let y = clamp(crop.y + dy, 0, pictureHeight - crop.height)
            return CropRect(x: x, y: y, width: crop.width, height: crop.height)
        case .topLeft:
            left = clamp(left + dx, 0, right - minimum)
            top = clamp(top + dy, 0, bottom - minimum)
        case .topRight:
            right = clamp(right + dx, left + minimum, pictureWidth)
            top = clamp(top + dy, 0, bottom - minimum)
        case .bottomLeft:
            left = clamp(left + dx, 0, right - minimum)
            bottom = clamp(bottom + dy, top + minimum, pictureHeight)
        case .bottomRight:
            right = clamp(right + dx, left + minimum, pictureWidth)
            bottom = clamp(bottom + dy, top + minimum, pictureHeight)
        }
        return CropRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// Resizes from the bottom-right corner keeping the rectangle's shape (image overlays, D30):
    /// the width follows `dx` within the picture, and the height follows the width.
    public static func resizedKeepingShape(_ rect: CropRect, dx: Int, minimumSide: Int, pictureWidth: Int) -> CropRect {
        guard rect.width > 0 else { return rect }
        let width = clamp(rect.width + dx, min(minimumSide, rect.width), max(pictureWidth - rect.x, rect.width))
        let height = max(1, Int((Double(width) * Double(rect.height) / Double(rect.width)).rounded()))
        return CropRect(x: rect.x, y: rect.y, width: width, height: height)
    }

    /// Clamps a crop typed into numeric fields: position first within the picture, then size
    /// within what remains, then the minimum.
    public static func clamped(_ crop: CropRect, pictureWidth: Int, pictureHeight: Int) -> CropRect {
        let minimum = min(CropRect.minimumSide, pictureWidth, pictureHeight)
        let x = clamp(crop.x, 0, pictureWidth - minimum)
        let y = clamp(crop.y, 0, pictureHeight - minimum)
        return CropRect(x: x, y: y,
                        width: clamp(crop.width, minimum, pictureWidth - x),
                        height: clamp(crop.height, minimum, pictureHeight - y))
    }

    static func clamp(_ value: Int, _ low: Int, _ high: Int) -> Int {
        min(max(value, low), max(low, high))
    }
}
