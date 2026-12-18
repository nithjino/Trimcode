import ConversionCore
import Foundation
import Synchronization
import Testing
@testable import ConversionRuntime

/// Accessory preparation failure boundaries (code review R08): a failure or cancellation at any
/// stage leaves no new file, every path is reported before it is created, and files that were
/// already there are left alone.
@Suite("Accessory staging")
struct AccessoryStagingTests {
    let runner = ProcessRunner()

    static func captionLayer(width: Int = 64, height: Int = 36) -> OverlayLayer {
        let json = #"{"content":{"caption":{"index":0}},"x":0,"y":0,"width":\#(width),"height":\#(height),"opacity":1}"#
        return try! JSONDecoder().decode(OverlayLayer.self, from: Data(json.utf8))
    }

    static func timeline(burnIn: Bool) -> TimelinePlan {
        TimelinePlan(segments: [TimeRange(start: .zero, end: .seconds(1))!], speed: Rational(1, 1)!, reverse: false, audio: .none,
                     fadeIn: nil, fadeOut: nil, fadeAudio: false, editedDuration: .seconds(1), duration: .seconds(1),
                     holdLastFrame: nil, trimsVideo: false, overlays: [captionLayer()],
                     burnIn: burnIn ? PreviewServiceTests.burnIn(track: 2) : nil)
    }

    func files(_ directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
    }

    /// The review's reproduction: a caption renders, then subtitle extraction fails.
    @Test func aLaterStageFailureRemovesTheRenderedCaption() async throws {
        let scratch = try Scratch()
        let reported = Mutex<[String]>([])
        let result = await AccessoryStaging.prepare(Self.timeline(burnIn: true), captions: [Caption(text: "Hello")],
                                                    sourcePath: scratch.path("source.mkv"), subtitle: nil, into: scratch.directory,
                                                    ffmpegPath: "/usr/bin/false", runner: runner, willCreate: { path in
            reported.withLock { $0.append(path) }
            return true
        })
        guard case .failure(.failed) = result else {
            Issue.record("expected the extraction to fail, got \(result)")
            return
        }
        #expect(files(scratch.directory).isEmpty, "no new residue: \(files(scratch.directory))")
        let paths = reported.withLock { $0 }
        #expect(paths.count == 2 && paths[0].hasSuffix(".png") && paths[1].hasSuffix("/subtitles.srt"),
                "each path was reported before it was created: \(paths)")
    }

    @Test func filesThatAlreadyExistedSurviveAFailure() async throws {
        let scratch = try Scratch()
        let captions = [Caption(text: "Kept")]
        guard case .success(let first) = await AccessoryStaging.prepare(Self.timeline(burnIn: false), captions: captions,
                                                                        sourcePath: scratch.path("source.mkv"), subtitle: nil,
                                                                        into: scratch.directory, ffmpegPath: "/usr/bin/false", runner: runner) else {
            Issue.record("captions alone prepare")
            return
        }
        let result = await AccessoryStaging.prepare(Self.timeline(burnIn: true), captions: captions, sourcePath: scratch.path("source.mkv"),
                                                    subtitle: nil, into: scratch.directory, ffmpegPath: "/usr/bin/false", runner: runner)
        guard case .failure = result else {
            Issue.record("expected failure")
            return
        }
        #expect(files(scratch.directory) == first.files.map { ($0 as NSString).lastPathComponent },
                "the earlier caption (a shared preview entry) stays")
    }

    @Test func anOwnerThatCannotRecordAPathStopsPreparationBeforeItIsCreated() async throws {
        let scratch = try Scratch()
        let result = await AccessoryStaging.prepare(Self.timeline(burnIn: true), captions: [Caption(text: "Hello")],
                                                    sourcePath: scratch.path("source.mkv"), subtitle: nil, into: scratch.directory,
                                                    ffmpegPath: "/usr/bin/true", runner: runner,
                                                    willCreate: { path in !path.hasSuffix(".srt") })
        guard case .failure(.failed(let message)) = result else {
            Issue.record("expected failure, got \(result)")
            return
        }
        #expect(message.contains("couldn't record"))
        #expect(files(scratch.directory).isEmpty)
    }

    @Test func cancellationDuringExtractionStopsTheHelperAndLeavesNothing() async throws {
        let scratch = try Scratch()
        let slow = try scratch.script("slow-ffmpeg", "for last; do :; done\nprintf x > \"${last#file:}\"\nsleep 5 & wait $!")
        let runner = runner
        let timeline = Self.timeline(burnIn: true)
        let directory = scratch.path("prepared")
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let source = scratch.path("source.mkv")
        let task = Task {
            await AccessoryStaging.prepare(timeline, captions: [Caption(text: "Hello")], sourcePath: source, subtitle: nil,
                                           into: directory, ffmpegPath: slow, runner: runner)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while runner.liveProcessIDs.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let started = ContinuousClock.now
        task.cancel()
        guard case .failure = await task.value else {
            Issue.record("canceled preparation fails")
            return
        }
        #expect(ContinuousClock.now - started < .seconds(4), "the helper was stopped, not waited for")
        #expect(runner.liveProcessIDs.isEmpty)
        #expect(files(directory).isEmpty, "the partial subtitle file and the caption were removed: \(files(directory))")
    }

    /// Code review R07: names follow what the picture depends on, so an identical request draws
    /// and encodes nothing, and text or geometry changes draw again.
    @Test func identicalCaptionsAreNotDrawnAgain() throws {
        let scratch = try Scratch()
        let timeline = Self.timeline(burnIn: false)
        let first = try #require(CaptionRenderer.render(timeline, captions: [Caption(text: "Same")], into: scratch.directory))
        #expect(first.created.count == 1)
        let again = try #require(CaptionRenderer.render(timeline, captions: [Caption(text: "Same")], into: scratch.directory))
        #expect(again.created.isEmpty && again.files == first.files, "a cache hit draws and encodes nothing")
        let edited = try #require(CaptionRenderer.render(timeline, captions: [Caption(text: "Other")], into: scratch.directory))
        #expect(edited.created.count == 1 && edited.files != first.files)
        var larger = timeline
        larger.overlays = [Self.captionLayer(width: 128, height: 72)]
        let resized = try #require(CaptionRenderer.render(larger, captions: [Caption(text: "Same")], into: scratch.directory))
        #expect(resized.created.count == 1 && resized.files != first.files)
        #expect(CaptionRenderer.fileName(Caption(text: "Same", interval: TimeRange(start: .zero, end: .seconds(1))), index: 0, width: 64, height: 36)
                == CaptionRenderer.fileName(Caption(text: "Same"), index: 0, width: 64, height: 36),
                "the interval is graph timing, not part of the picture")
    }
}
