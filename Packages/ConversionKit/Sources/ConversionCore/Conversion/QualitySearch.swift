/// "Smallest that looks the same" (D55): encodes short samples of the real plan, scores each
/// against the same pictures stored losslessly with VMAF, and looks for the highest CRF that
/// still passes. The score is an estimate of how people see it, not a guarantee.
public struct QualitySearch: Sendable, Hashable {
    /// VMAF at or above which most viewers can't tell the copy from the original.
    public static let targetScore = 95.0
    /// Pictures per sample are kept short: the lossless reference of a 4K sample is about 1 GB.
    public static let sampleSeconds: Int64 = 2

    private var low: Int
    private var high: Int
    /// The highest CRF that passed.
    public private(set) var best: Int?

    /// `nil` for encoders without a CRF scale.
    public init?(encoder: EncoderID) {
        guard let range = Self.range(for: encoder) else { return nil }
        low = range.lowerBound
        high = range.upperBound
    }

    /// Useful CRF values: below, files grow without a visible gain; above, damage is plain.
    static func range(for encoder: EncoderID) -> ClosedRange<Int>? {
        switch encoder {
        case .libx264: 16...32
        case .libx265: 16...34
        case .libvpxVP9: 18...48
        case .libsvtav1: 18...50
        default: nil
        }
    }

    /// The next CRF to try, or `nil` when the search is finished.
    public var next: Int? { low <= high ? (low + high) / 2 : nil }

    public mutating func record(_ crf: Int, score: Double) {
        if score >= Self.targetScore {
            best = max(best ?? crf, crf)
            low = crf + 1
        } else {
            high = crf - 1
        }
    }

    /// Why this plan can't be searched, or `nil`.
    public static func blockedReason(_ plan: ConversionPlan, capabilities: CapabilitySet?) -> String? {
        guard let video = plan.video, !video.isCopy else { return "The video is kept as it is, so there is no quality to choose." }
        guard range(for: video.encoder) != nil else {
            return "This codec has no fine quality setting. Choose H.264 (x264), HEVC (x265), VP9, or AV1."
        }
        if video.hdr != nil { return "The quality score (VMAF) is made for SDR, so it would be wrong for HDR. Set the quality yourself." }
        if capabilities?.listsFilter("libvmaf") == false { return "This FFmpeg was built without VMAF (libvmaf), which scores the quality." }
        guard plan.expected.duration?.isPositive == true else { return "The video's length is unknown." }
        return nil
    }

    public static func windows(for plan: ConversionPlan) -> [TimeRange] {
        guard let duration = plan.expected.duration else { return [] }
        return SizeEstimate.windows(duration: duration, fromStart: plan.timeline != nil, sampleSeconds: sampleSeconds)
    }

    /// Scores `encodedPath` against the lossless `referencePath`. Pictures are paired by number:
    /// containers round timestamps differently.
    public static func compare(encodedPath: String, referencePath: String, video: PlannedVideo) -> [String] {
        // shortcut: smaller pictures are scored as if seen at 1080p size, a little stricter than needed.
        let model = max(video.width, video.height) > 2560 ? "model=version=vmaf_4k_v0.6.1:" : ""
        let graph = "[0:v]settb=AVTB,setpts=N,format=yuv420p[encoded];[1:v]settb=AVTB,setpts=N,format=yuv420p[reference];"
            + "[encoded][reference]libvmaf=\(model)n_threads=4[scored]"
        return ["-hide_banner", "-nostdin", "-nostats", "-v", "info"] + FFmpegArguments.fileInput(encodedPath)
            + FFmpegArguments.fileInput(referencePath)
            + ["-filter_complex", graph, "-map", "[scored]", "-fps_mode", "passthrough", "-f", "null", "-"]
    }

    /// The score libvmaf logs ("VMAF score: 95.123456").
    public static func score(log: String) -> Double? {
        guard let line = log.split(whereSeparator: \.isNewline).last(where: { $0.contains("VMAF score:") }),
              let text = line.split(separator: ":").last else { return nil }
        return Double(String(text).trimmingSpaces())
    }
}

extension ConversionPlan {
    /// This plan at another CRF.
    public func atQuality(_ crf: Int) -> ConversionPlan? {
        guard var video else { return nil }
        video.rateControl = .quality(Double(crf))
        video.budget = nil
        return replacing(video: video, container: container, audio: audio, subtitle: subtitle)
    }

    /// The edited picture alone, for `FFmpegArguments.encode(lossless: true)`.
    public var losslessReference: ConversionPlan? {
        guard var video, let container = ProfileRegistry.containers[.matroska] else { return nil }
        video.budget = nil
        return replacing(video: video, container: container, audio: nil, subtitle: nil)
    }

    private func replacing(video: PlannedVideo, container: ContainerProfile, audio: PlannedAudio?, subtitle: PlannedSubtitle?) -> ConversionPlan {
        ConversionPlan(id: id, draftRevision: draftRevision, sourceAssetID: sourceAssetID, source: source,
                       toolchain: toolchain, presetID: presetID, container: container, video: video, audio: audio,
                       omitted: omitted, edits: edits, trim: trim, timeline: timeline, subtitle: subtitle, outputDirectory: outputDirectory,
                       outputFileName: outputFileName, title: title, creationTime: creationTime, expected: expected, notes: notes)
    }
}
