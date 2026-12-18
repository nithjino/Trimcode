@testable import ConversionCore

/// Exact media times for test literals ("1.5", "0:01.250").
func time(_ text: String) -> MediaTime { Timecode.parse(text)! }
func range(_ start: String, _ end: String) -> TimeRange { TimeRange(start: time(start), end: time(end))! }

/// The `-filter_complex` graph of an argument list, or "" when there is none.
func graph(_ arguments: [String]) -> String {
    zip(arguments, arguments.dropFirst()).first { $0.0 == "-filter_complex" }?.1 ?? ""
}
