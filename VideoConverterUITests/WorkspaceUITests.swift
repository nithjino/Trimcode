import XCTest

/// M3: the full workflow through the built app — import, inspect, convert, verify the file on
/// disk, cancel, and failure — plus screenshots for the evidence record.
final class WorkspaceUITests: VCUITestCase {

    // MARK: Tests

    @MainActor func testEmptyWorkspace() {
        let app = launch(["-VCWindowSize", "1180x780"])
        XCTAssertTrue(app.buttons["addVideosButton"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["addVideosButton"].label, "Add Videos…", "VoiceOver label for import")
        XCTAssertFalse(app.buttons["convertButton"].isEnabled)
        Thread.sleep(forTimeInterval: 1)
        attach(app, "m3-empty-default")
        app.windows["workspace"].click()
        app.typeKey("o", modifierFlags: .command)
        wait(10, "⌘O presents the open panel") { app.sheets.count > 0 || app.dialogs.count > 0 }
        // The panel runs in a separate system process; pressing Escape before it finishes loading
        // raced its accessibility snapshot once. Use its Cancel button when it is ready.
        let panel = app.sheets.count > 0 ? app.sheets.firstMatch : app.dialogs.firstMatch
        let cancel = panel.buttons["Cancel"]
        if cancel.waitForExistence(timeout: 5) { cancel.click() } else { app.typeKey(.escape, modifierFlags: []) }
    }

    @MainActor func testMissingToolsShowsUsableSetupState() {
        let app = launch(["-VCSimulateMissingTools", "YES", "-VCWindowSize", "1180x780"])
        XCTAssertTrue(app.staticTexts["FFmpeg and FFprobe are needed to convert videos."].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Locate Tools…"].exists)
        XCTAssertTrue(app.buttons["Check Again"].exists)
        XCTAssertFalse(app.buttons["convertButton"].isEnabled)
        attach(app, "m3-missing-tools")
    }

    @MainActor func testConvertsImportedVideoEndToEnd() throws {
        let source = try fixture("av-basic.mp4")
        // Evidence mode: keep this run's output in a fixed folder of the (sandboxed) runner's temp
        // directory; scripts/test-ui.sh copies it out for probe/decode/integrity checks.
        if ProcessInfo.processInfo.environment["VC_KEEP_OUTPUT"] == "YES" {
            let evidence = FileManager.default.temporaryDirectory.appending(path: "VCEvidence", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: evidence)
            try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: outputDirectory)
            outputDirectory = evidence
        }
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1180x780"])
        let convert = app.buttons["convertButton"]
        wait(60, "inspection finishes and Convert is enabled") { convert.exists && convert.isEnabled }
        XCTAssertEqual(convert.label, "Convert", "VoiceOver label for export")
        XCTAssertTrue(app.textFields["outputFileName"].exists)
        Thread.sleep(forTimeInterval: 1)
        attach(app, "m3-editing")

        app.windows["workspace"].click()
        app.typeKey(.return, modifierFlags: .command) // ⌘Return matches the visible Convert action.
        wait(60, "conversion completes") { self.status(app).contains("Completed") }
        attach(app, "m3-completed")
        XCTAssertTrue(app.buttons["openOutputButton"].exists, "VoiceOver can find Open")
        XCTAssertTrue(app.buttons["revealOutputButton"].exists, "VoiceOver can find Reveal in Finder")
        XCTAssertEqual(outputFiles(), ["av-basic-converted.mp4"], "exactly the verified output; no staging left behind")
        let attributes = try FileManager.default.attributesOfItem(atPath: outputDirectory.appending(path: "av-basic-converted.mp4").path(percentEncoded: false))
        XCTAssertGreaterThan(attributes[.size] as? Int ?? 0, 10_000)
    }

    @MainActor func testCancelRunningConversionRemovesPartialOutput() throws {
        let source = try fixture("long-av.mp4")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1180x780"])
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }
        convert.click()

        let progress = app.descendants(matching: .any)["conversionProgress"].firstMatch
        let activity = app.descendants(matching: .any)["activityStatus"].firstMatch
        wait(30, "encoding progress appears") { self.text(activity).contains("%") }
        XCTAssertTrue(progress.exists, "VoiceOver can find the progress indicator")
        XCTAssertEqual(progress.label, "Conversion progress")
        attach(app, "m3-active")
        XCTAssertFalse(convert.isEnabled, "one export at a time")

        app.buttons["cancelConversionButton"].click()
        let confirm = app.buttons["Cancel Conversion"]
        if confirm.waitForExistence(timeout: 2) { confirm.click() } // Only after ≥10 s of encoding.
        wait(20, "conversion is canceled") { self.status(app).contains("Canceled") }
        attach(app, "m3-canceled")
        XCTAssertEqual(outputFiles(), [], "canceled work leaves nothing in the destination")
    }

    @MainActor func testUnwritableDestinationExplainsTheFailure() throws {
        let source = try fixture("av-basic.mp4")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", "/System", "-VCWindowSize", "1180x780"])
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }
        convert.click()
        wait(30, "conversion fails") { self.status(app).contains("Failed") }
        let message = app.descendants(matching: .any)["failureMessage"].firstMatch
        XCTAssertTrue(text(message).contains("can't save files"), text(message))
        XCTAssertTrue(app.buttons["Retry"].exists)
        attach(app, "m3-failed")
    }

    /// M4: format changes through the inspector produce matching files (extension, container).
    @MainActor func testChoosingWebMFormatConvertsToWebM() throws {
        let source = try fixture("av-basic.mp4")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1180x780"])
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }
        let format = app.popUpButtons["formatPicker"]
        XCTAssertTrue(format.waitForExistence(timeout: 5))
        format.click()
        app.menuItems["WebM"].click()
        let fileName = app.textFields["outputFileName"]
        wait(10, "file name follows the format") { (fileName.value as? String)?.hasSuffix(".webm") == true }
        XCTAssertEqual(app.popUpButtons["videoCodecPicker"].value as? String, "VP9 (libvpx)", "MP4's H.264 was replaced by WebM's VP9")
        attach(app, "m4-webm-settings")
        convert.click()
        wait(120, "conversion completes") { self.status(app).contains("Completed") }
        XCTAssertEqual(outputFiles(), ["av-basic-converted.webm"])
    }

    @MainActor func testEditingMOVPresetConvertsToProRes() throws {
        let source = try fixture("av-basic.mp4")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1180x780"])
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }
        let preset = app.popUpButtons["presetPicker"]
        XCTAssertTrue(preset.waitForExistence(timeout: 5))
        preset.click()
        app.menuItems["Editing MOV"].click()
        wait(10, "file name follows the preset") { (app.textFields["outputFileName"].value as? String)?.hasSuffix(".mov") == true }
        XCTAssertEqual(app.popUpButtons["formatPicker"].value as? String, "MOV")
        attach(app, "m4-editing-mov-settings")
        convert.click()
        wait(120, "conversion completes") { self.status(app).contains("Completed") }
        XCTAssertEqual(outputFiles(), ["av-basic-converted.mov"])
    }

    // MARK: M5 editing and preview

    /// Previews go to a private cache beside (not inside) the checked output folder.
    private var previewArguments: [String] {
        ["-VCPreviewCache", outputDirectory.deletingLastPathComponent().appending(path: outputDirectory.lastPathComponent + "-previews").path(percentEncoded: false),
         "-inspectorSectionExpanded.Edits", "YES"]
    }

    /// A click that lands while SwiftUI is re-rendering the field can leave it without keyboard
    /// focus (one failure in three full runs); click again until it has focus before typing.
    @MainActor func testMultipleSelectionRemovesSeveralSources() throws {
        let names = ["av-basic.mp4", "av-sync.mp4", "long-av.mp4", "vfr.mkv"]
        let app = launch(try names.flatMap { ["-VCImport", try fixture($0)] } + ["-VCWindowSize", "1180x780"])
        let rows = app.descendants(matching: .any).matching(identifier: "sourceRow")
        wait(10, "all four sources are listed") { rows.count == 4 }
        @MainActor func row(_ index: Int) -> XCUIElement { rows.element(boundBy: index) }

        // ⇧-click selects the range; ⌘-click takes one row back out of it.
        row(0).click()
        XCUIElement.perform(withKeyModifiers: .shift) { row(2).click() }
        XCTAssertTrue(app.staticTexts["3 Videos Selected"].waitForExistence(timeout: 5), "⇧-click selects rows 0 through 2")
        XCUIElement.perform(withKeyModifiers: .command) { row(1).click() }
        XCTAssertTrue(app.staticTexts["2 Videos Selected"].waitForExistence(timeout: 5), "⌘-click deselects the middle row")
        attach(app, "multi-select-two-sources")

        // An unselected row's menu acts on that row alone.
        row(3).rightClick()
        XCTAssertTrue(app.menuItems["Remove from List"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.menuItems["Remove 2 Items from List"].exists)
        app.typeKey(.escape, modifierFlags: [])

        // A selected row's menu acts on the whole selection.
        row(0).rightClick()
        app.menuItems["Remove 2 Items from List"].click()
        wait(5, "the two selected sources are removed") { rows.count == 2 }
        XCTAssertTrue(row(0).label.contains("av-sync.mp4"), "row 0 reads '\(row(0).label)'")
        XCTAssertTrue(row(1).label.contains("vfr.mkv"), "row 1 reads '\(row(1).label)'")

        // Delete removes every selected source.
        row(0).click()
        XCUIElement.perform(withKeyModifiers: .command) { row(1).click() }
        XCTAssertTrue(app.staticTexts["2 Videos Selected"].waitForExistence(timeout: 5))
        app.typeKey(.delete, modifierFlags: [])
        wait(5, "Delete removes both selected sources") { rows.count == 0 }
    }

    @MainActor private func replaceText(_ field: XCUIElement, with text: String) {
        for _ in 0..<3 {
            field.click()
            if (field.value(forKey: "hasKeyboardFocus") as? Bool) == true { break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text + "\n")
    }

    @MainActor private func outputSize(_ app: XCUIApplication) -> String {
        text(app.descendants(matching: .any)["outputDimensionsLabel"].firstMatch)
    }

    @MainActor private func choosePreviewMode(_ mode: String, in app: XCUIApplication) {
        let segment = app.radioButtons[mode].exists ? app.radioButtons[mode] : app.buttons[mode]
        XCTAssertTrue(segment.waitForExistence(timeout: 5), "the Source/Edited control is reachable")
        segment.click()
    }

    @MainActor private func editedStill(_ app: XCUIApplication) -> XCUIElement {
        app.images.matching(NSPredicate(format: "label BEGINSWITH 'Edited frame'")).firstMatch
    }

    @MainActor func testTrimRotateCropUndoAndConvert() throws {
        let source = try fixture("av-basic.mp4")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1180x780"] + previewArguments)
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }

        // Trim by typing exact times (keyboard alternative to the playhead buttons).
        choosePreviewMode("Source", in: app)
        replaceText(app.textFields["trimStartField"], with: "0.5")
        replaceText(app.textFields["trimEndField"], with: "1.5")
        wait(5, "length reflects the trim") { app.staticTexts["Length 0:01.000"].exists }

        // Rotate, then undo and redo it with the standard shortcuts.
        wait(5, "output size shown") { self.outputSize(app).contains("320 × 240") }
        app.buttons["rotateRightButton"].click()
        wait(5, "rotation swaps the output size") { self.outputSize(app).contains("240 × 320") }
        app.windows["workspace"].typeKey("z", modifierFlags: .command)
        wait(5, "⌘Z undoes the rotation") { self.outputSize(app).contains("320 × 240") }
        app.windows["workspace"].typeKey("z", modifierFlags: [.command, .shift])
        wait(5, "⇧⌘Z redoes it") { self.outputSize(app).contains("240 × 320") }

        // Numeric crop (keyboard alternative to dragging): width 200 → rotated output 240 × 200.
        replaceText(app.textFields["cropWidthField"], with: "200")
        wait(5, "crop changes the output size") { self.outputSize(app).contains("240 × 200") }
        app.windows["workspace"].typeKey("z", modifierFlags: .command)
        wait(5, "⌘Z undoes the crop") { self.outputSize(app).contains("240 × 320") }
        app.windows["workspace"].typeKey("z", modifierFlags: [.command, .shift])
        wait(5, "⇧⌘Z redoes the crop") { self.outputSize(app).contains("240 × 200") }

        // Trim undo: shorten the end, undo, redo.
        choosePreviewMode("Source", in: app)
        replaceText(app.textFields["trimEndField"], with: "1")
        wait(5, "the shorter trim applies") { app.staticTexts["Length 0:00.500"].exists }
        app.windows["workspace"].typeKey("z", modifierFlags: .command)
        wait(5, "⌘Z undoes the trim change") { app.staticTexts["Length 0:01.000"].exists }
        app.windows["workspace"].typeKey("z", modifierFlags: [.command, .shift])
        wait(5, "⇧⌘Z redoes it") { app.staticTexts["Length 0:00.500"].exists }

        // Resize undo: Custom size with the aspect lock, then undo and redo the width.
        let size = app.popUpButtons["sizePicker"]
        size.click()
        app.menuItems["Custom"].click()
        replaceText(app.textFields["resizeWidthField"], with: "120")
        wait(5, "aspect-locked resize") { self.outputSize(app).contains("120 × 100") }
        app.windows["workspace"].typeKey("z", modifierFlags: .command)
        wait(5, "⌘Z undoes the resize") { self.outputSize(app).contains("240 × 200") }
        app.windows["workspace"].typeKey("z", modifierFlags: [.command, .shift])
        wait(5, "⇧⌘Z redoes the resize") { self.outputSize(app).contains("120 × 100") }

        choosePreviewMode("Edited", in: app)
        XCTAssertFalse(app.textFields["trimStartField"].isEnabled)
        XCTAssertFalse(app.textFields["trimEndField"].isEnabled)
        XCTAssertFalse(app.buttons["clearTrimButton"].isEnabled)
        wait(30, "an edited still appears") { self.editedStill(app).exists }
        Thread.sleep(forTimeInterval: 0.5)
        attach(app, "m5-edited-still")

        convert.click()
        wait(60, "conversion completes") { self.status(app).contains("Completed") }
        XCTAssertEqual(outputFiles(), ["av-basic-converted.mp4"])
        attach(app, "m5-edited-completed")
    }

    @MainActor func testEditedSamplePlaysAndClosesOnEdit() throws {
        let source = try fixture("av-basic.mp4")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1180x780"] + previewArguments)
        wait(60, "Convert is enabled") { app.buttons["convertButton"].isEnabled }
        choosePreviewMode("Edited", in: app)
        let play = app.buttons["playSampleButton"]
        wait(10, "sample button enabled") { play.exists && play.isEnabled }
        play.click()
        let close = app.buttons["closeSampleButton"]
        wait(60, "the sample is ready and playing") { close.exists }
        attach(app, "m5-edited-sample")
        // An edit makes the sample obsolete: it is closed rather than shown as the new result.
        app.buttons["rotateLeftButton"].click()
        wait(5, "the sample closes after an edit") { !close.exists }
        wait(30, "the edited still for the new edit appears") { self.editedStill(app).exists }
        XCTAssertEqual(outputFiles(), [], "previews never write to the destination")
    }

    @MainActor func testUnplayableSourceShowsFFmpegStillsAndConverts() throws {
        let source = try fixture("vfr.mkv")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1180x780"] + previewArguments)
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }
        let still = app.images.matching(NSPredicate(format: "label BEGINSWITH 'Source frame'")).firstMatch
        wait(30, "an FFmpeg still stands in for playback") { still.exists }
        XCTAssertTrue(app.staticTexts["This video can't be played here. Showing still frames."].exists)
        attach(app, "m5-unplayable-source")
        convert.click()
        wait(60, "conversion completes") { self.status(app).contains("Completed") }
        XCTAssertEqual(outputFiles(), ["vfr-converted.mp4"])
    }

    /// Changing the format must not move the inspector (owner report, 2026-11-09: choosing WebM
    /// widened it by 14.5 pt for good). The cause was the segmented Rate control (275 pt) not fitting
    /// its 262 pt row: any later layout pass, such as a format change or editing the file name,
    /// widened the inspector to fit it.
    @MainActor func testChangingFormatKeepsTheInspectorWidth() throws {
        let source = try fixture("av-basic.mp4")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1180x780"])
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }
        // The section header's position tracks the column and its margins.
        let rate = app.staticTexts["Output"].firstMatch
        XCTAssertTrue(rate.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        let before = rate.frame
        @MainActor func assertUnmoved(_ after: String) {
            XCTAssertEqual(rate.frame.minX, before.minX, accuracy: 0.5, "inspector moved after \(after)")
            XCTAssertEqual(rate.frame.width, before.width, accuracy: 0.5, "inspector resized after \(after)")
        }
        let fileName = app.textFields["outputFileName"]
        replaceText(fileName, with: "a-much-longer-file-name-than-the-inspector-can-show.mp4")
        Thread.sleep(forTimeInterval: 1)
        attach(app, "layout-long-file-name")
        assertUnmoved("typing a long file name")
        replaceText(fileName, with: "av-basic-converted.mp4")
        let format = app.popUpButtons["formatPicker"]
        for (name, suffix) in [("WebM", ".webm"), ("MP4", ".mp4"), ("MKV", ".mkv"), ("MOV", ".mov")] {
            format.click()
            app.menuItems[name].click()
            wait(10, "file name follows \(name)") { (fileName.value as? String)?.hasSuffix(suffix) == true }
            Thread.sleep(forTimeInterval: 1)
            attach(app, "layout-format-\(name.lowercased())")
            assertUnmoved("choosing \(name)")
        }
    }

    /// D21: File Info shows what the source holds; the audio channels and bitrate reach the plan.
    @MainActor func testFileInfoAndAudioOptions() throws {
        let source = try fixture("av-basic.mp4")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1180x780"])
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }

        let panes = app.descendants(matching: .any)["inspectorPanePicker"].firstMatch
        XCTAssertTrue(panes.waitForExistence(timeout: 5))
        let fileInfo = app.radioButtons["File Info"].exists ? app.radioButtons["File Info"] : app.buttons["File Info"]
        fileInfo.click()
        let videoCodec = app.descendants(matching: .any)["fileInfoVideoCodec"].firstMatch
        XCTAssertTrue(videoCodec.waitForExistence(timeout: 5), "File Info pane")
        XCTAssertTrue(text(videoCodec).contains("H.264"), text(videoCodec))
        XCTAssertTrue(text(app.descendants(matching: .any)["fileInfoAudioChannels"].firstMatch).contains("Mono"))
        // The fixture's exact bitrate depends on the FFmpeg that made it (94 or 97 kb/s so far).
        let bitrate = text(app.descendants(matching: .any)["fileInfoAudioBitrate"].firstMatch)
        XCTAssertNotNil(bitrate.range(of: #"\b9\d kb/s"#, options: .regularExpression), bitrate)
        attach(app, "d21-file-info")

        let settings = app.radioButtons["Settings"].exists ? app.radioButtons["Settings"] : app.buttons["Settings"]
        settings.click()
        let channels = app.popUpButtons["audioChannelsPicker"]
        XCTAssertTrue(channels.waitForExistence(timeout: 5))
        XCTAssertEqual(channels.value as? String, "Original (Mono)")
        channels.click()
        app.menuItems["Stereo"].click()
        replaceText(app.textFields["audioBitrateField"], with: "96")
        wait(5, "the audio output follows") {
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'AAC · 96 kb/s · Stereo' OR value CONTAINS 'AAC · 96 kb/s · Stereo'")).count > 0
        }
        attach(app, "d21-audio-options")
    }

    @MainActor func testEditingStateAtMinimumSize() throws {
        let source = try fixture("portrait-rotation.mp4")
        let app = launch(["-VCImport", source, "-VCOutputDirectory", outputDirectory.path(percentEncoded: false), "-VCWindowSize", "1000x680"])
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }
        Thread.sleep(forTimeInterval: 1.5)
        attach(app, "m3-editing-minimum")
    }
}

/// M3 close/quit behavior (specification section 4.3).
final class AppLifecycleUITests: VCUITestCase {
    @MainActor private func startLongConversion() throws -> XCUIApplication {
        guard let fixtures = ProcessInfo.processInfo.environment["VC_FIXTURES"],
              FileManager.default.fileExists(atPath: fixtures + "/long-av.mp4") else {
            throw XCTSkip("long-av fixture unavailable")
        }
        // The slower HEVC preset, so the work is still running when the test quits (H.264 finishes
        // the 60 s clip in about 5 s).
        let app = launch(["-VCImport", fixtures + "/long-av.mp4"] + outputArguments)
        let convert = app.buttons["convertButton"]
        wait(60, "Convert is enabled") { convert.exists && convert.isEnabled }
        app.popUpButtons["presetPicker"].click()
        app.menuItems["Smaller HEVC"].click()
        convert.click()
        XCTAssertTrue(app.buttons["cancelConversionButton"].waitForExistence(timeout: 30))
        return app
    }

    @MainActor func testClosingTheWindowKeepsConvertingUntilDone() throws {
        let app = try startLongConversion()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(app.windows["workspace"].waitForExistence(timeout: 2), "window closed")
        XCTAssertEqual(app.state, .runningForeground, "the app stays alive with the window closed")
        wait(180, "the conversion finished and published while the window was closed") { self.outputFiles() == ["long-av-converted.mp4"] }
        app.terminate()
    }

    @MainActor func testQuitAsksFirstAndKeepConvertingKeepsTheJob() throws {
        let app = try startLongConversion()
        app.typeKey("q", modifierFlags: .command)
        let alert = app.dialogs.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "quitting with active work asks first")
        // Capture only the alert: never the whole screen, which shows the person's other apps.
        attach(alert, "m3-quit-confirmation")
        alert.buttons["Keep Converting"].click()
        XCTAssertEqual(app.state, .runningForeground, "Keep Converting keeps the app running")
        // The job was not canceled: it runs to a published file.
        wait(180, "the conversion runs to a published file") { self.outputFiles() == ["long-av-converted.mp4"] }
        app.terminate()
    }

    @MainActor func testCancelConversionAndQuitLeavesNothingBehind() throws {
        let app = try startLongConversion()
        app.typeKey("q", modifierFlags: .command)
        let alert = app.dialogs.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Cancel Conversion and Quit"].click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "the app quits after its child has exited")
        XCTAssertEqual(outputFiles(), [], "no partial output or staging directory is left behind")
    }
}
