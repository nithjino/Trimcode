import XCTest

/// Shared scaffolding for the UI test classes: a private output folder and a private support folder
/// (queue, journals, presets) per test, so the person's own saved queue is never used, plus the
/// launch, wait, screenshot, and text helpers every class needs.
class VCUITestCase: XCTestCase {
    var outputDirectory: URL!
    var supportDirectory: URL!

    /// Launch arguments a class adds to every launch (for example its output folder and window size).
    var launchDefaults: [String] { [] }

    /// `-VCOutputDirectory` for this test's output folder.
    var outputArguments: [String] { ["-VCOutputDirectory", outputDirectory.path(percentEncoded: false)] }

    override func setUpWithError() throws {
        continueAfterFailure = false
        let temp = FileManager.default.temporaryDirectory
        outputDirectory = temp.appending(path: "VCUITest-\(UUID().uuidString)", directoryHint: .isDirectory)
        supportDirectory = temp.appending(path: "VCUISupport-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: supportDirectory)
        // WorkspaceUITests may redirect output to VCEvidence for scripts/test-ui.sh to keep.
        if outputDirectory.lastPathComponent == "VCEvidence" { return }
        try? FileManager.default.removeItem(at: outputDirectory)
    }

    func fixture(_ name: String) throws -> String {
        guard let directory = ProcessInfo.processInfo.environment["VC_FIXTURES"] else {
            throw XCTSkip("VC_FIXTURES not set (run through scripts/test-ui.sh after scripts/make-fixtures.sh)")
        }
        let path = directory + "/" + name
        guard FileManager.default.fileExists(atPath: path) else { throw XCTSkip("missing fixture \(path)") }
        return path
    }

    @MainActor func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // Argument-domain defaults leave the user's collapsed sections alone.
        let sections = ["Output", "Video", "Audio", "Edits", "Timeline", "Effects", "Fades", "Replacement Audio",
                        "Subtitles", "Captions", "Image Overlays", "Blur", "Advanced"]
        let expanded = sections.flatMap { ["-inspectorSectionExpanded.\($0)", "YES"] }
        app.launchArguments = arguments + launchDefaults
            + ["-ApplePersistenceIgnoreState", "YES", "-VCSupportDirectory", supportDirectory.path(percentEncoded: false)]
            + expanded
        app.launch()
        return app
    }

    /// A screenshot of the workspace window only: never the whole screen, which shows the person's other apps.
    @MainActor func attach(_ app: XCUIApplication, _ name: String) {
        let window = app.windows["workspace"]
        guard window.exists else { return }
        attach(window, name)
    }

    @nonobjc @MainActor func attach(_ element: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor func wait(_ timeout: TimeInterval, _ description: String, until condition: @escaping @MainActor () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in MainActor.assumeIsolated { condition() } }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, description)
    }

    /// SwiftUI may expose text as the accessibility label or value; read both.
    @MainActor func text(_ element: XCUIElement) -> String {
        guard element.exists else { return "" }
        return element.label + " " + ((element.value as? String) ?? "")
    }

    @MainActor func status(_ app: XCUIApplication) -> String {
        text(app.descendants(matching: .any)["jobStatus"].firstMatch)
    }

    func outputFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: outputDirectory.path(percentEncoded: false))) ?? []).sorted()
    }
}
