/// M7 encoding modes (specification section 5.4): target-size budgets for two-pass encoding,
/// hardware encoder usability, and stream-copy allowlists. Pure values and arithmetic only.

/// What a runtime smoke test found for a hardware encoder on this Mac (section 8.2). Listing an
/// encoder is not proof it works: a listed VideoToolbox encoder can still be unusable.
public enum HardwareStatus: Sendable, Hashable, Codable {
    case unchecked
    case usable
    case unusable(reason: String)
}

/// The bitrate plan behind a target-size encode.
public struct SizeBudget: Sendable, Hashable, Codable {
    public var targetBytes: Int64
    public var videoBitsPerSecond: Int
    /// Audio bitrate assumed in the budget (0 without audio).
    public var audioBitsPerSecond: Int
    /// Fraction of the target held back for container overhead.
    public var reserveFraction: Double

    public init(targetBytes: Int64, videoBitsPerSecond: Int, audioBitsPerSecond: Int, reserveFraction: Double) {
        self.targetBytes = targetBytes
        self.videoBitsPerSecond = videoBitsPerSecond
        self.audioBitsPerSecond = audioBitsPerSecond
        self.reserveFraction = reserveFraction
    }
}

public enum TargetSizeBudget {
    /// Starting overhead reserve (section 5.4); calibrated by the M7 size fixtures.
    public static let reserveFraction = 0.03
    public static let bytesPerMiB: Int64 = 1 << 20

    /// The largest whole-MiB size that stays under a sharing limit, which is in decimal MB.
    public static func bytes(underMegabytes megabytes: Int64) -> Int64 {
        megabytes * 1_000_000 / bytesPerMiB * bytesPerMiB
    }

    public enum Failure: Sendable, Hashable, Error {
        case durationUnknown
        case tooSmall(minimumBytes: Int64)
        case tooLarge(maximumBytes: Int64)
        case audioNotBudgetable
    }

    /// usableBits = target × 8 × (1 − reserve); video = usableBits / seconds − audio.
    /// Rejected when the video bitrate would fall outside the encoder's range: a budget that
    /// small makes an unwatchable file, and one that large is better served by Quality mode.
    public static func budget(targetBytes: Int64, duration: MediaTime?, audioBitsPerSecond: Int?,
                              videoRange: ClosedRange<Int>, reserve: Double = reserveFraction) -> Result<SizeBudget, Failure> {
        guard let duration, duration.isPositive else { return .failure(.durationUnknown) }
        guard let audio = audioBitsPerSecond else { return .failure(.audioNotBudgetable) }
        let seconds = duration.seconds
        let usableBits = Double(targetBytes) * 8 * (1 - reserve)
        let video = usableBits / seconds - Double(audio)
        // Sizes that would put the video bitrate exactly at the range ends, for the message.
        func bytes(forVideo bitrate: Int) -> Int64 {
            Int64(((Double(bitrate) + Double(audio)) * seconds / 8 / (1 - reserve)).rounded(.up))
        }
        guard video >= Double(videoRange.lowerBound) else { return .failure(.tooSmall(minimumBytes: bytes(forVideo: videoRange.lowerBound))) }
        guard video <= Double(videoRange.upperBound) else { return .failure(.tooLarge(maximumBytes: bytes(forVideo: videoRange.upperBound))) }
        return .success(SizeBudget(targetBytes: targetBytes, videoBitsPerSecond: Int(video.rounded(.down)),
                                   audioBitsPerSecond: audio, reserveFraction: reserve))
    }

    /// A smaller budget after an oversize result: scales the video bitrate by how far the
    /// result overshot, with the same reserve again. `nil` when no smaller budget is possible.
    public static func recalculated(_ budget: SizeBudget, actualBytes: Int64, videoRange: ClosedRange<Int>) -> SizeBudget? {
        guard actualBytes > budget.targetBytes, actualBytes > 0 else { return nil }
        let ratio = Double(budget.targetBytes) / Double(actualBytes)
        let video = Int((Double(budget.videoBitsPerSecond) * ratio * (1 - budget.reserveFraction)).rounded(.down))
        guard video >= videoRange.lowerBound, video < budget.videoBitsPerSecond else { return nil }
        var smaller = budget
        smaller.videoBitsPerSecond = video
        return smaller
    }

    public static func describe(_ bytes: Int64) -> String {
        let mib = Double(bytes) / Double(bytesPerMiB)
        return mib >= 100 ? "\(Int(mib.rounded())) MiB" : "\((mib * 10).rounded() / 10) MiB"
    }
}

/// Which source streams may be copied into which container without re-encoding
/// (section 5.4). A curated allowlist, not everything FFmpeg can mux.
public enum StreamCopy {
    public static let videoCodecs: [ContainerID: Set<CodecID>] = [
        .mp4: [.h264, .hevc, .av1],
        .mov: [.h264, .hevc, .prores],
        .webm: [.vp8, .vp9, .av1],
        .matroska: [.h264, .hevc, .vp8, .vp9, .av1],
    ]

    public static let audioCodecs: [ContainerID: Set<CodecID>] = [
        .mp4: [.aac],
        .mov: [.aac, .pcmS16LE, .pcmS24LE],
        .webm: [.opus, .vorbis],
        .matroska: [.aac, .opus, .vorbis, .flac],
        .m4a: [.aac],
        .mp3: [.mp3],
        .flac: [.flac],
    ]

    public static func canCopyVideo(_ codec: String?, into container: ContainerID) -> Bool {
        guard let codec else { return false }
        return videoCodecs[container]?.contains(CodecID(rawValue: codec)) ?? false
    }

    public static func canCopyAudio(_ codec: String?, into container: ContainerID) -> Bool {
        guard let codec else { return false }
        return audioCodecs[container]?.contains(CodecID(rawValue: codec)) ?? false
    }
}
