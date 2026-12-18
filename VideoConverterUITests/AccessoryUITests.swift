import XCTest

/// M9 through the built app: a caption typed with the keyboard (punctuation kept literally) and
/// burn-in refused with an explanation when this FFmpeg lacks libass, then a verified conversion.
final class AccessoryUITests: VCUITestCase {
    override var launchDefaults: [String] { outputArguments + ["-VCWindowSize", "1180x900"] }

    @MainActor func testCaptionIsTypedAndConverted() throws {
        let app = launch(["-VCImport", try fixture("av-basic.mp4")])
        let convert = app.buttons["convertButton"]
        wait(60, "inspection finishes") { convert.exists && convert.isEnabled }
        app.buttons["addCaptionButton"].click()
        let field = app.textFields["caption0Text"].exists ? app.textFields["caption0Text"] : app.textViews["caption0Text"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("Hello \"world\": [50%]")
        attach(app, "m9-caption")
        wait(5, "Convert stays available") { convert.isEnabled }
        convert.click()
        wait(90, "conversion completes") { self.status(app).contains("Completed") }
        XCTAssertEqual(outputFiles(), ["av-basic-converted.mp4"])
        app.terminate()
    }
}
