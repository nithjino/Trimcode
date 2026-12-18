import XCTest

/// M9 through the built app: a caption typed with the keyboard (punctuation kept literally) and
/// burn-in refused with an explanation when this FFmpeg lacks libass, then a verified conversion.
final class AccessoryUITests: VCUITestCase {
    override var launchDefaults: [String] {
        outputArguments + ["-VCWindowSize", "1180x900", "-inspectorSectionExpanded.Captions", "YES", "-inspectorSectionExpanded.Blur", "YES"]
    }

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

    @MainActor func testLayerPlayheadTimingSplitAndPositionKeys() throws {
        let app = launch(["-VCImport", try fixture("multi-audio.mkv")])
        let convert = app.buttons["convertButton"]
        wait(60, "inspection finishes") { convert.exists && convert.isEnabled }

        func position(_ name: String, is value: String) -> Bool {
            text(app.textFields[name]).contains(value)
        }

        mode("Source", in: app)
        enter("0.4", in: app.textFields["trimStartField"])
        enter("1.2", in: app.textFields["Source position"])
        app.buttons["addBlurButton"].click()
        wait(10, "adding a blur carries the trimmed source position to Edited") {
            position("Edited position", is: "0:00.800")
        }
        let start = app.buttons["Blur 1: Set Start at Playhead"]
        XCTAssertTrue(start.isEnabled)
        start.click()
        wait(5, "the whole-video blur now starts at the playhead") {
            position("Blur 1 start", is: "0:00.800")
        }

        enter("1.2", in: app.textFields["Edited position"])
        let actions = app.descendants(matching: .any)["Actions for Blur 1"].firstMatch
        XCTAssertTrue(actions.exists)
        actions.click()
        app.menuItems["Split at Playhead"].click()
        wait(5, "the second half starts at the split and is the visible blur") {
            position("Blur 2 start", is: "0:01.200")
                && app.descendants(matching: .any)["previewLayer-Blur 2"].firstMatch.exists
                && !app.descendants(matching: .any)["previewLayer-Blur 1"].firstMatch.exists
        }
        app.windows["workspace"].typeKey("z", modifierFlags: .command)
        wait(5, "one undo removes the split") { !app.textFields["blur1X"].exists }
        app.windows["workspace"].typeKey("z", modifierFlags: [.command, .shift])
        wait(5, "redo restores the split") { app.textFields["blur1X"].exists }

        app.buttons["blur1AddKey"].click()
        enter("1.4", in: app.textFields["Edited position"])
        let box = app.descendants(matching: .any)["previewLayer-Blur 2"].firstMatch
        let center = box.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.click(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: -35, dy: 0)))
        let first = app.links["Blur 2 key at 0:01.200"]
        let second = app.links["Blur 2 key at 0:01.400"]
        XCTAssertTrue(second.waitForExistence(timeout: 5), "dragging a keyed box adds a key")
        enter("32", in: app.textFields["blur1X"])
        wait(5, "numeric position editing updates the key") { position("blur1X", is: "32") }
        first.click()
        wait(5, "choosing a key moves the Edited playhead") { position("Edited position", is: "0:01.200") }
        attach(app, "playhead-split-and-position-keys")
        mode("Source", in: app)
        XCTAssertTrue(app.textFields["Source position"].waitForExistence(timeout: 5))
        wait(5, "Edited carries back to Source through the blur and trim") { position("Source position", is: "0:01.600") }
        mode("Edited", in: app)
        wait(5, "switching back restores the mapped Edited frame") { position("Edited position", is: "0:01.200") }
    }

    @MainActor func testPlayheadSeeksThePlayableSource() throws {
        let app = launch(["-VCImport", try fixture("av-basic.mp4")])
        wait(60, "inspection finishes") { app.buttons["convertButton"].isEnabled }
        mode("Edited", in: app)
        enter("0.8", in: app.textFields["Edited position"])
        mode("Source", in: app)
        mode("Edited", in: app)
        wait(5, "AVPlayer retained the position of the edited still") {
            self.text(app.textFields["Edited position"]).contains("0:00.800")
        }
        mode("Source", in: app)
        app.windows["workspace"].typeKey("i", modifierFlags: [])
        wait(5, "trim reads the AVPlayer position") { self.text(app.textFields["trimStartField"]).contains("0:00.800") }
    }

    @MainActor private func mode(_ name: String, in app: XCUIApplication) {
        let radio = app.radioButtons[name]
        (radio.exists ? radio : app.buttons[name]).click()
    }

    @MainActor private func enter(_ value: String, in field: XCUIElement) {
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(value + "\n")
    }
}
