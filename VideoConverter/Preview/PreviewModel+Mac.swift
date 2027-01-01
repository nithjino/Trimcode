import AppKit
import AVFoundation
import ConversionCore
import CoreVideo

/// What the shared `PreviewModel` needs from macOS: AVPlayer, and stills in the color space it uses.
typealias StillImage = NSImage
typealias PreviewPlayer = AVPlayer

extension NSImage {
    /// A picture whose shape is drawn in the view's own color (the waveform).
    static func template(_ data: Data) -> NSImage? {
        let image = NSImage(data: data)
        image?.isTemplate = true
        return image
    }
}

@MainActor
extension AVPlayer {
    /// A player for a source video, or `nil` when AVFoundation can't play it.
    static func source(_ url: URL) async -> AVPlayer? {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true else { return nil }
        return AVPlayer(playerItem: AVPlayerItem(asset: asset))
    }

    var playbackTime: MediaTime? { currentTime().mediaTime }

    /// Reports the time ten times a second until the calling task is canceled.
    func observePlaybackTime(_ report: @MainActor (MediaTime) -> Void) async {
        let (times, continuation) = AsyncStream<CMTime>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) {
            continuation.yield($0)
        }
        defer { removeTimeObserver(token) }
        for await time in times {
            if let mediaTime = time.mediaTime { report(mediaTime) }
        }
    }

    /// Returns whether a seek was needed: not when `time` is already shown or on its way.
    func seek(exactlyTo time: MediaTime, pending: MediaTime?, finished: @escaping @Sendable () -> Void) -> Bool {
        guard let target = PreviewModel.sourceSeekTarget(time, current: currentTime(), pending: pending) else { return false }
        seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in finished() }
        return true
    }
}

extension PreviewModel {
    static func sourceSeekTarget(_ time: MediaTime, current: CMTime, pending: MediaTime?) -> CMTime? {
        guard time != (pending ?? current.mediaTime) else { return nil }
        return Int32(exactly: time.timescale).map { CMTime(value: time.value, timescale: $0) }
            ?? CMTime(seconds: time.seconds, preferredTimescale: 1_000_000_000)
    }

    /// A still as AVPlayer would show it: retagged with `displayColorSpace(video)`. FFmpeg's
    /// pixels already match AVFoundation's decode; only the color space they are read in differed
    /// (ImageIO reads a BT.709 PNG as the ICC BT.709 profile, darker than Core Media's).
    nonisolated static func still(_ data: Data, video: VideoProperties?) -> NSImage? {
        guard let image = cgImage(data, video: video) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    nonisolated static func cgImage(_ data: Data, video: VideoProperties?) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        guard let video, let space = displayColorSpace(video), let retagged = image.copy(colorSpace: space) else { return image }
        return retagged
    }

    /// The color space AVPlayer shows an SDR `video` in: Core Video's, from the stream's tags.
    /// Missing tags are guessed as Core Media does for untagged video (SD: BT.601, else BT.709).
    /// `nil` for HDR or a tag Core Video has no name for; such stills keep ImageIO's reading.
    /// shortcut: an untagged HD source's PNG is still converted with FFmpeg's BT.601 matrix, so
    /// its colors can differ slightly; pass the guessed matrix to FFmpeg if that shows up.
    nonisolated static func displayColorSpace(_ video: VideoProperties) -> CGColorSpace? {
        guard video.dynamicRange == .sdr || video.dynamicRange == .unspecified else { return nil }
        let standardDefinition = max(video.width, video.height) <= 720 && min(video.width, video.height) <= 576
        let pal = standardDefinition && min(video.width, video.height) == 576
        let primaries: CFString? = switch video.colorPrimaries ?? (standardDefinition ? (pal ? "bt470bg" : "smpte170m") : "bt709") {
        case "bt709": kCVImageBufferColorPrimaries_ITU_R_709_2
        case "smpte170m", "smpte240m": kCVImageBufferColorPrimaries_SMPTE_C
        case "bt470bg": kCVImageBufferColorPrimaries_EBU_3213
        case "bt2020": kCVImageBufferColorPrimaries_ITU_R_2020
        case "smpte432": kCVImageBufferColorPrimaries_P3_D65
        default: nil
        }
        // BT.601 and BT.2020 SDR use BT.709's curve; Core Video names only the 709 one for 601.
        let transfer: CFString? = switch video.colorTransfer ?? "bt709" {
        case "bt709", "smpte170m", "bt470bg": kCVImageBufferTransferFunction_ITU_R_709_2
        case "bt2020-10", "bt2020-12": kCVImageBufferTransferFunction_ITU_R_2020
        case "iec61966-2-1": kCVImageBufferTransferFunction_sRGB
        default: nil
        }
        let matrix: CFString? = switch video.colorSpace ?? (standardDefinition ? "smpte170m" : "bt709") {
        case "bt709": kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case "smpte170m", "bt470bg": kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case "bt2020nc": kCVImageBufferYCbCrMatrix_ITU_R_2020
        default: nil
        }
        guard let primaries, let transfer, let matrix else { return nil }
        let attachments: [CFString: CFString] = [kCVImageBufferColorPrimariesKey: primaries,
                                                 kCVImageBufferTransferFunctionKey: transfer,
                                                 kCVImageBufferYCbCrMatrixKey: matrix]
        return CVImageBufferCreateColorSpaceFromAttachments(attachments as CFDictionary)?.takeRetainedValue()
    }

    /// The frame as a PNG carrying the ICC profile of `displayColorSpace(video)`, so other apps
    /// show it as the preview does. Written from the decoded image, which leaves out FFmpeg's cICP
    /// chunk (readers prefer cICP over an ICC profile). Without that color space, a plain copy.
    nonisolated static func writeFrame(_ url: URL, video: VideoProperties?, to destination: URL) throws {
        guard let video, displayColorSpace(video) != nil else {
            try FileManager.default.copyItem(at: url, to: destination)
            return
        }
        guard let image = cgImage(try Data(contentsOf: url), video: video),
              let output = CGImageDestinationCreateWithURL(destination as CFURL, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
    }
}

extension CMTime {
    /// Exact media time at the AVFoundation boundary (section 6.2), `nil` when invalid.
    var mediaTime: MediaTime? {
        guard isNumeric, timescale > 0 else { return nil }
        return MediaTime(value: value, timescale: Int64(timescale))
    }
}
