import XCTest

/// M6 through the built app: frozen queued settings, reordering, Pause Queue, distinct names,
/// restoring a saved queue without starting it, custom presets across relaunch, the window
/// closing while the queue runs, and forced termination at every attempt window.
final class QueueUITests: VCUITestCase {
    override var launchDefaults: [String] { outputArguments + ["-VCWindowSize", "1180x780"] }

    @MainActor private func rows(_ app: XCUIApplication, _ identifier: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: identifier)
    }

    @MainActor private func waitForConvert(_ app: XCUIApplication) -> XCUIElement {
        let convert = app.buttons["convertButton"]
        wait(60, "inspection finishes and the primary action is enabled") { convert.exists && convert.isEnabled }
        return convert
    }

    // MARK: Tests

    @MainActor func testInspectorReopensWhenReturningFromHistory() throws {
        let source = try fixture("av-basic.mp4")
        let app = launch(["-VCImport", source])
        let convert = waitForConvert(app)
        let inspector = app.textFields["outputFileName"]
        XCTAssertTrue(inspector.waitForExistence(timeout: 5), "the inspector is open by default")

        convert.click()
        let history = rows(app, "historyRow").firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 60))
        let sourceRow = app.outlines.firstMatch.staticTexts.matching(
            NSPredicate(format: "value BEGINSWITH %@", "av-basic.mp4")
        ).firstMatch
        XCTAssertTrue(sourceRow.exists)

        history.click()
        wait(5, "history has no source inspector") { !inspector.exists }
        sourceRow.click()
        XCTAssertTrue(inspector.waitForExistence(timeout: 5), "returning from History opens the inspector")

        app.buttons["Inspector"].click()
        wait(5, "the toolbar can hide the inspector") { !inspector.exists }
        history.click()
        sourceRow.click()
        XCTAssertTrue(inspector.waitForExistence(timeout: 5), "a manual hide applies to the current selection")

        inspector.click()
        let outputName = inspector.value as? String
        app.typeKey("i", modifierFlags: [.command, .control])
        wait(5, "the View shortcut can hide the inspector") { !inspector.exists }
        app.typeKey("x", modifierFlags: [])
        app.typeKey("i", modifierFlags: [.command, .control])
        XCTAssertTrue(inspector.waitForExistence(timeout: 5), "the same shortcut opens the inspector")
        XCTAssertEqual(inspector.value as? String, outputName, "the hidden filename field cannot receive keys")
        attach(app, "inspector-return-from-history")
    }

    @MainActor func testQueuedJobsKeepTheirSettingsRunInOrderAndGetDistinctNames() throws {
        let source = try fixture("av-basic.mp4")
        let app = launch(["-VCImport", source])
        let convert = waitForConvert(app)
        XCTAssertEqual(convert.label, "Convert")

        // Pause first: both jobs wait, so they can be reordered.
        app.buttons["pauseQueueButton"].click()
        wait(5, "the primary action becomes Add to Queue") { convert.label == "Add to Queue" }
        convert.click()
        wait(10, "the first job is queued") { self.rows(app, "queueRow").count == 1 }

        // Editing the draft afterwards never changes the queued job: the second job is rotated.
        let size = app.descendants(matching: .any)["outputDimensionsLabel"].firstMatch
        wait(5, "output size shown") { self.text(size).contains("320 × 240") }
        app.buttons["rotateRightButton"].click()
        wait(5, "rotated") { self.text(size).contains("240 × 320") }
        convert.click()
        wait(10, "the second job is queued") { self.rows(app, "queueRow").count == 2 }
        XCTAssertTrue(text(app.descendants(matching: .any)["activityStatus"].firstMatch).contains("Queue paused · 2 waiting"))
        attach(app, "m6-queue-paused")

        // Move the rotated job up, then resume.
        let second = rows(app, "queueRow").element(boundBy: 1)
        second.rightClick()
        app.menuItems["Move Up"].click()
        rows(app, "queueRow").element(boundBy: 0).click()
        let firstSize = app.descendants(matching: .any)["jobDetailSize"].firstMatch
        _ = firstSize.waitForExistence(timeout: 5)
        attach(app, "m6-queue-reordered")
        XCTAssertTrue(text(firstSize).contains("240 × 320"), "the rotated job is first; detail size reads '\(text(firstSize))'")
        app.buttons["resumeQueueButton"].click()

        wait(120, "both conversions publish") { self.outputFiles() == ["av-basic-converted-2.mp4", "av-basic-converted.mp4"] }
        wait(10, "both are in History") { self.rows(app, "historyRow").count == 2 }
        attach(app, "m6-queue-done")
        // Newest first: the unrotated job ran second and took the "-2" name.
        rows(app, "historyRow").element(boundBy: 0).click()
        wait(5, "detail shows the second job") { self.text(app.descendants(matching: .any)["jobDetailSize"].firstMatch).contains("320 × 240") }
        XCTAssertTrue(app.descendants(matching: .any)["jobOutputPath"].firstMatch.label.hasSuffix("av-basic-converted-2.mp4")
                      || text(app.descendants(matching: .any)["jobOutputPath"].firstMatch).contains("av-basic-converted-2.mp4"))
        rows(app, "historyRow").element(boundBy: 1).click()
        wait(5, "detail shows the first job") { self.text(app.descendants(matching: .any)["jobDetailSize"].firstMatch).contains("240 × 320") }
        XCTAssertTrue(text(app.descendants(matching: .any)["jobOutputPath"].firstMatch).contains("av-basic-converted.mp4"))
        app.terminate()
    }

    @MainActor func testSavedQueueAndPresetsSurviveRelaunchWithoutStartingWork() throws {
        let source = try fixture("av-basic.mp4")
        var app = launch(["-VCImport", source])
        let convert = waitForConvert(app)

        // A custom preset from the current settings.
        app.buttons["savePresetButton"].click()
        let name = app.textFields["presetNameField"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("My Preset")
        app.buttons["savePresetConfirmButton"].click()
        wait(5, "the picker shows the new preset") { self.text(app.popUpButtons["presetPicker"]).contains("My Preset") }

        app.buttons["pauseQueueButton"].click()
        wait(5, "Add to Queue") { convert.label == "Add to Queue" }
        convert.click()
        wait(10, "one job waits") { self.rows(app, "queueRow").count == 1 }
        app.typeKey("q", modifierFlags: .command) // Nothing is running: quits without asking.
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20))

        app = launch()
        wait(20, "the waiting job is restored") { self.rows(app, "queueRow").count == 1 }
        XCTAssertTrue(text(app.descendants(matching: .any)["activityStatus"].firstMatch).contains("Queue paused · 1 waiting"))
        attach(app, "m6-restored-queue")
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(outputFiles(), [], "restored work never starts by itself")
        app.buttons["resumeQueueButton"].click()
        wait(90, "the restored job publishes") { self.outputFiles() == ["av-basic-converted.mp4"] }

        // The preset is still there for a new video.
        app.terminate()
        app = launch(["-VCImport", source])
        _ = waitForConvert(app)
        app.popUpButtons["presetPicker"].click()
        XCTAssertTrue(app.menuItems["My Preset"].waitForExistence(timeout: 5), "custom presets persist")
        app.typeKey(.escape, modifierFlags: [])
        app.terminate()
    }

    @MainActor func testClosingAndReopeningTheWindowKeepsTheRunningQueue() throws {
        let long = try fixture("long-av.mp4")
        let app = launch(["-VCImport", long])
        let convert = waitForConvert(app)
        // HEVC keeps the job running while the window is closed and reopened (H.264 takes ~5 s).
        app.popUpButtons["presetPicker"].click()
        app.menuItems["Smaller HEVC"].click()
        convert.click()
        XCTAssertTrue(app.buttons["cancelConversionButton"].waitForExistence(timeout: 30))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(app.windows["workspace"].waitForExistence(timeout: 2), "window closed")
        // Window › VideoConverter reopens the same workspace.
        app.menuBars.menuBarItems["Window"].click()
        app.menuBars.menuBarItems["Window"].menuItems["VideoConverter"].click()
        XCTAssertTrue(app.windows["workspace"].waitForExistence(timeout: 10))
        wait(10, "the running job is still shown") { app.buttons["cancelConversionButton"].exists && self.rows(app, "queueRow").count == 1 }
        attach(app, "m6-window-reopened")
        app.buttons["cancelConversionButton"].click()
        let confirm = app.buttons["Cancel Conversion"]
        if confirm.waitForExistence(timeout: 2) { confirm.click() }
        wait(20, "canceled") { self.rows(app, "historyRow").count == 1 }
        app.terminate()
    }

    /// Forced termination (SIGKILL from a debug-only launch option) at each attempt window, then a
    /// normal relaunch: interrupted work is explained, never restarted by itself, never overwrites
    /// the file that already had the name, and a file published just before the crash can be kept
    /// once — without a second success.
    @MainActor func testForcedTerminationAtEveryWindowRecoversSafely() throws {
        let source = try fixture("av-basic.mp4")
        for checkpoint in ["preparing", "encoding", "verifying", "publishing", "published"] {
            try? FileManager.default.removeItem(at: supportDirectory)
            for file in outputFiles() { try? FileManager.default.removeItem(at: outputDirectory.appending(path: file)) }
            let theirs = outputDirectory.appending(path: "av-basic-converted.mp4")
            try Data("someone else's file".utf8).write(to: theirs)

            var app = launch(["-VCImport", source, "-VCTestTerminateAt", checkpoint])
            waitForConvert(app).click()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 60), "\(checkpoint): the app was force-quit")

            app = launch()
            wait(20, "\(checkpoint): the interrupted job is listed") { self.rows(app, "queueRow").count == 1 }
            rows(app, "queueRow").element(boundBy: 0).click()
            wait(10, "\(checkpoint): status shows the interruption") { self.status(app).contains("Interrupted") }
            attach(app, "m6-recovered-\(checkpoint)")

            switch checkpoint {
            case "published":
                XCTAssertTrue(status(app).contains("converted file found"), status(app))
                app.buttons["keepFileButton"].click()
                wait(30, "the found file is checked and kept") { self.status(app).contains("Completed") }
                XCTAssertEqual(outputFiles(), ["av-basic-converted-2.mp4", "av-basic-converted.mp4"], "one output; no staging")
                XCTAssertEqual(rows(app, "historyRow").count, 1, "exactly one success")
            default:
                // A child that outlived the app is left alone until it exits; Check Again cleans up then.
                var deadline = Date().addingTimeInterval(60)
                while status(app).contains("still running"), Date() < deadline {
                    Thread.sleep(forTimeInterval: 2)
                    app.buttons["checkAgainButton"].click()
                }
                XCTAssertFalse(status(app).contains("still running"), "\(checkpoint): the earlier FFmpeg exited")
                deadline = Date().addingTimeInterval(10)
                while outputFiles() != ["av-basic-converted.mp4"], Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
                XCTAssertEqual(outputFiles(), ["av-basic-converted.mp4"], "\(checkpoint): nothing published, unfinished files removed")
                XCTAssertTrue(app.buttons["retryButton"].exists, "restart is offered, never automatic")
            }
            XCTAssertEqual(try String(contentsOf: theirs, encoding: .utf8), "someone else's file", "\(checkpoint): never overwritten")
            app.terminate()
        }
    }
}
