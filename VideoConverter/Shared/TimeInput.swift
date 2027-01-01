import ConversionCore
import Foundation

/// What a typed time means: unchanged, invalid, or a new value to apply once.
struct TimeInput {
    enum Edit: Equatable {
        case unchanged, invalid, value(MediaTime)
    }

    var text = ""
    private var displayedTime: MediaTime?
    private var settledText = ""

    mutating func display(_ time: MediaTime?) {
        displayedTime = time
        settledText = time.map(Timecode.format) ?? ""
        text = settledText
    }

    mutating func takeEdit(currentTime: MediaTime?) -> Edit {
        let value = text.trimmingCharacters(in: .whitespaces)
        guard currentTime == displayedTime, !value.isEmpty, value != settledText else { return .unchanged }
        settledText = value
        guard let time = Timecode.parse(value) else { return .invalid }
        return .value(time)
    }
}

/// A time control's step and how VoiceOver and help describe it.
typealias TimeStep = (step: MediaTime, description: String)

extension MediaTime {
    /// A tenth of a second, for times not tied to frames (fades, caption and overlay intervals).
    static let tenthStep: TimeStep = (MediaTime.tenthOfASecond, "0.1 second")

    /// One nominal frame for stepping, or 0.1 s when the rate is unknown.
    static func stepFor(_ video: VideoProperties?) -> TimeStep {
        if let rate = video?.frameTiming.nominalRate, rate.isPositive,
           let frame = MediaTime(value: rate.denominator, timescale: rate.numerator) {
            if case .constant = video?.frameTiming { return (frame, "one frame") }
            return (frame, "about one frame (approximate: frame timing varies)")
        }
        return tenthStep
    }
}
