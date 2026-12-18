import Foundation
import Testing
@testable import ConversionCore

@Suite("Rational time")
struct MediaTimeTests {
    @Test func parsesFFprobeDecimalsExactly() throws {
        #expect(MediaTime.parse("9.978667") == MediaTime(value: 9_978_667, timescale: 1_000_000))
        #expect(MediaTime.parse("10") == .seconds(10))
        #expect(MediaTime.parse("-0.021333")?.isNegative == true)
        #expect(MediaTime.parse(".5") == MediaTime(value: 1, timescale: 2))
        for bad in [nil, "", "N/A", "1e3", "1.2.3", "abc", ".", "-", "1.0000000000001"] as [String?] {
            #expect(MediaTime.parse(bad) == nil, "\(String(describing: bad))")
        }
    }

    /// Code review R10: every accepted length is computed without trapping; values whose
    /// reduced form fits are exact, and the rest are `nil`.
    @Test func longDecimalsNeverTrap() throws {
        #expect(MediaTime.parse("999999999999.999999999999") == nil, "the review's trap: too large once scaled")
        #expect(MediaTime.parse("-999999999999.999999999999") == nil)
        #expect(MediaTime.parse("999999999999") == .seconds(999_999_999_999))
        #expect(MediaTime.parse("-999999999999") == .seconds(-999_999_999_999))
        #expect(MediaTime.parse("0.000000000001") == MediaTime(value: 1, timescale: 1_000_000_000_000))
        // 24 digits whose reduced value fits: 1.5 written with twelve fractional digits.
        #expect(MediaTime.parse("000000000001.500000000000") == MediaTime(value: 3, timescale: 2))
        #expect(MediaTime.parse("9223372.036854775807") == MediaTime(value: 9_223_372_036_854_775_807, timescale: 1_000_000_000_000))
        #expect(MediaTime.parse("9223372.036854775809") == nil, "past Int64.max ticks and irreducible")
        #expect(MediaTime.parse("9223372.036854775808") == MediaTime(value: 1 << 51, timescale: 244_140_625),
                "2^63 ticks reduce (by 2^12) to a value that fits")
        #expect(MediaTime.parse("-0") == .zero && MediaTime.parse("-0.000") == .zero)
        #expect(MediaTime.parse("1234567890123") == nil, "thirteen integer digits are rejected as before")
    }

    @Test func comparesAcrossTimescalesAndReduces() throws {
        let a = try #require(MediaTime(value: 1001, timescale: 30000))
        let b = try #require(MediaTime(value: 2002, timescale: 60000))
        #expect(a == b && a.hashValue == b.hashValue)
        #expect(a.timescale == 30000)
        #expect(MediaTime.parse("0.0333")! < a)
    }

    @Test func checkedArithmetic() throws {
        let frame = try #require(MediaTime(value: 1001, timescale: 30000))
        #expect(frame.adding(frame) == MediaTime(value: 1001, timescale: 15000))
        #expect(MediaTime.seconds(10).subtracting(.parse("9.978667")!) == MediaTime(value: 21_333, timescale: 1_000_000))
        #expect(MediaTime.seconds(2).multiplied(by: Rational(30000, 1001)!) == MediaTime(value: 60000, timescale: 1001))
        let huge = try #require(MediaTime(value: .max - 1, timescale: 1))
        #expect(huge.adding(huge) == nil, "overflow returns nil instead of wrapping")
        #expect(MediaTime(value: 1, timescale: 0) == nil)
        #expect(MediaTime(value: .min, timescale: 1) == nil)
        #expect(MediaTime(ticks: 153_600, timeBase: Rational(1, 15360)!) == .seconds(10))
    }

    @Test func rationalParsingRejectsUnknowns() {
        #expect(Rational.parse("30000/1001")?.doubleValue == 30000.0 / 1001.0)
        #expect(Rational.parse("4:3") == Rational(4, 3))
        #expect(Rational.parse("60/2") == Rational(30, 1))
        for bad in ["0/0", "N/A", "0:1", "30/0", "x/y", "", "1/2/3"] {
            #expect(Rational.parse(bad) == nil, "\(bad)")
        }
        #expect(Rational.parse("0/1", allowZero: true) == Rational(0, 1))
    }

    @Test func rangesAreHalfOpenAndValidated() throws {
        let range = try #require(TimeRange(start: .seconds(1), end: .seconds(3)))
        #expect(range.duration == .seconds(2))
        #expect(range.contains(.seconds(1)) && !range.contains(.seconds(3)))
        #expect(TimeRange(start: .seconds(3), end: .seconds(3)) == nil)
        #expect(TimeRange(start: .seconds(3), end: .seconds(1)) == nil)
    }

    @Test func decodingValidatesLikeConstruction() throws {
        let decoder = JSONDecoder()
        #expect(throws: DecodingError.self) { try decoder.decode(MediaTime.self, from: Data(#"{"value":1,"timescale":0}"#.utf8)) }
        #expect(throws: DecodingError.self) { try decoder.decode(Rational.self, from: Data(#"{"numerator":1,"denominator":0}"#.utf8)) }
        #expect(throws: DecodingError.self) { try decoder.decode(TimeRange.self, from: Data(#"{"start":{"value":2,"timescale":1},"end":{"value":1,"timescale":1}}"#.utf8)) }
        let unreduced = try decoder.decode(MediaTime.self, from: Data(#"{"value":2,"timescale":4}"#.utf8))
        #expect(unreduced.value == 1 && unreduced.timescale == 2)
        let range = try #require(TimeRange(start: .zero, end: .seconds(5)))
        #expect(try decoder.decode(TimeRange.self, from: JSONEncoder().encode(range)) == range)
    }
}
