import XCTest

/// M1: recoverable tool states and the Tools settings pane, driven through the built app.
final class ToolSettingsUITests: VCUITestCase {
    @MainActor func testBrokenExplicitSelectionOffersRecoveryWithoutFallback() {
        // An explicit pair whose FFmpeg does not exist (in memory only; the saved preference is untouched).
        let app = launch(["-VCExplicitFFmpeg", "/nonexistent/VideoConverter-test/ffmpeg",
                          "-VCExplicitFFprobe", "/nonexistent/VideoConverter-test/ffprobe",
                          "-VCWindowSize", "1180x780"])
        XCTAssertTrue(app.staticTexts["The FFmpeg installation you chose can't be used."].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Use Automatic Discovery"].exists)
        XCTAssertTrue(app.buttons["Locate Tools…"].exists)
        XCTAssertFalse(app.buttons["convertButton"].isEnabled)
        Thread.sleep(forTimeInterval: 1)
        attach(app.windows["workspace"], "m1-broken-explicit-selection")
        app.terminate()
    }

    @MainActor func testToolsSettingsShowsVersionsAndCapabilities() throws {
        let app = launch([])
        XCTAssertTrue(app.buttons["addVideosButton"].waitForExistence(timeout: 10))
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows.matching(NSPredicate(format: "identifier != 'workspace'")).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        let toolsTab = settings.buttons["Tools"].exists ? settings.buttons["Tools"] : settings.toolbars.buttons["Tools"]
        toolsTab.click()
        guard settings.staticTexts["Capabilities"].waitForExistence(timeout: 15) else {
            // No FFmpeg on this machine: the pane must still explain the state, never be empty.
            XCTAssertTrue(settings.staticTexts["Not found in the usual installation locations."].exists,
                          "Tools pane shows neither capabilities nor a missing-tools explanation")
            attach(settings, "m1-settings-tools-missing")
            throw XCTSkip("FFmpeg is not installed on this machine; capability display not exercised.")
        }
        XCTAssertTrue(settings.staticTexts["Found automatically"].exists || settings.staticTexts["Chosen by you"].exists)
        let encoders = settings.disclosureTriangles["Encoders used by VideoConverter presets"]
        if encoders.exists { encoders.click() }
        Thread.sleep(forTimeInterval: 0.5)
        attach(settings, "m1-settings-tools")
        app.terminate()
    }
}
