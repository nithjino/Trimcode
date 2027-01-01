#if os(Linux)
import CLinux
import ConversionCore
import Foundation

extension CaptionRenderer {
    /// The Mac drawing above, with Pango and Cairo: same size rule, margins, colors, and outline.
    /// Pango falls back to other fonts for scripts (and emoji) that "Sans" lacks.
    public static func png(_ caption: Caption, width: Int, height: Int) -> Data? {
        guard width > 0, height > 0, let surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, Int32(width), Int32(height)) else { return nil }
        defer { cairo_surface_destroy(surface) }
        guard let context = cairo_create(surface) else { return nil }
        defer { cairo_destroy(context) }
        guard let layout = pango_cairo_create_layout(context) else { return nil }
        defer { g_object_unref(gpointer(layout)) }

        let fontSize = min(max(caption.size, Caption.sizeRange.lowerBound), Caption.sizeRange.upperBound) * Double(height)
        let font = pango_font_description_from_string("Sans")
        defer { pango_font_description_free(font) }
        pango_font_description_set_absolute_size(font, fontSize * Double(PANGO_SCALE)) // Pixels, not points.
        pango_layout_set_font_description(layout, font)
        let margin = Double(width) * 0.05
        let available = (width: Double(width) - 2 * margin, height: Double(height) - 2 * margin)
        pango_layout_set_width(layout, Int32(available.width * Double(PANGO_SCALE)))
        pango_layout_set_wrap(layout, PANGO_WRAP_WORD_CHAR)
        pango_layout_set_alignment(layout, PANGO_ALIGN_CENTER)
        pango_layout_set_text(layout, caption.text, -1)

        var natural: Int32 = 0
        pango_layout_get_pixel_size(layout, nil, &natural)
        let textHeight = min(Double(natural), available.height)
        let y = switch caption.position {
        case .top: margin
        case .middle: (Double(height) - textHeight) / 2
        case .bottom: Double(height) - margin - textHeight
        }
        if Double(natural) > available.height {
            cairo_rectangle(context, 0, y, Double(width), textHeight)
            cairo_clip(context)
        }
        if caption.outline {
            cairo_move_to(context, margin, y)
            pango_cairo_layout_path(context, layout)
            let shade = caption.color == .black ? 1.0 : 0.0
            cairo_set_source_rgb(context, shade, shade, shade)
            cairo_set_line_width(context, fontSize * 0.04)
            cairo_set_line_join(context, CAIRO_LINE_JOIN_ROUND)
            cairo_stroke(context)
        }
        switch caption.color {
        case .white: cairo_set_source_rgb(context, 1, 1, 1)
        case .yellow: cairo_set_source_rgb(context, 1, 0.85, 0)
        case .black: cairo_set_source_rgb(context, 0, 0, 0)
        }
        cairo_move_to(context, margin, y)
        pango_cairo_show_layout(context, layout) // Not the filled path: that would lose color emoji.

        guard cairo_status(context) == CAIRO_STATUS_SUCCESS else { return nil }
        var data = Data()
        let status = withUnsafeMutablePointer(to: &data) { destination in
            cairo_surface_write_to_png_stream(surface, { destination, bytes, count in
                guard let destination, let bytes else { return CAIRO_STATUS_WRITE_ERROR }
                destination.assumingMemoryBound(to: Data.self).pointee.append(bytes, count: Int(count))
                return CAIRO_STATUS_SUCCESS
            }, destination)
        }
        return status == CAIRO_STATUS_SUCCESS ? data : nil
    }
}
#endif
