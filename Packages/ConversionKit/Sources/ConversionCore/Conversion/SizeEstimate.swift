/// Output file size estimated from short encodes of the real plan (D37). Quality-mode size
/// depends on the footage, so no formula is trusted: the samples run the export's own arguments.
public enum SizeEstimate {
    /// Inputs that change the estimate. Small metadata changes can reuse the sample bytes.
    public struct Key: Hashable, Sendable {
        private let source: SourceIdentity
        private let toolchain: ToolchainFingerprint
        private let container: ContainerProfile
        private let video: PlannedVideo?
        private let audio: PlannedAudio?
        private let trim: TimeRange?
        private let timeline: TimelinePlan?
        private let subtitle: PlannedSubtitle?
        private let captions: [Caption]
        private let duration: MediaTime?

        public init(_ plan: ConversionPlan) {
            source = plan.source
            toolchain = plan.toolchain
            container = plan.container
            video = plan.video
            audio = plan.audio
            trim = plan.trim
            timeline = plan.timeline
            subtitle = plan.subtitle
            captions = plan.edits.captions
            duration = plan.expected.duration
        }
    }

    public static let sampleSeconds: Int64 = 3
    public static let sampleCount: Int64 = 3

    /// The size known without encoding: a target size's budget, or a stream copy's share of the
    /// source (copies can't start mid-GOP, so they are not sampled).
    public static func exact(for plan: ConversionPlan, sourceDuration: MediaTime?) -> Int64? {
        if case .targetSize(let bytes) = plan.video?.rateControl { return bytes }
        guard plan.video?.isCopy == true else { return nil }
        guard let output = plan.expected.duration, let source = sourceDuration, source > .zero else { return nil }
        return Int64(Double(plan.source.size) * min(output.seconds / source.seconds, 1))
    }

    /// Windows of the output to encode, in output time: the whole output when it is short,
    /// otherwise `sampleCount` windows spread across it. Empty when sampling can't estimate it.
    public static func windows(for plan: ConversionPlan) -> [TimeRange] {
        guard let duration = plan.expected.duration, plan.video?.passCount != 2, plan.video?.isCopy != true else { return [] }
        // shortcut: a timeline's inputs seek per segment, so a later window would decode all
        // before it; it is sampled once from its start. Upgrade if timeline estimates drift.
        return windows(duration: duration, fromStart: plan.timeline != nil)
    }

    static func windows(duration: MediaTime, fromStart: Bool, sampleSeconds: Int64 = sampleSeconds) -> [TimeRange] {
        let total = Int64(duration.seconds * 1000)
        let length = sampleSeconds * 1000
        let ms = { (value: Int64) in MediaTime(value: value, timescale: 1000)! }
        guard total > 0 else { return [] }
        if fromStart || total <= length * sampleCount {
            return [TimeRange(start: .zero, end: ms(min(total, length * sampleCount)))].compactMap { $0 }
        }
        return (0..<sampleCount).compactMap { index in
            let center = total * (2 * index + 1) / (2 * sampleCount)
            return TimeRange(start: ms(center - length / 2), end: ms(center + length / 2))
        }
    }

    /// The whole output's size from the bytes the windows produced.
    public static func extrapolate(sampledBytes: Int64, windows: [TimeRange], total: MediaTime) -> Int64? {
        let sampled = windows.reduce(0) { $0 + $1.duration.seconds }
        guard sampled > 0 else { return nil }
        return Int64((Double(sampledBytes) * total.seconds / sampled).rounded())
    }
}
