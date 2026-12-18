import XCTest

/// M7 through the built app: two-pass target size with pass progress, the hardware Fast MP4
/// preset after its smoke test, and Keep Original (stream copy) into another container.
final class AdvancedEncodingUITests: VCUITestCase {
    override var launchDefaults: [String] { outputArguments + ["-VCWindowSize", "1180x780"] }

    @MainActor private func launch(_ source: String) -> XCUIApplication {
        launch(["-VCImport", source])
    }

    @MainActor private func choose(_ app: XCUIApplication, popUp identifier: String, item: String) {
        let popUp = app.popUpButtons[identifier]
        XCTAssertTrue(popUp.waitForExistence(timeout: 10), "\(identifier) exists")
        popUp.click()
        let menuItem = app.menuItems[item]
        XCTAssertTrue(menuItem.waitForExistence(timeout: 5), "\(item) offered")
        menuItem.click()
    }

    @MainActor func testTargetSizeEncodesInTwoPassesAndStaysWithinTarget() throws {
        let app = launch(try fixture("long-av.mp4"))
        let convert = app.buttons["convertButton"]
        wait(60, "inspection finishes") { convert.exists && convert.isEnabled }
        let mode = app.popUpButtons["rateModePicker"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.click()
        app.menuItems["Target Size"].click()
        let field = app.textFields["targetSizeField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "numeric target size field")
        let budget = app.descendants(matching: .any)["targetSizeBudget"].firstMatch
        let originalBudget = text(budget)
        XCTAssertTrue(originalBudget.contains("kb/s video"))
        field.doubleClick()
        field.typeText("8")
        wait(5, "the budget updates before submitting the field") {
            let updatedBudget = self.text(budget)
            return updatedBudget.contains("kb/s video") && updatedBudget != originalBudget
        }
        attach(app, "m7-target-size")
        convert.click()
        let activity = app.descendants(matching: .any)["activityStatus"].firstMatch
        wait(120, "pass 2 is shown") { self.text(activity).contains("Pass 2 of 2") }
        attach(app, "m7-pass-two")
        wait(300, "conversion completes") { self.status(app).contains("Completed") || self.status(app).contains("Failed") }
        XCTAssertTrue(status(app).contains("Completed"), status(app))
        let output = outputDirectory.appending(path: "long-av-converted.mp4")
        let size = try FileManager.default.attributesOfItem(atPath: output.path(percentEncoded: false))[.size] as? Int ?? 0
        XCTAssertLessThanOrEqual(size, 8 << 20, "within the 8 MiB target")
        XCTAssertEqual(outputFiles(), ["long-av-converted.mp4"], "no pass logs or staging left")
        app.terminate()
    }

    @MainActor func testFastMP4UsesTheHardwareEncoderAfterItsCheck() throws {
        let app = launch(try fixture("av-basic.mp4"))
        let convert = app.buttons["convertButton"]
        wait(60, "inspection finishes") { convert.exists && convert.isEnabled }
        // Offered only once the smoke test passed (the item is disabled while checking).
        wait(30, "Fast MP4 becomes available") {
            app.popUpButtons["presetPicker"].click()
            let item = app.menuItems["Fast MP4"]
            let ready = item.exists && item.isEnabled
            app.typeKey(.escape, modifierFlags: [])
            return ready
        }
        choose(app, popUp: "presetPicker", item: "Fast MP4")
        wait(5, "codec shows Apple hardware") { self.text(app.popUpButtons["videoCodecPicker"]).contains("Apple hardware") }
        attach(app, "m7-fast-mp4")
        convert.click()
        wait(60, "conversion completes") { self.status(app).contains("Completed") }
        XCTAssertEqual(outputFiles(), ["av-basic-converted.mp4"])
        app.terminate()
    }

    @MainActor func testKeepOriginalRemuxesIntoMatroska() throws {
        let app = launch(try fixture("av-basic.mp4"))
        let convert = app.buttons["convertButton"]
        wait(60, "inspection finishes") { convert.exists && convert.isEnabled }
        choose(app, popUp: "formatPicker", item: "MKV")
        choose(app, popUp: "videoCodecPicker", item: "Keep Original (H.264, no re-encoding)")
        choose(app, popUp: "audioCodecPicker", item: "Keep Original (AAC)")
        attach(app, "m7-keep-original")
        wait(5, "Convert is enabled") { convert.isEnabled }
        convert.click()
        wait(60, "conversion completes") { self.status(app).contains("Completed") }
        XCTAssertEqual(outputFiles(), ["av-basic-converted.mkv"])
        app.terminate()
    }
}
