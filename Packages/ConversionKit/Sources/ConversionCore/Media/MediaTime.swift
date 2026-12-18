/// An exact ratio such as a frame rate (`30000/1001`), time base (`1/15360`), or sample
/// aspect ratio (`4:3`). Always has a positive denominator; zero/unknown values are `nil`
/// at parse time rather than stored (specification section 6.1).
public struct Rational: Sendable, Hashable, Codable, Comparable, CustomStringConvertible {
    public let numerator: Int64
    public let denominator: Int64

    /// 1/1: square pixels, normal speed.
    public static let one = Rational(1, 1)!

    private enum CodingKeys: String, CodingKey { case numerator, denominator }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = Rational(try container.decode(Int64.self, forKey: .numerator),
                                   try container.decode(Int64.self, forKey: .denominator)) else {
            throw DecodingError.dataCorruptedError(forKey: .denominator, in: container, debugDescription: "denominator must be nonzero")
        }
        self = value
    }

    public init?(_ numerator: Int64, _ denominator: Int64) {
        guard denominator != 0, numerator != .min, denominator != .min else { return nil }
        let sign: Int64 = denominator < 0 ? -1 : 1
        let divisor = Self.gcd(abs(numerator), abs(denominator))
        self.numerator = sign * numerator / max(divisor, 1)
        self.denominator = abs(denominator) / max(divisor, 1)
    }

    /// Parses `"30000/1001"` or `"4:3"`. Returns `nil` for `N/A`, `0/0`, a zero denominator,
    /// malformed text, or (unless `allowZero`) a zero value.
    public static func parse(_ text: String?, allowZero: Bool = false) -> Rational? {
        guard let text else { return nil }
        let parts = text.split(whereSeparator: { $0 == "/" || $0 == ":" })
        guard parts.count == 2, let n = Int64(parts[0]), let d = Int64(parts[1]),
              let value = Rational(n, d) else { return nil }
        if !allowZero && value.numerator == 0 { return nil }
        return value
    }

    public var isPositive: Bool { numerator > 0 }
    public var doubleValue: Double { Double(numerator) / Double(denominator) }
    public var description: String { "\(numerator)/\(denominator)" }

    public static func < (lhs: Rational, rhs: Rational) -> Bool {
        Int128(lhs.numerator) * Int128(rhs.denominator) < Int128(rhs.numerator) * Int128(lhs.denominator)
    }

    static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var (a, b) = (a, b)
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }
}

/// Exact media time as `value / timescale` seconds (specification section 6.2). Model code never
/// uses `Double` seconds; `seconds` exists for display only. Arithmetic is checked: an operation
/// that cannot be represented returns `nil` instead of wrapping.
public struct MediaTime: Sendable, Hashable, Codable, Comparable, CustomStringConvertible {
    public let value: Int64
    public let timescale: Int64

    public init?(value: Int64, timescale: Int64) {
        guard timescale > 0, value != .min else { return nil }
        let divisor = Rational.gcd(abs(value), timescale)
        self.value = value / max(divisor, 1)
        self.timescale = timescale / max(divisor, 1)
    }

    public static let zero = MediaTime(value: 0, timescale: 1)!
    /// The smallest step the editing controls offer.
    public static let tenthOfASecond = MediaTime(value: 1, timescale: 10)!

    public static func seconds(_ whole: Int64) -> MediaTime { MediaTime(value: whole, timescale: 1)! }

    /// `ticks × timeBase` seconds, e.g. a stream's `start_pts` in its `time_base`.
    public init?(ticks: Int64, timeBase: Rational) {
        let numerator = Int128(ticks) * Int128(timeBase.numerator)
        guard let value = Int64(exactly: numerator) else { return nil }
        self.init(value: value, timescale: timeBase.denominator)
    }

    /// Parses FFprobe decimal seconds (`"9.978667"`, `"-0.021333"`, `"10"`) exactly.
    /// `N/A`, empty, exponent notation, and over-long values return `nil`.
    public static func parse(_ text: String?) -> MediaTime? {
        guard var text = text, !text.isEmpty, text != "N/A" else { return nil }
        var negative = false
        if text.first == "-" { negative = true; text.removeFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }),
              !(parts[0].isEmpty && (parts.count == 1 || parts[1].isEmpty)) else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard fraction.count <= 12, parts[0].count <= 12 else { return nil }
        // Up to 12 + 12 digits: computed in Int128 (at most ~10^24), reduced, then narrowed with a
        // check, so an accepted length returns `nil` instead of trapping (code review R10).
        var scale: Int128 = 1
        for _ in 0..<fraction.count { scale *= 10 }
        guard let whole = Int128(parts[0].isEmpty ? "0" : String(parts[0])),
              let fractional = Int128(fraction.isEmpty ? "0" : String(fraction)) else { return nil }
        let magnitude = whole * scale + fractional
        return reduce(negative ? -magnitude : magnitude, scale)
    }

    /// FFmpeg clock text `HH:MM:SS.ffffff` (progress `out_time`, Matroska `DURATION` tags),
    /// optionally negative. Checked: an oversized field returns `nil` instead of trapping.
    static func parseClock(_ text: String) -> MediaTime? {
        var body = Substring(text)
        let negative = body.first == "-"
        if negative { body = body.dropFirst() }
        let parts = body.split(separator: ":")
        guard parts.count == 3, let hours = Int64(parts[0]), let minutes = Int64(parts[1]),
              let seconds = parse(String(parts[2])) else { return nil }
        let (hourSeconds, hoursOverflow) = hours.multipliedReportingOverflow(by: 3600)
        let (minuteSeconds, minutesOverflow) = minutes.multipliedReportingOverflow(by: 60)
        let (whole, sumOverflow) = hourSeconds.addingReportingOverflow(minuteSeconds)
        guard !hoursOverflow, !minutesOverflow, !sumOverflow,
              let total = MediaTime(value: whole, timescale: 1)?.adding(seconds) else { return nil }
        return negative ? zero.subtracting(total) : total
    }

    public var seconds: Double { Double(value) / Double(timescale) }
    public var isNegative: Bool { value < 0 }
    public var isPositive: Bool { value > 0 }

    public var description: String { "\(value)/\(timescale)s" }

    public static func < (lhs: MediaTime, rhs: MediaTime) -> Bool {
        Int128(lhs.value) * Int128(rhs.timescale) < Int128(rhs.value) * Int128(lhs.timescale)
    }

    public static func == (lhs: MediaTime, rhs: MediaTime) -> Bool {
        Int128(lhs.value) * Int128(rhs.timescale) == Int128(rhs.value) * Int128(lhs.timescale)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(value)
        hasher.combine(timescale) // Stored values are reduced, so equal times hash equally.
    }

    private enum CodingKeys: String, CodingKey { case value, timescale }

    /// Decoding goes through validation and reduction like every other construction path.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let time = MediaTime(value: try container.decode(Int64.self, forKey: .value),
                                   timescale: try container.decode(Int64.self, forKey: .timescale)) else {
            throw DecodingError.dataCorruptedError(forKey: .timescale, in: container, debugDescription: "timescale must be positive")
        }
        self = time
    }

    public func adding(_ other: MediaTime) -> MediaTime? { combine(other, +) }
    public func subtracting(_ other: MediaTime) -> MediaTime? { combine(other, -) }

    /// Multiplies by an exact ratio (e.g. frames × frame duration).
    public func multiplied(by factor: Rational) -> MediaTime? {
        let value = Int128(self.value) * Int128(factor.numerator)
        let scale = Int128(timescale) * Int128(factor.denominator)
        return Self.reduce(value, scale)
    }

    /// Round a nonnegative position down to a whole step, optionally excluding the position itself.
    public func roundedDown(to step: MediaTime, excludingSelf: Bool = false) -> MediaTime? {
        guard !isNegative, step.isPositive else { return nil }
        let numerator = Int128(value) * Int128(step.timescale)
        let denominator = Int128(timescale) * Int128(step.value)
        let count = numerator / denominator - (excludingSelf && numerator.isMultiple(of: denominator) ? 1 : 0)
        guard let whole = Int64(exactly: max(count, 0)), let factor = Rational(whole, 1) else { return nil }
        return step.multiplied(by: factor)
    }

    private func combine(_ other: MediaTime, _ operation: (Int128, Int128) -> Int128) -> MediaTime? {
        let common = Int128(timescale) * Int128(other.timescale)
        let value = operation(Int128(self.value) * Int128(other.timescale), Int128(other.value) * Int128(timescale))
        return Self.reduce(value, common)
    }

    private static func reduce(_ value: Int128, _ scale: Int128) -> MediaTime? {
        var (a, b) = (value < 0 ? -value : value, scale)
        while b != 0 { (a, b) = (b, a % b) }
        let divisor = max(a, 1)
        guard let v = Int64(exactly: value / divisor), let s = Int64(exactly: scale / divisor) else { return nil }
        return MediaTime(value: v, timescale: s)
    }
}

/// Half-open `[start, end)` in normalized source presentation time; `end > start` always.
public struct TimeRange: Sendable, Hashable, Codable {
    public let start: MediaTime
    public let end: MediaTime
    public let duration: MediaTime

    public init?(start: MediaTime, end: MediaTime) {
        guard end > start, let duration = end.subtracting(start) else { return nil }
        self.start = start
        self.end = end
        self.duration = duration
    }

    public func contains(_ time: MediaTime) -> Bool { time >= start && time < end }

    private enum CodingKeys: String, CodingKey { case start, end }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let range = TimeRange(start: try container.decode(MediaTime.self, forKey: .start),
                                    end: try container.decode(MediaTime.self, forKey: .end)) else {
            throw DecodingError.dataCorruptedError(forKey: .end, in: container, debugDescription: "end must be after start")
        }
        self = range
    }
}

extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

extension Double {
    /// "23" for a whole number, "23.5" otherwise: the form FFmpeg options and labels use.
    var compactText: String { self == rounded() ? String(Int(self)) : String(self) }
}
