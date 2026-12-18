/// Exact text form of media times for time fields (specification section 4.4: time controls
/// expose formatted values). `m:ss.mmm` below an hour, `h:mm:ss.mmm` above. Parsing is exact
/// decimal arithmetic; nothing passes through `Double`.
public enum Timecode {
    /// Formats with millisecond precision, truncating toward zero (a displayed time never lies
    /// after the exact one). Negative times get a leading minus sign.
    public static func format(_ time: MediaTime) -> String {
        let negative = time.isNegative
        let magnitude = Int128(time.value).magnitude
        let milliseconds = magnitude * 1000 / UInt128(time.timescale)
        let totalSeconds = milliseconds / 1000
        let (hours, minutes, seconds) = (totalSeconds / 3600, totalSeconds / 60 % 60, totalSeconds % 60)
        let fraction = pad(Int(milliseconds % 1000), 3)
        let body = hours > 0
            ? "\(hours):\(pad(Int(minutes), 2)):\(pad(Int(seconds), 2)).\(fraction)"
            : "\(minutes):\(pad(Int(seconds), 2)).\(fraction)"
        return negative ? "-" + body : body
    }

    /// Accepts `s`, `s.fff`, `m:ss(.fff)`, and `h:mm:ss(.fff)` with up to 6 fractional digits
    /// (minutes and seconds below 60 when a larger unit is given). Returns `nil` otherwise.
    public static func parse(_ text: String) -> MediaTime? {
        let trimmed = text.trimmingSpaces()
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return nil }
        let fields = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count) else { return nil }

        let last = fields[fields.count - 1].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(last.count), !last[0].isEmpty, last[0].allSatisfy(\.isASCIIDigit), last[0].count <= 12 else { return nil }
        let fraction = last.count == 2 ? last[1] : ""
        guard fraction.count <= 6, fraction.allSatisfy(\.isASCIIDigit), last.count == 1 || !fraction.isEmpty else { return nil }
        guard let seconds = Int64(last[0]) else { return nil }

        var units: [Int64] = []
        for field in fields.dropLast() {
            guard !field.isEmpty, field.count <= 6, field.allSatisfy(\.isASCIIDigit), let value = Int64(field) else { return nil }
            units.append(value)
        }
        // Lower fields must be below 60 when a higher field is present.
        if fields.count > 1, seconds >= 60 { return nil }
        if fields.count == 3, units[1] >= 60 { return nil }
        let wholeSeconds = units.reduce(Int64(0)) { $0 * 60 + $1 } * 60 + seconds

        var scale: Int64 = 1
        for _ in 0..<fraction.count { scale *= 10 }
        let fractional = fraction.isEmpty ? 0 : Int64(fraction)!
        return MediaTime(value: wholeSeconds * scale + fractional, timescale: scale)
    }

    /// The time as FFmpeg duration text in whole microseconds, rounded down (`"12.345678"`).
    /// FFmpeg parses time options at microsecond precision and rescales to each stream's time
    /// base with round-to-nearest, so a frame timestamp is recovered exactly whenever ticks are
    /// coarser than 2 µs (every common time base).
    public static func ffmpegSeconds(_ time: MediaTime) -> String {
        let value = microseconds(time)
        let negative = value < 0
        let magnitude = value.magnitude
        let body = "\(magnitude / 1_000_000).\(pad(Int(magnitude % 1_000_000), 6))"
        return negative ? "-" + body : body
    }

    /// `floor_µs(end) − floor_µs(start)` as FFmpeg text, so that `start + duration` lands on the
    /// same microsecond as `end` would.
    public static func ffmpegSeconds(_ end: MediaTime, minus start: MediaTime) -> String {
        let difference = microseconds(end) - microseconds(start)
        return "\(difference / 1_000_000).\(pad(Int(difference % 1_000_000), 6))"
    }

    /// Whole microseconds, rounded toward zero.
    static func microseconds(_ time: MediaTime) -> Int128 {
        Int128(time.value) * 1_000_000 / Int128(time.timescale)
    }

    static func pad(_ value: Int, _ width: Int) -> String {
        let text = String(value)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }
}
