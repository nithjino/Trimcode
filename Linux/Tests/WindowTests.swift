import Adwaita
import ConversionCore
import ConversionRuntime
import Foundation
import Testing
@testable import Trimcode

/// Needs a display; the scripts give these tests a virtual one. Nothing here moves a pointer or
/// types: the tests change the model and look at the widgets, or change a widget's value.
@MainActor
private func hasDisplay() -> Bool { gtk_init_check() != 0 }

@MainActor
private func settle(_ seconds: Double = 5, until done: @MainActor () -> Bool = { false }) async {
    let end = Date.now.addingTimeInterval(seconds)
    while !done(), Date.now < end {
        while g_main_context_iteration(nil, 0) != 0 {}
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("Widgets and the model", .serialized, .enabled { await hasDisplay() })
@MainActor
struct WidgetTests {
    /// Counts what a control writes back. Showing a value must not count, or the control and the
    /// model would update each other without end.
    @MainActor
    private final class Written<Value: Equatable> {
        let model: Observed<Value>
        private(set) var count = 0
        init(_ value: Value) { model = Observed(value) }
        func set(_ value: Value) {
            count += 1
            model.value = value
        }
    }

    @Test func showingAValueWritesNothingBackAndAChoiceWritesOnce() async {
        let number = Written(30.0), on = Written(false), word = Written("a"), choice = Written(1)
        let spin = Row.number("Number", range: { 0...100 }, get: { number.model.value }, set: number.set)
        let toggle = Row.toggle("Toggle", get: { on.model.value }, set: on.set)
        let text = Row.text("Text", get: { word.model.value }, set: word.set)
        let menu = Row.choice("Menu", options: { [1, 2, 3].map { Option($0, "\($0)") } }, get: { choice.model.value }, set: choice.set)
        #expect(spin.value == 30 && menu.selectedIndex == 0)

        (number.model.value, on.model.value, word.model.value, choice.model.value) = (40, true, "b", 3)
        await settle(2) { spin.value == 40 && toggle.active && text.text == "b" && menu.selectedIndex == 2 }
        #expect(spin.value == 40 && toggle.active && text.text == "b" && menu.selectedIndex == 2)
        #expect(number.count == 0 && on.count == 0 && word.count == 0 && choice.count == 0)

        spin.value = 50
        toggle.active = false
        text.text = "c"
        menu.selected = 1
        await settle(0.1)
        #expect(number.model.value == 50 && !on.model.value && word.model.value == "c" && choice.model.value == 2)
        // Replacing text is a removal and an insertion.
        #expect(number.count == 1 && on.count == 1 && word.count <= 2 && choice.count == 1)
    }

    @Test func aRemovedWidgetStopsFollowing() async {
        let model = Observed(1)
        var seen = 0
        let box = Box()
        box.append(Label("").following { _ in
            _ = model.value
            seen += 1
        })
        box.removeAll()
        await settle(0.1)
        let before = seen
        model.value = 2
        await settle(0.1)
        #expect(seen == before)
    }
}

/// Every screen, built from real files and real conversions, with a picture of each for a person
/// to look at. Needs FFmpeg and the fixtures: `scripts/test-integration.sh`.
@Suite("Screens", .serialized, .enabled(if: ProcessInfo.processInfo.environment["VC_FFMPEG"] != nil),
       .enabled { await hasDisplay() })
@MainActor
struct ScreenTests {
    private let environment = ProcessInfo.processInfo.environment

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "trimcode-screens-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "out"), withIntermediateDirectories: true)
        return folder
    }

    private func open(_ files: [String], in folder: URL, size: String) async throws -> (Application, MainWindow) {
        let fixtures = environment["VC_FIXTURES"] ?? URL(filePath: #filePath).appending(path: "../../../artifacts/fixtures").standardizedFileURL.path
        var arguments = ["trimcode", "-VCSupportDirectory", folder.appending(path: "support").path, "-VCPreviewCache", folder.appending(path: "preview").path,
                         "-VCOutputDirectory", folder.appending(path: "out").path, "-VCWindowSize", size,
                         "-VCExplicitFFmpeg", environment["VC_FFMPEG"]!, "-VCExplicitFFprobe", environment["VC_FFPROBE"] ?? "/usr/bin/ffprobe"]
        for file in files { arguments += ["-VCImport", "\(fixtures)/\(file)"] }
        let app = Application(id: "local.videoconverter.test\(Int.random(in: 1...999_999))", flags: .nonUnique)
        app.onStartup { CSSProvider.loadGlobal(TrimcodeApp.styles) }
        try app.register()
        let window = MainWindow(app: app, model: AppModel(options: LaunchOptions.parse(arguments)))
        window.present()
        await settle(30) { window.model.toolState.snapshot != nil && window.model.workspace.sources.count == files.count && window.model.workspace.sources.allSatisfy { $0.asset != nil } }
        #expect(window.model.workspace.sources.allSatisfy { $0.asset != nil })
        return (app, window)
    }

    private func picture(_ name: String, _ window: GtkWindow, wait: Double = 1) async {
        await settle(wait)
        guard let folder = environment["TRIMCODE_SCREENSHOTS"] else { return }
        let paintable = gtk_widget_paintable_new(window.widgetPointer)
        let snapshot = gtk_snapshot_new()
        gdk_paintable_snapshot(paintable, snapshot, Double(window.width), Double(window.height))
        guard let node = gtk_snapshot_free_to_node(snapshot),
              let texture = gsk_renderer_render_texture(gtk_native_get_renderer(window.opaquePointer), node, nil) else { return }
        gdk_texture_save_to_png(texture, "\(folder)/\(name).png")
    }

    @Test func aVideoIsAddedConvertedAndListed() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, window) = try await open(["av-basic.mp4"], in: folder, size: "1320x820")
        let model = window.model
        await picture("source", window.window, wait: 3)
        try #require(model.canConvert)
        #expect(model.convertSelection() == 1)
        await settle(60) { model.jobs.history.first != nil }
        let job = try #require(model.jobs.history.first)
        guard case .completed(let output) = job.state else { Issue.record("The conversion ended as \(job.state)"); return }
        #expect(FileManager.default.fileExists(atPath: output.path))
        model.workspace.selection = .job(job.id)
        await picture("job-completed", window.window)
        await model.shutdown()
        window.window.destroy()
    }

    @Test func everySettingIsShown() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for section in ["Crop, Rotation, and Frame Rate", "Timeline", "Effects", "Fades", "Subtitles", "Captions", "Image Overlays", "Blur", "Replacement Audio", "FFmpeg Command", "Suggested Cuts"] {
            AppIdentity.defaults.set(true, forKey: "inspectorSectionExpanded.\(section)")
        }
        let (_, window) = try await open(["long-av.mp4"], in: folder, size: "1320x6400")
        let model = window.model, id = try #require(model.workspace.sources.first?.id)
        model.workspace.setEdits(id, undoName: "Everything") {
            $0.captions = [Caption(text: "Hello\nthere")]
            $0.blurs = [.centered(width: 300, height: 160)]
            $0.segments = [TimeRange(start: .zero, end: .seconds(5))!, TimeRange(start: .seconds(10), end: .seconds(20))!]
            $0.fadeIn = .seconds(1)
            $0.crop = CropRect(x: 20, y: 20, width: 600, height: 320)
            $0.resize = .width(300)
        }
        await picture("all-settings", window.window, wait: 4)
        #expect(model.analysis(for: id)?.plan != nil)
        #expect(model.workspace.undoManager?.undoActionName == "Everything")
        model.workspace.undoManager?.undo()
        await picture("all-settings-undone", window.window, wait: 1)
        #expect(model.workspace.draft(for: id)?.settings.edits.isEmpty == true)
        await model.shutdown()
        window.window.destroy()
    }

    @Test func severalVideosAndANarrowWindow() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, window) = try await open(["av-basic.mp4", "hdr-tagged.mp4", "portrait-rotation.mp4"], in: folder, size: "900x700")
        let workspace = window.model.workspace
        await picture("medium", window.window, wait: 2)
        workspace.selectedItems = Set(workspace.sources.map { .source($0.id) })
        await picture("batch", window.window)
        StyleManager.default.colorScheme = .forceDark
        let logs = LogsWindow(log: window.model.log).window()
        logs.present()
        await picture("logs-dark", logs)
        logs.destroy()
        workspace.selection = .source(workspace.sources[1].id)
        window.window.setDefaultSize(width: 420, height: 700)
        await picture("narrow-dark", window.window)
        StyleManager.default.colorScheme = .default
        Shortcuts.present(from: window.window)
        await picture("shortcuts", window.window)
        _ = window.window.visibleDialog?.close()
        await settle(1)  // libadwaita warns when a window is resized while its dialog is still closing
        window.window.setDefaultSize(width: 900, height: 700)
        SettingsDialog(model: window.model).present(from: window.window)
        await picture("settings", window.window)
        await window.model.shutdown()
        window.window.destroy()
    }

    private func convert(_ model: AppModel) async throws -> QueueJob {
        let before = model.jobs.history.count
        try #require(model.canConvert, "\(model.convertBlockedReason ?? "")")
        model.convertSelection()
        await settle(60) { model.jobs.history.count > before }
        return try #require(model.jobs.latest)
    }

    private func savedFiles(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "out").path).sorted()
    }

    @Test func everyFormatConvertsAndAnExistingFileStays() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let existing = folder.appending(path: "out/av-basic-converted.mp4")
        try Data("mine".utf8).write(to: existing)
        let (_, window) = try await open(["av-basic.mp4"], in: folder, size: "1320x820")
        let model = window.model, id = try #require(model.workspace.sources.first?.id)
        for (container, encoder) in [(ContainerID.mp4, EncoderID.libx264), (.mp4, .libx265), (.webm, .libvpxVP9), (.matroska, .libx264), (.mov, .proresKS), (.gif, .gif)] {
            model.workspace.selection = .source(id)
            model.workspace.changeContainer(id, to: container, capabilities: model.capabilities)
            if model.workspace.draft(for: id)?.settings.video.encoder != encoder { model.workspace.changeVideoEncoder(id, to: encoder) }
            let job = try await convert(model)
            guard case .completed = job.state else { Issue.record("\(container) with \(encoder) ended as \(job.state)"); continue }
            #expect(job.plan.video?.encoder == encoder)
        }
        #expect(try savedFiles(folder).count == 7)
        #expect(try Data(contentsOf: existing) == Data("mine".utf8))
        await model.shutdown()
        window.window.destroy()
    }

    @Test func cancelingAndQuittingLeaveNoFileAndTheNextLaunchSaysSo() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, window) = try await open(["long-av.mp4"], in: folder, size: "1320x820")
        let model = window.model, id = try #require(model.workspace.sources.first?.id)
        model.workspace.editDraft(id) { $0.video.speed = "veryslow" }
        func start() async throws -> QueueJob {
            model.workspace.selection = .source(id)
            try #require(model.convertSelection() == 1)
            await settle(20) { model.jobs.active.flatMap { model.jobs.progress[$0.id] } != nil }
            return try #require(model.jobs.active)
        }
        let canceled = try await start()
        #expect(model.quitQuestion != nil)
        await picture("converting", window.window, wait: 0.5)
        let target = JobController.CancellationTarget(jobID: canceled.id, attemptID: try #require(canceled.attempts.last), name: canceled.plan.outputFileName)
        model.jobs.pendingCancellation = [target] // What a request does once a conversion has run for ten seconds.
        await picture("cancel-question", window.window)
        #expect(window.window.visibleDialog != nil)
        model.jobs.cancelAttempts([target])
        await settle(20) { model.jobs.active == nil }
        #expect(try savedFiles(folder).isEmpty)

        let stopped = try await start()
        await model.shutdown()
        window.window.destroy()
        #expect(try savedFiles(folder).isEmpty)
        let (_, next) = try await open([], in: folder, size: "1320x820")
        await settle(5) { next.model.jobs.job(stopped.id) != nil }
        next.model.workspace.selection = .job(stopped.id)
        await picture("after-quitting", next.window)
        #expect(next.model.jobs.job(stopped.id).map { $0.isFinished || $0.isInterrupted } == true)
        await next.model.shutdown()
        next.window.destroy()
    }

    @Test func previewShowsCropLayersAndASampleAndIsReleased() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, window) = try await open(["video-only.mp4", "portrait-rotation.mp4"], in: folder, size: "1320x900")
        let model = window.model, workspace = model.workspace
        let phone = workspace.sources[1].id
        workspace.selection = .source(phone)
        await settle(1) { window.scope.value?.sourceID == phone }
        workspace.setCrop(phone, CropRect(x: 20, y: 40, width: 100, height: 120))
        var preview = try #require(window.scope.value?.preview)
        preview.cropEditing = true
        await settle(10) { preview.still(for: preview.currentStillKey(model: model)) != nil }
        #expect(preview.still(for: preview.currentStillKey(model: model)) != nil)
        await picture("crop", window.window)

        workspace.selection = .source(workspace.sources[0].id)
        await settle(1) { window.scope.value?.sourceID == workspace.sources[0].id }
        weak let old = preview
        preview = try #require(window.scope.value?.preview)
        await settle(3) { old == nil }
        #expect(old == nil, "The video that was shown before is still in memory")
        workspace.setEdits(workspace.sources[0].id, undoName: "Blur") { $0.blurs = [.centered(width: 200, height: 120)] }
        await settle(10) { preview.mode == .edited && preview.stillStatus(for: preview.currentStillKey(model: model)) == .ready }
        #expect(preview.mode == .edited)
        await picture("layers", window.window)
        preview.beginLayerDrag(.blur(0), model: model) // While a blur is dragged, the app draws it itself.
        await settle(10) { preview.layerDrag?.base != nil }
        #expect(preview.layerDrag?.base != nil)
        await picture("blur-dragged", window.window, wait: 0.3)
        preview.endLayerDrag(changed: false)

        // An edit made while a still loads: the older request must not change the picture.
        func blur(_ width: Int) { workspace.setEdits(workspace.sources[0].id, undoName: "Blur") { $0.blurs = [.centered(width: width, height: 120)] } }
        func status() -> PreviewModel.StillState { preview.stillStatus(for: preview.currentStillKey(model: model)) }
        func shown() -> StillImage? { preview.still(for: preview.currentStillKey(model: model)) }
        blur(100)
        await settle(5) { status() == .preparing }
        #expect(status() == .preparing)
        let before = shown()
        blur(60)
        var changedEarly = false
        await settle(10) {
            if status() == .ready { return true }
            if shown() !== before { changedEarly = true }
            return false
        }
        #expect(status() == .ready && shown() !== before && !changedEarly)

        preview.playSample(model: model)
        await settle(30) { preview.sample?.player.playbackTime.map { $0 > .zero } == true }
        #expect(preview.sample?.player.playbackTime.map { $0 > .zero } == true, "\(preview.sampleState)")
        await picture("sample", window.window, wait: 0.3)

        // Closing the window while a sample plays, and while the next one is made.
        weak let player = preview.sample?.player
        preview.playSample(model: model)
        window.window.destroy()
        await model.shutdown()
        await settle(2) { player == nil }
        #expect(preview.sample == nil && preview.sampleState == .idle && player == nil)
        let children = try FileManager.default.contentsOfDirectory(atPath: "/proc/self/task").compactMap {
            try? String(contentsOfFile: "/proc/self/task/\($0)/children", encoding: .utf8)
        }.joined()
        #expect(children.isEmpty, "still running: \(children)")
    }
}
