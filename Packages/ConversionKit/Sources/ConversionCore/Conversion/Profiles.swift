/// A container is not a codec, and an encoder is not a codec (specification section 5.1).
/// Each is a separate stable identifier. Unknown saved IDs decode, then fail validation with a
/// recovery action instead of crashing or silently mapping to something else.
public struct ContainerID: RawRepresentable, Sendable, Hashable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let mp4 = ContainerID(rawValue: "mp4")
    public static let mov = ContainerID(rawValue: "mov")
    public static let webm = ContainerID(rawValue: "webm")
    public static let matroska = ContainerID(rawValue: "matroska")
    /// Animated GIF (D35): picture only.
    public static let gif = ContainerID(rawValue: "gif")
    /// Audio-only formats (D36): no picture.
    public static let m4a = ContainerID(rawValue: "m4a")
    public static let mp3 = ContainerID(rawValue: "mp3")
    public static let flac = ContainerID(rawValue: "flac")

    /// Apple players require the `hvc1` sample entry for HEVC in MP4 and MOV.
    public var tagsHEVCAsHVC1: Bool { self == .mp4 || self == .mov }
}

/// Codec identifiers use FFprobe's `codec_name`, so verification compares them directly.
public struct CodecID: RawRepresentable, Sendable, Hashable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let h264 = CodecID(rawValue: "h264")
    public static let hevc = CodecID(rawValue: "hevc")
    public static let vp8 = CodecID(rawValue: "vp8")
    public static let vp9 = CodecID(rawValue: "vp9")
    public static let av1 = CodecID(rawValue: "av1")
    public static let prores = CodecID(rawValue: "prores")
    public static let gif = CodecID(rawValue: "gif")
    public static let aac = CodecID(rawValue: "aac")
    public static let opus = CodecID(rawValue: "opus")
    public static let vorbis = CodecID(rawValue: "vorbis")
    public static let flac = CodecID(rawValue: "flac")
    public static let mp3 = CodecID(rawValue: "mp3")
    public static let pcmS16LE = CodecID(rawValue: "pcm_s16le")
    public static let pcmS24LE = CodecID(rawValue: "pcm_s24le")

    public var displayName: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .vp8: "VP8"
        case .vp9: "VP9"
        case .av1: "AV1"
        case .prores: "ProRes"
        case .gif: "GIF"
        case .aac: "AAC"
        case .opus: "Opus"
        case .vorbis: "Vorbis"
        case .flac: "FLAC"
        case .mp3: "MP3"
        case .pcmS16LE: "PCM 16-bit"
        case .pcmS24LE: "PCM 24-bit"
        default: rawValue.uppercased()
        }
    }

    /// FFmpeg's encoder name for a subtitle codec (SubRip's encoder is `srt`).
    public var subtitleEncoderName: String { rawValue == "subrip" ? "srt" : rawValue }
}

public struct EncoderID: RawRepresentable, Sendable, Hashable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let libx264 = EncoderID(rawValue: "libx264")
    public static let libx265 = EncoderID(rawValue: "libx265")
    public static let libvpx = EncoderID(rawValue: "libvpx")
    public static let libvpxVP9 = EncoderID(rawValue: "libvpx-vp9")
    public static let libsvtav1 = EncoderID(rawValue: "libsvtav1")
    public static let proresKS = EncoderID(rawValue: "prores_ks")
    /// FFmpeg's native GIF encoder (D35).
    public static let gif = EncoderID(rawValue: "gif")
    /// Apple VideoToolbox hardware encoders (M7): bitrate only, smoke-tested before use.
    public static let h264VideoToolbox = EncoderID(rawValue: "h264_videotoolbox")
    public static let hevcVideoToolbox = EncoderID(rawValue: "hevc_videotoolbox")
    /// VAAPI hardware encoders on Linux (L8): bitrate only, smoke-tested before use.
    public static let h264VAAPI = EncoderID(rawValue: "h264_vaapi")
    public static let hevcVAAPI = EncoderID(rawValue: "hevc_vaapi")
    /// Stream copy (M7): the source stream is kept as it is, without re-encoding.
    public static let copy = EncoderID(rawValue: "copy")
    public static let aac = EncoderID(rawValue: "aac")
    public static let libopus = EncoderID(rawValue: "libopus")
    public static let libvorbis = EncoderID(rawValue: "libvorbis")
    public static let flac = EncoderID(rawValue: "flac")
    public static let libmp3lame = EncoderID(rawValue: "libmp3lame")
    public static let pcmS16LE = EncoderID(rawValue: "pcm_s16le")
    public static let pcmS24LE = EncoderID(rawValue: "pcm_s24le")
}

public struct PresetID: RawRepresentable, Sendable, Hashable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let generalMP4 = PresetID(rawValue: "general-mp4")
    public static let smallerHEVC = PresetID(rawValue: "smaller-hevc")
    public static let webm = PresetID(rawValue: "webm")
    public static let av1 = PresetID(rawValue: "av1")
    public static let editingMOV = PresetID(rawValue: "editing-mov")
    public static let fastMP4 = PresetID(rawValue: "fast-mp4")
    public static let gif = PresetID(rawValue: "gif")
    public static let audioM4A = PresetID(rawValue: "audio-m4a")
    public static let audioMP3 = PresetID(rawValue: "audio-mp3")
}

/// Rate control as distinct tagged cases (specification section 5.4). Payload meaning belongs
/// to the encoder profile; there is no global quality scale.
public enum RateControl: Sendable, Hashable, Codable {
    case quality(Double)
    case averageBitrate(bitsPerSecond: Int)
    case targetSize(bytes: Int64)
    case copy

    public enum Mode: String, Sendable, Hashable, CaseIterable {
        case quality, averageBitrate, targetSize
    }

    public var mode: Mode? {
        switch self {
        case .quality: .quality
        case .averageBitrate: .averageBitrate
        case .targetSize: .targetSize
        case .copy: nil
        }
    }
}

public struct ContainerProfile: Sendable, Hashable, Codable, Identifiable {
    public var id: ContainerID
    public var displayName: String
    /// Explicit FFmpeg muxer, never inferred from the file extension.
    public var muxer: String
    public var fileExtension: String
    /// Name FFprobe reports for this muxer's output (part of its comma-separated list).
    public var probeFormatName: String
    /// Move the index to the front after writing (MP4/MOV).
    public var fastStart: Bool
    /// Curated allowlists (specification section 5.2), in preference order.
    public var videoEncoders: [EncoderID]
    public var audioEncoders: [EncoderID]

    /// An audio-only format (D36): the picture is left out.
    public var audioOnly: Bool { videoEncoders.isEmpty }
}

/// What a quality number means for one encoder.
public struct QualityScale: Sendable, Hashable {
    public var range: ClosedRange<Double>
    public var step: Double
    /// CRF: lower numbers mean higher quality and larger files.
    public var lowerIsBetter: Bool
    /// "CRF", or "Profile" for ProRes.
    public var name: String
    /// Optional names for specific values (ProRes profiles).
    public var valueNames: [Double: String]

    public func describe(_ value: Double) -> String {
        if let named = valueNames[value] { return named }
        return "\(name) \(value.compactText)"
    }
}

public struct EncoderSpeed: Sendable, Hashable {
    /// Token passed to the encoder (`medium`, `4`, `8`).
    public var value: String
    public var label: String
}

/// A curated video encoder (specification section 5.2). Only these produce arguments.
public struct VideoEncoderProfile: Sendable, Hashable, Identifiable {
    public enum Family: Sendable, Hashable {
        case x264, x265, vp8, vp9, svtAV1, proRes, videoToolboxH264, videoToolboxHEVC, vaapiH264, vaapiHEVC, gif
    }

    public var encoder: EncoderID
    public var codec: CodecID
    public var displayName: String
    public var family: Family
    public var quality: QualityScale?
    public var defaultQuality: Double?
    public var supportsAverageBitrate: Bool
    public var bitrateRange: ClosedRange<Int>
    public var defaultBitrate: Int
    public var speeds: [EncoderSpeed]
    public var defaultSpeed: String
    public var pixelFormat: String
    /// 10-bit format that keeps an HDR source HDR (D51); `nil` when players don't support HDR in this codec.
    public var hdrPixelFormat: String? = nil
    /// Output width/height must be multiples of these (4:2:0 → 2×2; 4:2:2 → 2×1).
    public var widthAlignment: Int
    public var heightAlignment: Int
    /// Target size through two passes (section 5.4: libx264 and libvpx-vp9 only, initially).
    public var supportsTwoPass = false
    /// Share of a target size held back for overhead and rate-control overshoot, calibrated by
    /// the M7 size fixtures (x264 two-pass landed at 92% of target with 3%; libvpx-vp9 at 101%
    /// with 3%, so it holds back 8%).
    public var targetSizeReserve = TargetSizeBudget.reserveFraction
    /// A hardware encoder: usable only after a runtime smoke test passes on this Mac.
    public var isHardware = false
    /// The software encoder offered for an explicit retry when hardware encoding fails.
    public var softwareEquivalent: EncoderID?

    public var id: EncoderID { encoder }

    public var rateModes: [RateControl.Mode] {
        (quality == nil ? [] : [.quality]) + (supportsAverageBitrate ? [.averageBitrate] : []) + (supportsTwoPass ? [.targetSize] : [])
    }

    public var defaultRateControl: RateControl {
        if let defaultQuality { return .quality(defaultQuality) }
        return .averageBitrate(bitsPerSecond: defaultBitrate)
    }

    public func supports(_ rateControl: RateControl) -> Bool {
        switch rateControl {
        case .quality(let value):
            guard let quality else { return false }
            return quality.range.contains(value) && (value - quality.range.lowerBound).truncatingRemainder(dividingBy: quality.step) == 0
        case .averageBitrate(let bitsPerSecond):
            return supportsAverageBitrate && bitrateRange.contains(bitsPerSecond)
        case .targetSize(let bytes):
            return supportsTwoPass && bytes > 0
        case .copy:
            return false // Copy is not an encoder setting; the planner handles it (section 5.4).
        }
    }

    private var usesVAAPI: Bool { family == .vaapiH264 || family == .vaapiHEVC }

    /// Options before the inputs that open the graphics card.
    /// shortcut: uses the first graphics card (the kernel numbers it 128), add a choice if a computer has two.
    public var deviceArguments: [String] { usesVAAPI ? ["-vaapi_device", "/dev/dri/renderD128"] : [] }

    /// The last filter before the encoder, when it reads frames from the graphics card.
    public func uploadFilter(hdr: Bool) -> VideoFilter? { usesVAAPI ? .uploadToGPU(format: hdr ? "p010" : "nv12") : nil }

    /// Encoder arguments for the planned settings; `nil` for an unsupported combination.
    /// A target size needs the budgeted video bitrate (`budget`).
    public func arguments(rateControl: RateControl, speed: String, container: ContainerID, budget: SizeBudget? = nil, hdr: PlannedHDR? = nil) -> [String]? {
        guard supports(rateControl), speeds.contains(where: { $0.value == speed }) else { return nil }
        var arguments = ["-c:v", encoder.rawValue]
        switch family {
        case .x264:
            arguments += ["-preset", speed]
        case .x265:
            arguments += ["-preset", speed, "-x265-params", "log-level=error"]
            // Apple players require the hvc1 sample entry for HEVC in MP4/MOV.
            if container.tagsHEVCAsHVC1 { arguments += ["-tag:v", "hvc1"] }
        case .vp8, .vp9:
            arguments += ["-deadline", "good", "-cpu-used", speed]
            if family == .vp9 { arguments += ["-row-mt", "1"] }
        case .svtAV1:
            arguments += ["-preset", speed]
        case .proRes, .gif:
            break
        case .videoToolboxH264, .videoToolboxHEVC:
            // Hardware only: never let VideoToolbox fall back to a software path silently.
            arguments += ["-allow_sw", "0", "-profile:v", family == .videoToolboxH264 ? "high" : hdr == nil ? "main" : "main10"]
            if family == .videoToolboxHEVC, container.tagsHEVCAsHVC1 { arguments += ["-tag:v", "hvc1"] }
        case .vaapiH264, .vaapiHEVC:
            arguments += ["-rc_mode", "VBR", "-profile:v", family == .vaapiH264 ? "high" : hdr == nil ? "main" : "main10"]
            // The card writes its own stream headers. Without this, MP4 keeps the ones FFmpeg
            // predicted, and every player decodes HEVC into garbage (seen with Mesa 26.3 on a RX 7800 XT).
            arguments += ["-bsf:v", "extract_extradata"]
            if family == .vaapiHEVC, container.tagsHEVCAsHVC1 { arguments += ["-tag:v", "hvc1"] }
        }
        switch rateControl {
        case .quality(let value) where family == .proRes:
            arguments += ["-profile:v", value.compactText]
        case .quality where family == .gif:
            break // The color count is the palette step's (`VideoFilter.palette`).
        case .quality(let value):
            arguments += ["-crf", value.compactText]
            // libvpx-vp9 constant quality needs an explicit zero bitrate ceiling.
            if family == .vp9 { arguments += ["-b:v", "0"] }
        case .averageBitrate(let bitsPerSecond):
            arguments += ["-b:v", String(bitsPerSecond)]
        case .targetSize:
            // Two-pass average bitrate from the budget; the passes themselves are added per run.
            guard let budget, bitrateRange.contains(budget.videoBitsPerSecond) else { return nil }
            arguments += ["-b:v", String(budget.videoBitsPerSecond)]
        case .copy:
            return nil
        }
        // The upload sets the pixel format; the frames stay on the graphics card after it.
        if usesVAAPI { return hdr == nil || hdrPixelFormat != nil ? arguments : nil }
        guard let hdr else { return arguments + ["-pix_fmt", pixelFormat] }
        guard let hdrPixelFormat else { return nil }
        // Color tags and mastering metadata travel with the frames. These two encoders would also try to
        // re-create Dolby Vision, which edits and re-encoding make inaccurate.
        if hdr.dolbyVisionProfile != nil, family == .x265 || family == .svtAV1 { arguments += ["-dolbyvision", "0"] }
        return arguments + ["-pix_fmt", hdrPixelFormat]
    }
}

public struct AudioEncoderProfile: Sendable, Hashable, Identifiable {
    public var encoder: EncoderID
    public var codec: CodecID
    public var displayName: String
    /// `nil` for lossless or uncompressed audio (no bitrate choice).
    public var bitrates: ClosedRange<Int>?
    public var defaultBitrate: Int?
    public var maximumChannels: Int
    /// Required output sample rate (libopus supports only a few rates).
    public var sampleRate: Int?

    public var id: EncoderID { encoder }

    func arguments(bitrate: Int?, channels: Int) -> [String]? {
        guard (1...maximumChannels).contains(channels) else { return nil }
        var arguments = ["-c:a", encoder.rawValue]
        switch (bitrates, bitrate) {
        case (let range?, let value?) where range.contains(value):
            arguments += ["-b:a", String(value)]
        case (nil, nil):
            break
        default:
            return nil
        }
        arguments += ["-ac", String(channels)]
        if let sampleRate { arguments += ["-ar", String(sampleRate)] }
        return arguments
    }
}

public enum ProfileRegistry {
    public static let containerOrder: [ContainerID] = [.mp4, .mov, .webm, .matroska, .gif, .m4a, .mp3, .flac]

    #if os(Linux)
    private static let vaapi: [EncoderID] = [.h264VAAPI, .hevcVAAPI]
    #else
    private static let vaapi: [EncoderID] = []
    #endif

    public static let containers: [ContainerID: ContainerProfile] = [
        .mp4: ContainerProfile(id: .mp4, displayName: "MP4", muxer: "mp4", fileExtension: "mp4", probeFormatName: "mp4", fastStart: true,
                               videoEncoders: [.libx264, .libx265, .h264VideoToolbox, .hevcVideoToolbox] + vaapi + [.libsvtav1], audioEncoders: [.aac]),
        .mov: ContainerProfile(id: .mov, displayName: "MOV", muxer: "mov", fileExtension: "mov", probeFormatName: "mov", fastStart: true,
                               videoEncoders: [.libx264, .libx265, .h264VideoToolbox, .hevcVideoToolbox] + vaapi + [.proresKS],
                               audioEncoders: [.aac, .pcmS16LE, .pcmS24LE]),
        .webm: ContainerProfile(id: .webm, displayName: "WebM", muxer: "webm", fileExtension: "webm", probeFormatName: "webm", fastStart: false,
                                videoEncoders: [.libvpxVP9, .libsvtav1, .libvpx], audioEncoders: [.libopus, .libvorbis]),
        .matroska: ContainerProfile(id: .matroska, displayName: "MKV", muxer: "matroska", fileExtension: "mkv", probeFormatName: "matroska", fastStart: false,
                                    videoEncoders: [.libx264, .libx265] + vaapi + [.libvpxVP9, .libsvtav1, .libvpx],
                                    audioEncoders: [.aac, .libopus, .libvorbis, .flac]),
        // No sound: the planner leaves the audio out (D35).
        .gif: ContainerProfile(id: .gif, displayName: "GIF", muxer: "gif", fileExtension: "gif", probeFormatName: "gif", fastStart: false,
                               videoEncoders: [.gif], audioEncoders: []),
        // No picture: the planner leaves the video out (D36). `ipod` is FFmpeg's M4A muxer.
        .m4a: ContainerProfile(id: .m4a, displayName: "M4A", muxer: "ipod", fileExtension: "m4a", probeFormatName: "m4a", fastStart: true,
                               videoEncoders: [], audioEncoders: [.aac]),
        .mp3: ContainerProfile(id: .mp3, displayName: "MP3", muxer: "mp3", fileExtension: "mp3", probeFormatName: "mp3", fastStart: false,
                               videoEncoders: [], audioEncoders: [.libmp3lame]),
        .flac: ContainerProfile(id: .flac, displayName: "FLAC", muxer: "flac", fileExtension: "flac", probeFormatName: "flac", fastStart: false,
                                videoEncoders: [], audioEncoders: [.flac]),
    ]

    static let x26xSpeeds = ["ultrafast", "superfast", "veryfast", "faster", "fast", "medium", "slow", "slower", "veryslow"]
        .map { EncoderSpeed(value: $0, label: $0.prefix(1).uppercased() + $0.dropFirst()) }

    static let crf51 = QualityScale(range: 0...51, step: 1, lowerIsBetter: true, name: "CRF", valueNames: [:])
    static let crf63 = QualityScale(range: 0...63, step: 1, lowerIsBetter: true, name: "CRF", valueNames: [:])

    public static let videoEncoders: [EncoderID: VideoEncoderProfile] = [
        .libx264: VideoEncoderProfile(
            encoder: .libx264, codec: .h264, displayName: "H.264 (x264)", family: .x264,
            quality: crf51, defaultQuality: 23, supportsAverageBitrate: true, bitrateRange: 100_000...200_000_000, defaultBitrate: 5_000_000,
            speeds: x26xSpeeds, defaultSpeed: "medium", pixelFormat: "yuv420p", widthAlignment: 2, heightAlignment: 2,
            supportsTwoPass: true
        ),
        .libx265: VideoEncoderProfile(
            encoder: .libx265, codec: .hevc, displayName: "HEVC (x265)", family: .x265,
            quality: crf51, defaultQuality: 26, supportsAverageBitrate: true, bitrateRange: 100_000...200_000_000, defaultBitrate: 3_000_000,
            speeds: x26xSpeeds, defaultSpeed: "medium", pixelFormat: "yuv420p", hdrPixelFormat: "yuv420p10le", widthAlignment: 2, heightAlignment: 2
        ),
        .libvpxVP9: VideoEncoderProfile(
            encoder: .libvpxVP9, codec: .vp9, displayName: "VP9 (libvpx)", family: .vp9,
            quality: crf63, defaultQuality: 32, supportsAverageBitrate: true, bitrateRange: 100_000...200_000_000, defaultBitrate: 3_000_000,
            speeds: (0...5).map { EncoderSpeed(value: String($0), label: ["Slowest", "Slower", "Slow", "Balanced", "Fast", "Fastest"][$0]) },
            defaultSpeed: "4", pixelFormat: "yuv420p", hdrPixelFormat: "yuv420p10le", widthAlignment: 2, heightAlignment: 2,
            supportsTwoPass: true, targetSizeReserve: 0.08
        ),
        .libvpx: VideoEncoderProfile(
            encoder: .libvpx, codec: .vp8, displayName: "VP8 (libvpx)", family: .vp8,
            quality: nil, defaultQuality: nil, supportsAverageBitrate: true, bitrateRange: 100_000...100_000_000, defaultBitrate: 2_000_000,
            speeds: (0...5).map { EncoderSpeed(value: String($0), label: ["Slowest", "Slower", "Slow", "Balanced", "Fast", "Fastest"][$0]) },
            defaultSpeed: "4", pixelFormat: "yuv420p", widthAlignment: 2, heightAlignment: 2
        ),
        .libsvtav1: VideoEncoderProfile(
            encoder: .libsvtav1, codec: .av1, displayName: "AV1 (SVT-AV1)", family: .svtAV1,
            quality: QualityScale(range: 1...63, step: 1, lowerIsBetter: true, name: "CRF", valueNames: [:]), defaultQuality: 32,
            supportsAverageBitrate: false, bitrateRange: 100_000...200_000_000, defaultBitrate: 2_000_000,
            speeds: (2...12).map { EncoderSpeed(value: String($0), label: "Preset \($0)\($0 <= 4 ? " (slow)" : $0 >= 10 ? " (fast)" : "")") },
            defaultSpeed: "8", pixelFormat: "yuv420p", hdrPixelFormat: "yuv420p10le", widthAlignment: 2, heightAlignment: 2
        ),
        .proresKS: VideoEncoderProfile(
            encoder: .proresKS, codec: .prores, displayName: "ProRes (prores_ks)", family: .proRes,
            quality: QualityScale(range: 0...3, step: 1, lowerIsBetter: false, name: "Profile",
                                  valueNames: [0: "ProRes 422 Proxy", 1: "ProRes 422 LT", 2: "ProRes 422", 3: "ProRes 422 HQ"]),
            defaultQuality: 2, supportsAverageBitrate: false, bitrateRange: 1...1, defaultBitrate: 1,
            speeds: [EncoderSpeed(value: "default", label: "Default")], defaultSpeed: "default",
            // No alpha profiles in v1 (section 5.2); 10-bit 4:2:2 does not restore lost source detail.
            pixelFormat: "yuv422p10le", hdrPixelFormat: "yuv422p10le", widthAlignment: 2, heightAlignment: 1
        ),
        // Bitrate only: VideoToolbox has no CRF, so the quality slider is never reused (section 5.3).
        .h264VideoToolbox: VideoEncoderProfile(
            encoder: .h264VideoToolbox, codec: .h264, displayName: "H.264 (Apple hardware)", family: .videoToolboxH264,
            quality: nil, defaultQuality: nil, supportsAverageBitrate: true, bitrateRange: 500_000...100_000_000, defaultBitrate: 8_000_000,
            speeds: [EncoderSpeed(value: "default", label: "Default")], defaultSpeed: "default",
            pixelFormat: "yuv420p", widthAlignment: 2, heightAlignment: 2,
            isHardware: true, softwareEquivalent: .libx264
        ),
        .hevcVideoToolbox: VideoEncoderProfile(
            encoder: .hevcVideoToolbox, codec: .hevc, displayName: "HEVC (Apple hardware)", family: .videoToolboxHEVC,
            quality: nil, defaultQuality: nil, supportsAverageBitrate: true, bitrateRange: 500_000...100_000_000, defaultBitrate: 5_000_000,
            speeds: [EncoderSpeed(value: "default", label: "Default")], defaultSpeed: "default",
            pixelFormat: "yuv420p", hdrPixelFormat: "p010le", widthAlignment: 2, heightAlignment: 2,
            isHardware: true, softwareEquivalent: .libx265
        ),
        // Bitrate only: VAAPI's constant quality is not CRF. HEVC names p010le so planning expects 10-bit output.
        .h264VAAPI: VideoEncoderProfile(
            encoder: .h264VAAPI, codec: .h264, displayName: "H.264 (graphics card)", family: .vaapiH264,
            quality: nil, defaultQuality: nil, supportsAverageBitrate: true, bitrateRange: 500_000...100_000_000, defaultBitrate: 8_000_000,
            speeds: [EncoderSpeed(value: "default", label: "Default")], defaultSpeed: "default",
            pixelFormat: "yuv420p", widthAlignment: 2, heightAlignment: 2,
            isHardware: true, softwareEquivalent: .libx264
        ),
        .hevcVAAPI: VideoEncoderProfile(
            encoder: .hevcVAAPI, codec: .hevc, displayName: "HEVC (graphics card)", family: .vaapiHEVC,
            quality: nil, defaultQuality: nil, supportsAverageBitrate: true, bitrateRange: 500_000...100_000_000, defaultBitrate: 5_000_000,
            speeds: [EncoderSpeed(value: "default", label: "Default")], defaultSpeed: "default",
            pixelFormat: "yuv420p", hdrPixelFormat: "p010le", widthAlignment: 2, heightAlignment: 2,
            isHardware: true, softwareEquivalent: .libx265
        ),
        // The quality number is the palette's color count (D35).
        .gif: VideoEncoderProfile(
            encoder: .gif, codec: .gif, displayName: "GIF", family: .gif,
            quality: QualityScale(range: 32...256, step: 32, lowerIsBetter: false, name: "Colors", valueNames: [:]), defaultQuality: 256,
            supportsAverageBitrate: false, bitrateRange: 1...1, defaultBitrate: 1,
            speeds: [EncoderSpeed(value: "default", label: "Default")], defaultSpeed: "default",
            pixelFormat: "pal8", widthAlignment: 1, heightAlignment: 1
        ),
    ]

    public static let audioEncoders: [EncoderID: AudioEncoderProfile] = [
        .aac: AudioEncoderProfile(encoder: .aac, codec: .aac, displayName: "AAC", bitrates: 32_000...512_000, defaultBitrate: 160_000,
                                  maximumChannels: 2, sampleRate: nil),
        .libopus: AudioEncoderProfile(encoder: .libopus, codec: .opus, displayName: "Opus", bitrates: 16_000...510_000, defaultBitrate: 96_000,
                                      maximumChannels: 2, sampleRate: 48_000),
        .libvorbis: AudioEncoderProfile(encoder: .libvorbis, codec: .vorbis, displayName: "Vorbis", bitrates: 64_000...500_000, defaultBitrate: 128_000,
                                        maximumChannels: 2, sampleRate: nil),
        .libmp3lame: AudioEncoderProfile(encoder: .libmp3lame, codec: .mp3, displayName: "MP3 (LAME)", bitrates: 32_000...320_000,
                                         defaultBitrate: 192_000, maximumChannels: 2, sampleRate: nil),
        .flac: AudioEncoderProfile(encoder: .flac, codec: .flac, displayName: "FLAC", bitrates: nil, defaultBitrate: nil,
                                   maximumChannels: 2, sampleRate: nil),
        .pcmS16LE: AudioEncoderProfile(encoder: .pcmS16LE, codec: .pcmS16LE, displayName: "PCM 16-bit", bitrates: nil, defaultBitrate: nil,
                                       maximumChannels: 2, sampleRate: nil),
        .pcmS24LE: AudioEncoderProfile(encoder: .pcmS24LE, codec: .pcmS24LE, displayName: "PCM 24-bit", bitrates: nil, defaultBitrate: nil,
                                       maximumChannels: 2, sampleRate: nil),
    ]

    public static var orderedContainers: [ContainerProfile] { containerOrder.compactMap { containers[$0] } }

    /// Every audio encoder in display order, including those a container can't hold (D21: the
    /// inspector lists those disabled, with the reason).
    public static let audioEncoderOrder: [EncoderID] = [.aac, .libopus, .libvorbis, .libmp3lame, .flac, .pcmS16LE, .pcmS24LE]
}

/// A named starting point; presets describe outcomes, profiles own codec details (section 5.3).
public struct Preset: Sendable, Hashable, Codable, Identifiable {
    /// Also a draft's encoding settings (`ConversionDraft.VideoEncoding`); the JSON is the same in both.
    public struct Video: Sendable, Hashable, Codable {
        public var encoder: EncoderID
        public var rateControl: RateControl
        public var speed: String
    }

    public struct Audio: Sendable, Hashable, Codable {
        public var encoder: EncoderID
        public var bitrate: Int?
        public var channels: AudioChannels
    }

    public var id: PresetID
    public var name: String
    public var summary: String
    public var container: ContainerID
    public var video: Video
    public var audio: Audio

    public init(id: PresetID, name: String, summary: String, container: ContainerID, video: Video, audio: Audio) {
        self.id = id
        self.name = name
        self.summary = summary
        self.container = container
        self.video = video
        self.audio = audio
    }

    /// A person's own preset from a draft's format and encoding settings (M6). Streams,
    /// destination, title, and edits belong to the source and are not part of a preset.
    public static func custom(id: PresetID, name: String, from settings: ConversionDraft.Settings) -> Preset {
        let container = ProfileRegistry.containers[settings.container]
        let summary = [container?.displayName,
                       container?.audioOnly == true ? nil : ProfileRegistry.videoEncoders[settings.video.encoder]?.codec.displayName,
                       ProfileRegistry.audioEncoders[settings.audioEncoding.encoder]?.codec.displayName]
            .compactMap { $0 }.joined(separator: " · ")
        return Preset(id: id, name: name, summary: summary, container: settings.container, video: settings.video, audio: settings.audioEncoding)
    }

    public var isBuiltIn: Bool { PresetRegistry.preset(id) != nil }
}

public enum PresetRegistry {
    public static let generalMP4 = Preset(
        id: .generalMP4, name: "General MP4",
        summary: "Plays almost everywhere. Good quality at a moderate file size.",
        container: .mp4,
        video: Preset.Video(encoder: .libx264, rateControl: .quality(23), speed: "medium"),
        audio: Preset.Audio(encoder: .aac, bitrate: 160_000, channels: .original)
    )

    public static let smallerHEVC = Preset(
        id: .smallerHEVC, name: "Smaller HEVC",
        summary: "Smaller files at similar quality. Encoding is slower, and some older devices can't play HEVC.",
        container: .mp4,
        video: Preset.Video(encoder: .libx265, rateControl: .quality(26), speed: "medium"),
        audio: Preset.Audio(encoder: .aac, bitrate: 160_000, channels: .original)
    )

    public static let webm = Preset(
        id: .webm, name: "WebM",
        summary: "For the web: plays in modern browsers. VP9 video with Opus audio.",
        container: .webm,
        video: Preset.Video(encoder: .libvpxVP9, rateControl: .quality(32), speed: "4"),
        audio: Preset.Audio(encoder: .libopus, bitrate: 96_000, channels: .original)
    )

    public static let av1 = Preset(
        id: .av1, name: "AV1",
        summary: "Very small files. Encoding is slow, and not every device can play AV1.",
        container: .matroska,
        video: Preset.Video(encoder: .libsvtav1, rateControl: .quality(32), speed: "8"),
        audio: Preset.Audio(encoder: .libopus, bitrate: 128_000, channels: .original)
    )

    public static let editingMOV = Preset(
        id: .editingMOV, name: "Editing MOV",
        summary: "Large ProRes files for editing apps, not for sharing. Does not restore detail the source lacks.",
        container: .mov,
        video: Preset.Video(encoder: .proresKS, rateControl: .quality(2), speed: "default"),
        audio: Preset.Audio(encoder: .pcmS16LE, bitrate: nil, channels: .original)
    )

    /// Apple hardware H.264 at a documented bitrate: 8 Mb/s, which keeps 1080p30 sources close to
    /// General MP4's look while encoding several times faster. Offered only after the smoke test.
    public static let fastMP4 = Preset(
        id: .fastMP4, name: "Fast MP4",
        summary: "Much faster encoding with this \(PlatformText.computer)'s video hardware. Files are usually larger than General MP4.",
        container: .mp4,
        video: Preset.Video(encoder: .h264VideoToolbox, rateControl: .averageBitrate(bitsPerSecond: 8_000_000), speed: "default"),
        audio: Preset.Audio(encoder: .aac, bitrate: 160_000, channels: .original)
    )

    /// For chats: no sound. Pair it with a frame rate of 12–15 fps and a width of 480 or less in
    /// Edits to keep the file small (D35).
    public static let gif = Preset(
        id: .gif, name: "GIF",
        summary: "A silent, looping animation for chats and web pages. Files grow quickly: keep it short and small.",
        container: .gif,
        video: Preset.Video(encoder: .gif, rateControl: .quality(256), speed: "default"),
        audio: Preset.Audio(encoder: .aac, bitrate: 160_000, channels: .original)
    )

    /// The sound only (D36). The video settings are placeholders kept for a later format change.
    public static let audioM4A = Preset(
        id: .audioM4A, name: "Audio (M4A)",
        summary: "Only the sound, as AAC. Plays in Music, on iPhone, and almost everywhere else.",
        container: .m4a,
        video: Preset.Video(encoder: .libx264, rateControl: .quality(23), speed: "medium"),
        audio: Preset.Audio(encoder: .aac, bitrate: 192_000, channels: .original)
    )

    public static let audioMP3 = Preset(
        id: .audioMP3, name: "Audio (MP3)",
        summary: "Only the sound, as MP3, for older players and devices.",
        container: .mp3,
        video: Preset.Video(encoder: .libx264, rateControl: .quality(23), speed: "medium"),
        audio: Preset.Audio(encoder: .libmp3lame, bitrate: 192_000, channels: .original)
    )

    public static let builtIn: [Preset] = [generalMP4, fastMP4, smallerHEVC, webm, av1, editingMOV, gif, audioM4A, audioMP3]

    public static func preset(_ id: PresetID) -> Preset? { builtIn.first { $0.id == id } }

    /// Whether this FFmpeg can use the preset; never silently substitutes another codec (section 5.3).
    public static func unavailableReason(_ preset: Preset, capabilities: CapabilitySet?,
                                         hardware: [EncoderID: HardwareStatus] = [:]) -> String? {
        if preset.video.encoder.isHardware {
            switch hardware[preset.video.encoder] ?? .unchecked {
            case .usable: break
            case .unchecked: return "Checking whether this \(PlatformText.computer)'s video hardware can be used…"
            case .unusable(let reason): return reason
            }
        }
        guard let capabilities else { return nil }
        var missing: [String] = []
        if ProfileRegistry.containers[preset.container]?.audioOnly != true, !capabilities.listsEncoder(preset.video.encoder.rawValue) {
            missing.append(preset.video.encoder.rawValue)
        }
        if ProfileRegistry.containers[preset.container]?.audioEncoders.isEmpty == false, !capabilities.listsEncoder(preset.audio.encoder.rawValue) {
            missing.append(preset.audio.encoder.rawValue)
        }
        if let muxer = ProfileRegistry.containers[preset.container]?.muxer, !capabilities.listsMuxer(muxer) { missing.append("\(muxer) muxer") }
        return missing.isEmpty ? nil : "This FFmpeg installation does not include \(missing.joined(separator: " and "))."
    }
}

extension EncoderID {
    /// A VideoToolbox (hardware) video encoder, which is offered only after its smoke test.
    public var isHardware: Bool { ProfileRegistry.videoEncoders[self]?.isHardware == true }
}
