/// One block of FFmpeg `-progress` output (specification section 8.3).
public struct EncodeProgress: Sendable, Hashable {
    /// Output timestamp reached. `nil` when the block reports `N/A` (FFmpeg 9.0.2 does this
    /// mid-encode; see Fixtures/ffmpeg-9.0.2/progress-encode.txt).
    public var outTime: MediaTime?
    public var frame: Int64?
    public var speed: Double?
    public var totalSize: Int64?
    /// `progress=end`: FFmpeg finished writing. Not success: the output still needs verification.
    public var isEnd: Bool
}

/// Incremental parser for `-progress pipe:1` key=value blocks. Accepts fragmented bytes, CR/LF,
/// unknown keys, `N/A`, missing values, and a final unterminated line.
///
/// Units (verified against FFmpeg 9.0.2 output): `out_time_us` and the misnamed `out_time_ms`
/// are both microseconds; `out_time` is `HH:MM:SS.microseconds`. The documented `out_time_us`
/// is preferred; `out_time` is the fallback; `out_time_ms` is never used.
public struct ProgressParser: Sendable {
    private var splitter = LineSplitter(maximumLineLength: 4096)
    private var block: [String: String] = [:]

    public init() {}

    public mutating func append(_ bytes: some Sequence<UInt8>) -> [EncodeProgress] {
        consume(splitter.append(bytes))
    }

    public mutating func finish() -> [EncodeProgress] {
        consume(splitter.finish())
    }

    private mutating func consume(_ lines: [LineSplitter.Line]) -> [EncodeProgress] {
        var reports: [EncodeProgress] = []
        for line in lines where !line.truncated {
            guard let equals = line.text.firstIndex(of: "=") else { continue }
            let key = String(line.text[..<equals]).trimmingSpaces()
            let value = String(line.text[line.text.index(after: equals)...]).trimmingSpaces()
            if key == "progress" {
                reports.append(Self.report(block, isEnd: value == "end"))
                block.removeAll(keepingCapacity: true)
            } else {
                block[key] = value
            }
        }
        return reports
    }

    static func report(_ block: [String: String], isEnd: Bool) -> EncodeProgress {
        func known(_ key: String) -> String? {
            guard let value = block[key], !value.isEmpty, value != "N/A" else { return nil }
            return value
        }
        var outTime = known("out_time_us").flatMap { Int64($0) }.flatMap { MediaTime(value: $0, timescale: 1_000_000) }
        if outTime == nil { outTime = known("out_time").flatMap(MediaTime.parseClock) }
        if let time = outTime, time.isNegative { outTime = nil } // Encoder delay can report slightly negative times.
        return EncodeProgress(
            outTime: outTime,
            frame: known("frame").flatMap { Int64($0) },
            speed: known("speed").flatMap { Double($0.hasSuffix("x") ? String($0.dropLast()) : $0) }.flatMap { $0 > 0 ? $0 : nil },
            totalSize: known("total_size").flatMap { Int64($0) },
            isEnd: isEnd
        )
    }
}

/// Display-oriented progress estimate. Never reports completion: FFmpeg reaching the end is
/// followed by a separate verification stage (specification section 4.4).
public struct ProgressEstimate: Sendable, Hashable {
    /// 0…0.99, or `nil` when duration or position is unknown (show indeterminate progress).
    public var fraction: Double?
    /// Seconds remaining, only once speed is credible.
    public var remainingSeconds: Double?

    public static let ceiling = 0.99

    public init(position: MediaTime?, duration: MediaTime?, speed: Double?, elapsedSeconds: Double) {
        guard let position, let duration, duration.isPositive else {
            fraction = nil
            remainingSeconds = nil
            return
        }
        let ratio = position.seconds / duration.seconds
        fraction = min(max(ratio, 0), Self.ceiling)
        // Speed is noisy in the first seconds; wait until it has meaning.
        if let speed, speed > 0, elapsedSeconds >= 3, ratio < 1 {
            remainingSeconds = (duration.seconds - position.seconds) / speed
        } else {
            remainingSeconds = nil
        }
    }
}
