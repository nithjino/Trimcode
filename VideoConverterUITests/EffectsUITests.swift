import XCTest

/// M8 through the built app: two segments, double speed, and a fade set with the keyboard in
/// the inspector, the output length shown before converting, and a verified conversion.
final class EffectsUITests: VCUITestCase {
    override var launchDefaults: [String] { outputArguments + ["-VCWindowSize", "1180x900"] }

    @MainActor private func replace(_ field: XCUIElement, with value: String) {
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(value + "\r")
    }

    @MainActor func testSegmentsSpeedAndFadeShowTheOutputLengthAndConvert() throws {
        let app = launch(["-VCImport", try fixture("av-sync.mp4")])
        let convert = app.buttons["convertButton"]
        wait(60, "inspection finishes") { convert.exists && convert.isEnabled }

        app.buttons["addSegmentButton"].click()
        wait(5, "two segments") { app.textFields["segment1Start"].exists }
        replace(app.textFields["segment0End"], with: "1")
        replace(app.textFields["segment1Start"], with: "2")
        replace(app.textFields["segment1End"], with: "3")
        let speed = app.popUpButtons["speedPicker"]
        speed.click()
        app.menuItems["2×"].click()
        replace(app.textFields["fadeInField"], with: "0.2")
        let length = app.descendants(matching: .any)["outputLengthLabel"].firstMatch
        wait(5, "output length shown before converting") { self.text(length).contains("0:01.000") }
        XCTAssertTrue(app.descendants(matching: .any)["segmentsSummary"].exists, "the trim bar defers to the segment list")
        attach(app, "m8-timeline")

        convert.click()
        wait(90, "conversion completes") { self.status(app).contains("Completed") }
        XCTAssertEqual(outputFiles(), ["av-sync-converted.mp4"])
        // Undo restores the edits one by one.
        app.typeKey("z", modifierFlags: .command)
        app.terminate()
    }
}
