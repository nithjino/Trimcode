import ConversionCore
import Testing
#if os(Linux)
@testable import Trimcode
#endif

@Suite("Time field editing")
struct TimeFieldTests {
    @Test(arguments: ["0:00.000", "0:08.500"])
    func aPlayheadChangeSurvivesFocusLoss(fieldText: String) throws {
        var input = TimeInput()
        input.display(.zero)
        input.text = fieldText
        let playhead = try #require(Timecode.parse("6:11.427"))

        // The button can update the model before SwiftUI reports that the field lost focus.
        #expect(input.takeEdit(currentTime: playhead) == .unchanged)
        input.display(playhead)
        #expect(input.text == "6:11.427")
        #expect(input.takeEdit(currentTime: playhead) == .unchanged)
    }

    @Test func typedTimeCommitsOnceAcrossSubmitAndFocusLoss() throws {
        var input = TimeInput()
        input.display(.zero)
        input.text = " 8.125 "
        let entered = try #require(Timecode.parse("8.125"))
        #expect(input.takeEdit(currentTime: .zero) == .value(entered))
        #expect(input.takeEdit(currentTime: .zero) == .unchanged)
        input.display(entered)
        #expect(input.text == "0:08.125")

        input.text = "8:"
        #expect(input.takeEdit(currentTime: entered) == .invalid)
        #expect(input.takeEdit(currentTime: entered) == .unchanged)
    }
}
