@testable import ConversionCore
import Foundation
import Testing
@testable import ConversionRuntime

/// Preview generation rules (specification section 10) with a fake FFmpeg: one active
/// generation, obsolete work canceled, cache keyed by inputs, bounded eviction, failures leave
/// nothing behind. Real-FFmpeg stills and samples are in `EditingIntegrationTests`.
@Suite("Preview service")
struct PreviewServiceTests {
    let runner = ProcessRunner()
    let toolchain = ToolchainFingerprint(
        ffmpeg: ToolFingerprint(kind: .ffmpeg, resolvedPath: "/fake/ffmpeg", device: 1, inode: 2, size: 3, modificationTimeNanoseconds: 4, versionText: "9.0.2"),
        ffprobe: ToolFingerprint(kind: .ffprobe, resolvedPath: "/fake/ffprobe", device: 1, inode: 5, size: 6, modificationTimeNanoseconds: 7, versionText: "9.0.2")
    )

    /// A fake FFmpeg: `$1` is a tag logged at start and end; `slow` sleeps, `fail` exits 1;
    /// the last argument is `file:<output>`, which receives `$2` bytes. Cancellation sends SIGINT
    /// first (FFmpeg's graceful stop), so the trap covers INT as well as TERM.
    /// The trap comes before the start line, because the tests cancel as soon as they see that line.
    func fakeFFmpeg(_ scratch: Scratch) throws -> String {
        try scratch.script("ffmpeg", """
            log='\(scratch.path("log"))'
            for last; do :; done
            out="${last#file:}"
            trap 'echo "end $1" >> "$log"; exit 130' INT TERM
            echo "start $1" >> "$log"
            if [ "$1" = slow ]; then sleep 5 & wait $!; fi
            if [ "$1" = fail ]; then echo "first line" >&2; echo "the real reason" >&2; exit 1; fi
            head -c "$2" /dev/zero > "$out"
            echo "end $1" >> "$log"
            """)
    }

    func request(_ scratch: Scratch, ffmpeg: String, kind: PreviewService.Kind = .still, tag: String, bytes: Int = 8,
                 source: SourceIdentity? = nil) throws -> PreviewService.Request {
        let identity = try source ?? MediaInspector.identity(of: ffmpeg) // Any existing file serves as the "source".
        return PreviewService.Request(kind: kind, ffmpegPath: ffmpeg, toolchain: toolchain, source: identity) { output in
            [tag, String(bytes), "file:" + output]
        }
    }

    func log(_ scratch: Scratch) -> [String] {
        ((try? String(contentsOfFile: scratch.path("log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func contents(_ directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []).sorted()
    }

    @Test func aNewerRequestCancelsTheOlderOneFirst() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"))
        let slow = try request(scratch, ffmpeg: ffmpeg, tag: "slow")
        let older = Task { try await service.generate(slow) }
        // Wait until the slow child is running.
        let deadline = ContinuousClock.now + .seconds(5)
        while !log(scratch).contains("start slow"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let newer = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "fast"))

        await #expect(throws: PreviewError.canceled) { try await older.value }
        #expect(FileManager.default.fileExists(atPath: newer.path(percentEncoded: false)))
        // One generation at a time: the old child ended before the new one started.
        #expect(log(scratch) == ["start slow", "end slow", "start fast", "end fast"])
        #expect(!contents(service.directory).contains { $0.contains(".partial-") })
        await runner.waitForAll()
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func cancelingTheCallerStopsTheChild() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"))
        let slow = try request(scratch, ffmpeg: ffmpeg, tag: "slow")
        let task = Task { try await service.generate(slow) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !log(scratch).contains("start slow"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        await #expect(throws: PreviewError.canceled) { try await task.value }
        #expect(log(scratch) == ["start slow", "end slow"])
        #expect(contents(service.directory).isEmpty, "no partial or finished file")
    }

    @Test func identicalRequestsHitTheCacheAndDifferentInputsDoNot() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"))
        let first = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "a"))
        let again = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "a"))
        #expect(first == again)
        #expect(log(scratch).filter { $0.hasPrefix("start") }.count == 1)
        // Different arguments (an edit) or another tool fingerprint produce a new file.
        let edited = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "b"))
        #expect(edited != first)
        var otherTools = try request(scratch, ffmpeg: ffmpeg, tag: "a")
        otherTools.toolchain.ffmpeg.versionText = "9.1"
        #expect(try await service.generate(otherTools) != first)
    }

    @Test func failuresReportFFmpegsLastLineAndLeaveNothing() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"))
        await #expect(throws: PreviewError.failed("the real reason")) {
            try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "fail"))
        }
        // An empty result is a failure too.
        await #expect(throws: PreviewError.self) {
            try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "empty", bytes: 0))
        }
        #expect(contents(service.directory).isEmpty)
    }

    @Test func aChangedSourceIsNotPreviewed() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"))
        var stale = try MediaInspector.identity(of: ffmpeg)
        stale.size += 1
        await #expect(throws: PreviewError.sourceChanged) {
            try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "a", source: stale))
        }
        #expect(log(scratch).isEmpty)
    }

    @Test func theCacheIsBoundedAndKeepsWhatMayBeOnScreen() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"), limitBytes: 20)
        let sample = try await service.generate(try request(scratch, ffmpeg: ffmpeg, kind: .sample, tag: "s", bytes: 8))
        let first = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "1", bytes: 8))
        try await Task.sleep(for: .milliseconds(20)) // Distinct modification times.
        let second = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "2", bytes: 8))
        // 24 bytes > 20: the oldest unpinned file (the first still) goes; the latest still and sample stay.
        #expect(!FileManager.default.fileExists(atPath: first.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: second.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: sample.path(percentEncoded: false)))
        #expect(await service.usage() == 16)

        let third = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "3", bytes: 4))
        #expect(await service.clear() == 8, "clearing removes the earlier still only")
        #expect(Set(contents(service.directory)) == [third.lastPathComponent, sample.lastPathComponent])
    }

    @Test func leftoverPartialFilesAreRemovedAtStart() throws {
        let scratch = try Scratch()
        let directory = scratch.root.appending(path: "cache")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let hash = String(repeating: "ab", count: 32)
        try Data("x".utf8).write(to: directory.appending(path: "\(hash).partial-1.png"))
        try Data("x".utf8).write(to: directory.appending(path: "abc.partial-1.png")) // Not the cache's: kept.
        try Data("x".utf8).write(to: directory.appending(path: "abc.png"))
        let service = PreviewService(runner: runner, directory: directory)
        #expect(Set(contents(service.directory)) == ["abc.partial-1.png", "abc.png"])
    }

    /// A cache folder pointed at a folder with other videos and pictures never deletes them.
    @Test func clearingTouchesOnlyTheCachesOwnFiles() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        let directory = scratch.root.appending(path: "cache")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("holiday".utf8).write(to: directory.appending(path: "holiday.mp4"))
        let assets = scratch.root.appending(path: "PreviewAssets/Projects", directoryHint: .isDirectory)
        let hexNamed = scratch.root.appending(path: "PreviewAssets/cafe", directoryHint: .isDirectory) // Hex, but not 16 digits.
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hexNamed, withIntermediateDirectories: true)
        let service = PreviewService(runner: runner, directory: directory)
        let earlier = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "1", bytes: 8))
        let latest = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "2", bytes: 4)) // Pinned: may be on screen.
        #expect(await service.clear() == 8)
        #expect(Set(contents(directory)) == ["holiday.mp4", latest.lastPathComponent])
        #expect(!FileManager.default.fileExists(atPath: earlier.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: assets.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: hexNamed.path(percentEncoded: false)))
    }

    // MARK: Request ownership (code review R04)

    /// A timeline that burns in embedded subtitle track `track` (preparation extracts it first).
    func burnInTimeline(track: Int = 2) -> TimelinePlan {
        TimelinePlan(segments: [TimeRange(start: .zero, end: .seconds(1))!], speed: Rational(1, 1)!, reverse: false, audio: .none,
                     fadeIn: nil, fadeOut: nil, fadeAudio: false, editedDuration: .seconds(1), duration: .seconds(1),
                     holdLastFrame: nil, trimsVideo: false, burnIn: Self.burnIn(track: track))
    }

    /// `BurnInPlan` has no public initializer: decode one, as a saved plan would be.
    static func burnIn(track: Int) -> BurnInPlan {
        let json = #"{"source":{"embedded":{"streamIndex":\#(track),"codecName":"subrip"}},"stagedName":"subtitles.srt","fontAttachments":[],"normalizationFilterCount":0}"#
        return try! JSONDecoder().decode(BurnInPlan.self, from: Data(json.utf8))
    }

    @Test func accessoryPreparationIsPartOfTheGenerationAndIsCanceledByANewerRequest() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        // Subtitle extraction (`-hide_banner …`) is slow; it must be inside the one active generation.
        let extracting = try scratch.script("extracting-ffmpeg", """
            log='\(scratch.path("log"))'
            trap 'echo "end extract" >> "$log"; exit 130' INT TERM
            echo "start extract" >> "$log"
            sleep 5 & wait $!
            echo "end extract" >> "$log"
            """)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"))
        let source = try MediaInspector.identity(of: ffmpeg)
        let extraction = PreviewService.Request(kind: .still, ffmpegPath: extracting, toolchain: toolchain, source: source,
                                                accessories: .init(timeline: burnInTimeline(), captions: [])) { output, _ in
            ["never", "8", "file:" + output]
        }
        let older = Task { try await service.generate(extraction) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !log(scratch).contains("start extract"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let newer = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "fast"))

        await #expect(throws: PreviewError.canceled) { try await older.value }
        #expect(FileManager.default.fileExists(atPath: newer.path(percentEncoded: false)))
        #expect(log(scratch) == ["start extract", "end extract", "start fast", "end fast"],
                "the extraction stopped before the newer generation started, and its generation never ran")
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func aRequestWhoseCallerWasCanceledNeverCancelsNewerWork() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"))
        let slow = try request(scratch, ffmpeg: ffmpeg, tag: "slow")
        let current = Task { try await service.generate(slow) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !log(scratch).contains("start slow"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let stale = try request(scratch, ffmpeg: ffmpeg, tag: "stale")
        let obsolete = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.generate(stale)
        }
        await #expect(throws: PreviewError.canceled) { try await obsolete.value }
        let url = try await current.value
        #expect(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)), "the newer request completed")
        #expect(!log(scratch).contains("start stale"))
    }

    @Test func identicallyNumberedTracksOfDifferentVideosGetSeparateAssetFolders() throws {
        let scratch = try Scratch()
        let one = scratch.path("one.mkv"), two = scratch.path("two.mkv")
        try Data("1".utf8).write(to: URL(filePath: one))
        try Data("22".utf8).write(to: URL(filePath: two))
        let base = scratch.root.appending(path: "assets")
        let first = try #require(AccessoryStaging.previewDirectory(base: base, timeline: burnInTimeline(), captions: [],
                                                                   source: try MediaInspector.identity(of: one)))
        let second = try #require(AccessoryStaging.previewDirectory(base: base, timeline: burnInTimeline(), captions: [],
                                                                    source: try MediaInspector.identity(of: two)))
        #expect(first != second)
        let again = try #require(AccessoryStaging.previewDirectory(base: base, timeline: burnInTimeline(), captions: [],
                                                                   source: try MediaInspector.identity(of: one)))
        #expect(again == first, "the same content reuses its folder")
    }

    @Test func previewAssetsFollowCaptionAppearanceAndIgnoreImageMotion() throws {
        let scratch = try Scratch()
        let path = try fakeFFmpeg(scratch)
        let source = try MediaInspector.identity(of: path)
        let base = scratch.root.appending(path: "assets")
        var timeline = burnInTimeline()
        timeline.overlays = [
            OverlayLayer(content: .caption(index: 0), x: 0, y: 0, width: 320, height: 240, opacity: 1, interval: nil),
            OverlayLayer(content: .image(source: source), x: 0, y: 0, width: 32, height: 24, opacity: 1, interval: nil),
        ]
        var caption = Caption(text: "Hello")
        let before = try #require(AccessoryStaging.previewDirectory(base: base, timeline: timeline, captions: [caption], source: source))
        timeline.overlays[1].x = 100
        timeline.overlays[1].opacity = 0.5
        caption.interval = TimeRange(start: .zero, end: .seconds(1))
        #expect(AccessoryStaging.previewDirectory(base: base, timeline: timeline, captions: [caption], source: source) == before)
        caption.text = "Changed"
        #expect(AccessoryStaging.previewDirectory(base: base, timeline: timeline, captions: [caption], source: source) != before)
    }

    @Test func samplesWaitWhileAConversionRuns() async throws {
        let scratch = try Scratch()
        let ffmpeg = try fakeFFmpeg(scratch)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"))
        let slow = try request(scratch, ffmpeg: ffmpeg, kind: .sample, tag: "slow")
        let running = Task { try await service.generate(slow) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !log(scratch).contains("start slow"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        await service.setSamplesAllowed(false)
        await #expect(throws: PreviewError.canceled) { try await running.value }
        await #expect(throws: PreviewError.failed(PreviewService.samplesBlockedMessage)) {
            try await service.generate(try request(scratch, ffmpeg: ffmpeg, kind: .sample, tag: "later"))
        }
        let still = try await service.generate(try request(scratch, ffmpeg: ffmpeg, tag: "still"))
        #expect(FileManager.default.fileExists(atPath: still.path(percentEncoded: false)), "stills stay available")
        await service.setSamplesAllowed(true)
        _ = try await service.generate(try request(scratch, ffmpeg: ffmpeg, kind: .sample, tag: "after"))
    }

    // MARK: Accessory reuse and budget (code review R07)

    /// Extraction (`-c:s`) writes `bytes` to the staged subtitle file; generation writes 8 bytes.
    func accessoryFFmpeg(_ scratch: Scratch, bytes: Int = 200) throws -> String {
        try scratch.script("accessory-ffmpeg", """
            log='\(scratch.path("log"))'
            for last; do :; done
            case " $* " in
            *" -c:s "*) echo extract >> "$log"; head -c \(bytes) /dev/zero > "${last#file:}" ;;
            *) echo generate >> "$log"; head -c 8 /dev/zero > "${last#file:}" ;;
            esac
            """)
    }

    func accessoryRequest(_ ffmpeg: String, source: SourceIdentity, track: Int = 2, tag: String,
                          captions: [Caption] = []) -> PreviewService.Request {
        var timeline = burnInTimeline(track: track)
        if !captions.isEmpty { timeline.overlays = [AccessoryStagingTests.captionLayer()] }
        return PreviewService.Request(kind: .still, ffmpegPath: ffmpeg, toolchain: toolchain, source: source,
                                      accessories: .init(timeline: timeline, captions: captions)) { output, assets in
            [tag, assets.workingDirectory ?? "", "file:" + output]
        }
    }

    @Test func scrubbingReusesPreparedAccessories() async throws {
        let scratch = try Scratch()
        let ffmpeg = try accessoryFFmpeg(scratch)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"))
        let source = try MediaInspector.identity(of: ffmpeg)
        let captions = [Caption(text: "Hello")]
        for time in ["1", "2", "3"] {
            _ = try await service.generate(accessoryRequest(ffmpeg, source: source, tag: "t\(time)", captions: captions))
        }
        #expect(log(scratch) == ["extract", "generate", "generate", "generate"], "subtitles extracted once for three scrubs")
        // A caption change is new content: its own folder, prepared again.
        _ = try await service.generate(accessoryRequest(ffmpeg, source: source, tag: "t4", captions: [Caption(text: "Changed")]))
        #expect(log(scratch).filter { $0 == "extract" }.count == 2)
    }

    @Test func accessoryFoldersCountTowardTheCacheBudget() async throws {
        let scratch = try Scratch()
        let ffmpeg = try accessoryFFmpeg(scratch, bytes: 200)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "cache"), limitBytes: 300)
        let source = try MediaInspector.identity(of: ffmpeg)
        _ = try await service.generate(accessoryRequest(ffmpeg, source: source, track: 2, tag: "a"))
        #expect(contents(service.assetsDirectory).count == 1)
        try await Task.sleep(for: .milliseconds(20)) // Distinct modification times.
        _ = try await service.generate(accessoryRequest(ffmpeg, source: source, track: 3, tag: "b"))
        // 2 × 200 bytes of subtitles + previews > 300: the older folder goes, the one just used stays.
        #expect(contents(service.assetsDirectory).count == 1)
        #expect(await service.usage() <= 300)
        #expect(await service.usage() >= 200, "accessory bytes are counted")
    }
}
