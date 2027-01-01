import ConversionCore
import Foundation
#if canImport(CoreText)
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
#endif

/// Draws a caption with Core Text into a transparent PNG at the output size (specification
/// section 6.4). The text is never part of FFmpeg syntax: quotes, colons, brackets, percent signs,
/// and newlines are just characters here. The system UI font cascades to other scripts, so
/// non-Latin text renders with the system's fallback fonts. Preview and export use the same PNG.
public enum CaptionRenderer {
    #if canImport(CoreText) // Linux: `CaptionRenderer+Linux.swift`.
    public static func png(_ caption: Caption, width: Int, height: Int) -> Data? {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))

        let fontSize = CGFloat(min(max(caption.size, Caption.sizeRange.lowerBound), Caption.sizeRange.upperBound)) * CGFloat(height)
        let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil) ?? CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        let fill: CGColor = switch caption.color {
        case .white: CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        case .yellow: CGColor(red: 1, green: 0.85, blue: 0, alpha: 1)
        case .black: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        }
        let outline: CGColor = caption.color == .black ? CGColor(red: 1, green: 1, blue: 1, alpha: 1) : CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        var alignment = CTTextAlignment.center
        let paragraph = withUnsafeBytes(of: &alignment) { pointer in
            var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: pointer.baseAddress!)
            return CTParagraphStyleCreate(&setting, 1)
        }
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): fill,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
        ]
        if caption.outline {
            // A negative width strokes and fills.
            attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -4.0
            attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = outline
        }
        let text = NSAttributedString(string: caption.text, attributes: attributes)
        let framesetter = CTFramesetterCreateWithAttributedString(text)
        let margin = CGFloat(width) * 0.05
        let available = CGSize(width: CGFloat(width) - 2 * margin, height: CGFloat(height) - 2 * margin)
        let fitted = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0), nil, available, nil)
        let textHeight = min(ceil(fitted.height), available.height)
        // Core Graphics puts the origin at the bottom left.
        let y: CGFloat = switch caption.position {
        case .top: CGFloat(height) - margin - textHeight
        case .middle: (CGFloat(height) - textHeight) / 2
        case .bottom: margin
        }
        let path = CGPath(rect: CGRect(x: margin, y: y, width: available.width, height: textHeight), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, context)

        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
    #endif

    /// Bump when drawing changes, so earlier rendered files are never reused for new output.
    static let renderingVersion = 1

    /// Renders every caption layer of `timeline` into `directory` and returns where each one is.
    ///
    /// Names follow what the picture depends on (code review R07): the caption's look (text,
    /// size, position, color, outline), the output size, the renderer version, and the system
    /// (its fonts draw the text). A completed file with that name is reused without drawing or
    /// encoding anything; files are written atomically, so one that exists is complete. Only
    /// files in `created` were drawn by this call.
    ///
    /// `willCreate` is told each new file's path before it is written (an attempt journals it);
    /// returning `false` stops. On failure every file this call created is removed again, so
    /// nothing unrecorded is left behind; files that already existed are left as they were.
    public static func render(_ timeline: TimelinePlan, captions: [Caption], into directory: String,
                              willCreate: ((String) -> Bool)? = nil) -> (assets: [Int: String], files: [String], created: [String])? {
        var assets: [Int: String] = [:]
        var files: [String] = []
        var created: [String] = []
        func fail() -> (assets: [Int: String], files: [String], created: [String])? {
            for path in created { unlink(path) }
            return nil
        }
        for layer in timeline.overlays {
            guard case .caption(let index) = layer.content else { continue }
            guard captions.indices.contains(index), let name = fileName(captions[index], index: index, width: layer.width, height: layer.height) else {
                return fail()
            }
            let path = directory + "/" + name
            if !FileManager.default.fileExists(atPath: path) {
                guard let data = png(captions[index], width: layer.width, height: layer.height) else { return fail() }
                guard willCreate?(path) ?? true else { return fail() }
                created.append(path)
                guard (try? data.write(to: URL(filePath: path), options: .atomic)) != nil else { return fail() }
            }
            assets[index] = path
            files.append(path)
        }
        return (assets, files, created)
    }

    /// `caption-<index>-<width>x<height>-<hash of everything the picture depends on>.png`.
    static func fileName(_ caption: Caption, index: Int, width: Int, height: Int) -> String? {
        struct Look: Encodable {
            var text: String
            var size: Double
            var position: CaptionPosition
            var color: CaptionColor
            var outline: Bool
            var width: Int
            var height: Int
            var renderer: Int
            var system: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Look(text: caption.text, size: caption.size, position: caption.position, color: caption.color,
                                                  outline: caption.outline, width: width, height: height, renderer: renderingVersion,
                                                  system: ProcessInfo.processInfo.operatingSystemVersionString)) else { return nil }
        return "caption-\(index)-\(width)x\(height)-\(StableHash.hex(data)).png"
    }
}

/// A short stable content hash for generated file names (FNV-1a, 64-bit).
enum StableHash {
    /// Always 16 hex digits (zero-padded), so the preview cache can tell its folders from others.
    static func hex(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        let digits = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }
}
