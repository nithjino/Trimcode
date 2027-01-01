import ConversionCore
import Foundation
import Testing
@testable import ConversionRuntime

/// M5 acceptance with real FFmpeg (specification section 12, M5): trims keep sync and defined
/// boundaries for CFR and VFR sources, orientation is applied once, non-square pixels keep their
/// shape, crops land where requested, and edited previews (stills and samples, including the
/// sample origin) match the exported output. Oracles are decoded frames, frame timestamps, and
/// generated flash/beep markers — never command strings or file hashes.
///
/// Run with `scripts/test-integration.sh`.
@Suite(
    "Editing integration",
    .integrationFixtures,
    .timeLimit(.minutes(10))
)
struct EditingIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()

    struct Export {
        var source: MediaAsset
        var plan: ConversionPlan
        var output: MediaAsset
        var path: String
    }

    /// Plans `edits` for a fixture (General MP4 unless changed), runs a real ConversionJob, and
    /// returns the verified output.
    func export(_ fixture: String, _ edits: EditRecipe, in scratch: Scratch,
                settings: (inout ConversionDraft.Settings) -> Void = { _ in }) async throws -> Export {
        try await export(path: PlanningFixtures.path(fixture), name: fixture, edits, in: scratch, settings: settings)
    }

    /// The same for any file, such as one a test generates.
    func export(path: String, name fixture: String, _ edits: EditRecipe, in scratch: Scratch,
                settings: (inout ConversionDraft.Settings) -> Void = { _ in }) async throws -> Export {
        let service = await toolchain()
        let snapshot = await service.validatedSnapshot()
        let source = try await MediaInspector(runner: runner).inspect(path: path, ffprobePath: tools.ffprobePath, assetID: fixture)
        var draft = ConversionDraft.make(for: source, outputDirectory: scratch.directory)
        draft.edit { $0.edits = edits; settings(&$0) }
        let outcome = Planner.plan(draft, in: Planner.Context(asset: source, toolchain: snapshot.fingerprint,
                                                              capabilities: snapshot.capabilities?.capabilities), planID: "edit")
        guard case .planned(let plan) = outcome else { throw PlanningFixtures.Failure("\(fixture) did not plan: \(outcome)") }
        let job = ConversionJob(plan: plan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1))
        guard case .completed(let published) = await job.run() else { throw PlanningFixtures.Failure("\(fixture) did not complete") }
        let output = try await MediaInspector(runner: runner).inspect(path: published.path, ffprobePath: tools.ffprobePath, assetID: "out")
        #expect(OutputVerifier.mismatches(plan.expected, actual: output).isEmpty)
        #expect(MediaInspector.isUnchanged(source.source), "the source is never modified")
        return Export(source: source, plan: plan, output: output, path: published.path)
    }

    // MARK: Oracles

    /// Presentation times of every decoded video frame.
    func frameTimes(_ path: String) async throws -> [Double] {
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffprobePath), arguments: [
            "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=best_effort_timestamp_time", "-of", "csv=p=0", "file:" + path,
        ], timeout: .seconds(60)))
        return text(result.standardOutput).split(whereSeparator: \.isNewline)
            .compactMap { Double($0.trimmingCharacters(in: CharacterSet(charactersIn: " ,\r"))) }
    }

    /// The first frame at or after `seconds` of a file, as PNG (no edits).
    func frame(_ path: String, at seconds: String, into scratch: Scratch, name: String) async throws -> String {
        let out = scratch.path(name + ".png")
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-v", "error", "-ss", seconds, "-i", "file:" + path,
                                       "-frames:v", "1", "-c:v", "png", "-f", "image2", "-update", "1", "file:" + out])
        guard result.succeeded else { throw PlanningFixtures.Failure("frame extraction failed: \(text(result.standardError))") }
        return out
    }

    /// Start times of white flashes (end of black) and of beeps (end of silence).
    func markers(_ path: String) async throws -> (flashes: [Double], beeps: [Double]) {
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-nostats", "-i", "file:" + path,
                                       "-vf", "blackdetect=d=0.03:pix_th=0.10", "-af", "silencedetect=noise=-30dB:d=0.05",
                                       "-f", "null", "-"])
        let log = text(result.standardError)
        func values(after key: String) -> [Double] {
            log.components(separatedBy: key).dropFirst().compactMap { Double($0.trimmingCharacters(in: .whitespaces).prefix { !$0.isWhitespace && $0 != "|" }) }
        }
        return (values(after: "black_end:"), values(after: "silence_end:"))
    }

    // MARK: Timeline

    @Test func trimKeepsAudioAndVideoInSyncAcrossAStreamOffset() async throws {
        let scratch = try Scratch()
        let export = try await export("av-sync", EditRecipe(trim: range("0.5", "3.5")), in: scratch)
        #expect(abs((export.output.duration?.seconds ?? 0) - 3.0) < 0.1)
        for stream in export.output.streams {
            #expect(abs((stream.duration?.seconds ?? 0) - 3.0) < 0.1, "stream \(stream.index) has the trimmed length")
        }
        // Source flashes and beeps start together at 1, 2, 3 s, with the audio stream starting
        // 0.25 s after the video. Trimmed at 0.5 s, both must start at 0.5, 1.5, 2.5 s.
        // (Markers reported at end of file are not events and are ignored.)
        let (flashes, beeps) = try await markers(export.path)
        let events = (flashes.filter { $0 < 2.9 }, beeps.filter { $0 < 2.9 })
        #expect(events.0.count == 3 && events.1.count == 3, "flashes \(flashes), beeps \(beeps)")
        for (flash, expected) in zip(events.0, [0.5, 1.5, 2.5]) { #expect(abs(flash - expected) < 0.04, "flash at \(flash)") }
        for (flash, beep) in zip(events.0, events.1) {
            #expect(abs(flash - beep) < 0.045, "beep \(beep) vs flash \(flash): audio and video stay in sync")
        }
    }

    @Test func cfrTrimStartsOnTheRequestedFrame() async throws {
        let scratch = try Scratch()
        let export = try await export("av-basic", EditRecipe(trim: range("0.5", "1.5")), in: scratch)
        let source = PlanningFixtures.path("av-basic")
        let outputFirst = try await frame(export.path, at: "0", into: scratch, name: "out-0")
        let atStart = try await frame(source, at: "0.5", into: scratch, name: "src-15")
        // Neighbors: frames 14 and 16 at 30 fps (times rounded down so the seek lands on them).
        let before = try await frame(source, at: "0.466666", into: scratch, name: "src-14")
        let after = try await frame(source, at: "0.533333", into: scratch, name: "src-16")
        let match = try await psnr(outputFirst, atStart)
        #expect(match > 30, "PSNR \(match)")
        let neighbors = (try await psnr(outputFirst, before), try await psnr(outputFirst, after))
        #expect(match > neighbors.0 + 3 && match > neighbors.1 + 3, "the first output frame is the source frame at 0.5 s, not a neighbor")
        // The end is exclusive: the frame at 1.5 s is not in the output.
        let times = try await frameTimes(export.path)
        #expect(times.count == 30, "frames 15…44 (0.5 ≤ t < 1.5), got \(times.count)")
    }

    @Test func vfrTrimKeepsExactlyTheFramesInsideTheRange() async throws {
        let scratch = try Scratch()
        let source = try await frameTimes(PlanningFixtures.path("vfr"))
        let start = 0.4, end = 1.3
        let inside = source.filter { $0 >= start - 0.0005 && $0 < end - 0.0005 }
        let export = try await export("vfr", EditRecipe(trim: range("0.4", "1.3")), in: scratch)
        let output = try await frameTimes(export.path)
        #expect(output.count == inside.count, "output \(output) vs source frames in range \(inside)")
        // Gaps are preserved (passthrough timing), shifted to the common origin.
        let sourceGaps = zip(inside, inside.dropFirst()).map { $1 - $0 }
        let outputGaps = zip(output, output.dropFirst()).map { $1 - $0 }
        for (a, b) in zip(sourceGaps, outputGaps) { #expect(abs(a - b) < 0.002) }
        #expect(output.allSatisfy { $0 >= -0.002 && $0 < end - start })
    }

    /// D27 (owner's dashcam clip, 2026-12-12): frames closer together than 1/(average rate) keep
    /// distinct timestamps through the encode, and the final decode check accepts the result.
    @Test func irregularFrameTimingSurvivesTheEncodeAndItsCheck() async throws {
        let scratch = try Scratch()
        let path = scratch.path("jittered.mp4")
        // 36 fps on average on a 1/10000 time base, each frame alternately 12 ms early or late:
        // neighbours as close as 3.8 ms, which share a tick on the 1/36 s grid.
        let make = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffmpegPath), arguments: FFmpegArguments.quietHeader + [
            "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=36:duration=4",
            "-vf", "settb=1/10000,setpts='N/36/TB+if(mod(N\\,2)\\,-0.012\\,0.012)/TB+0.012/TB'",
            "-fps_mode", "passthrough", "-enc_time_base:v", "1/10000", "-video_track_timescale", "10000",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "file:" + path,
        ]))
        try #require(make.succeeded, "\(make.standardErrorText)")
        let source = try await frameTimes(path)
        let inside = source.filter { $0 >= 1 - 0.0005 && $0 < 3 - 0.0005 }
        try #require(inside.count > 60)

        let export = try await export(path: path, name: "jittered", EditRecipe(trim: range("1", "3")), in: scratch)
        let output = try await frameTimes(export.path)
        #expect(output.count == inside.count, "every frame in the range is kept")
        #expect(Set(output).count == output.count, "no two frames share a timestamp")
    }

    @Test func explicitConstantFrameRateEvensOutFrameIntervals() async throws {
        let scratch = try Scratch()
        let export = try await export("vfr", EditRecipe(frameRate: .constant(Rational(25, 1)!)), in: scratch)
        let times = try await frameTimes(export.path)
        let gaps = zip(times, times.dropFirst()).map { $1 - $0 }
        #expect(!gaps.isEmpty && gaps.allSatisfy { abs($0 - 0.04) < 0.001 }, "\(gaps)")
    }

    // MARK: Geometry

    @Test func portraitRotatesOnceAndUserRotationComposes() async throws {
        let scratch = try Scratch()
        // Displayed upright (240×320), then turned back a quarter: the stored 320×240 picture.
        let export = try await export("portrait-rotation", EditRecipe(rotation: .clockwise90), in: scratch)
        let video = try #require(export.output.videoStreams.first?.video)
        #expect(video.width == 320 && video.height == 240 && video.orientation == .upright && !video.hasDisplayMatrix)
        let output = try await frame(export.path, at: "1", into: scratch, name: "out")
        let stored = scratch.path("stored.png")
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-v", "error", "-noautorotate", "-ss", "1",
                                       "-i", "file:" + PlanningFixtures.path("portrait-rotation"), "-frames:v", "1", "-c:v", "png", "-update", "1", "file:" + stored])
        #expect(result.succeeded)
        #expect(try await psnr(output, stored) > 30, "pixels equal the stored picture: rotation applied exactly once each way")
    }

    @Test func cropOfNonSquarePixelsUsesDisplayCoordinates() async throws {
        let scratch = try Scratch()
        let crop = CropRect(x: 107, y: 0, width: 214, height: 240) // The middle half of the 427-wide display picture.
        let export = try await export("anamorphic-sar", EditRecipe(crop: crop), in: scratch)
        let video = try #require(export.output.videoStreams.first?.video)
        #expect(video.width == 214 && video.height == 240 && video.sampleAspectRatio == Rational(1, 1)!)

        // The same region, cut by an independent path: square the pixels, then crop. The reference
        // is kept in 4:2:0 like the export (M5 finding: scaling straight to RGB for the PNG resamples
        // chroma differently, which alone scores ≈23 dB on testsrc2 even against a lossless export).
        func reference(x: Int) async throws -> String {
            let path = scratch.path("reference-\(x).png")
            let result = try await ffmpeg(["-hide_banner", "-nostdin", "-v", "error", "-i", "file:" + PlanningFixtures.path("anamorphic-sar"),
                                           "-vf", "format=yuv420p,scale=427:240,format=yuv420p,setsar=1,crop=214:240:\(x):0:exact=1",
                                           "-frames:v", "1", "-c:v", "png", "-update", "1", "file:" + path])
            #expect(result.succeeded)
            return path
        }
        let first = try await frame(export.path, at: "0", into: scratch, name: "out")
        let match = try await psnr(first, try await reference(x: 107))
        let shifted = try await psnr(first, try await reference(x: 108))
        #expect(match > 30 && match > shifted + 3, "the crop lands on the requested pixel: \(match) dB vs \(shifted) dB one pixel off")
    }

    @Test func oddResizeIsAlignedAndProResKeepsAnOddHeight() async throws {
        let scratch = try Scratch()
        let x264 = try await export("av-basic", EditRecipe(resize: .exact(width: 161, height: 121)), in: scratch)
        #expect(x264.output.videoStreams.first?.video.map { ($0.width, $0.height) } ?? (0, 0) == (160, 120))
        let caps = await PlanningFixtures.snapshot(runner: runner, tools: tools).capabilities?.capabilities
        guard caps?.listsEncoder("prores_ks") ?? false else { return }
        let prores = try await export("av-basic", EditRecipe(resize: .exact(width: 161, height: 121)), in: scratch) {
            $0 = FormatChanges.apply(PresetRegistry.editingMOV, to: $0)
        }
        #expect(prores.output.videoStreams.first?.video.map { ($0.width, $0.height) } ?? (0, 0) == (160, 121))
    }

    // MARK: Preview parity

    func compiled(_ export: Export) throws -> CompiledEdits {
        let video = try #require(export.source.stream(at: export.plan.video!.streamIndex)?.video)
        let profile = try #require(ProfileRegistry.videoEncoders[export.plan.video!.encoder])
        guard case .compiled(let edits, _) = EditCompiler.compile(export.plan.edits, video: video, sourceDuration: export.source.duration,
                                                                  alignment: .init(width: profile.widthAlignment, height: profile.heightAlignment,
                                                                                   codecName: profile.codec.displayName)) else {
            throw PlanningFixtures.Failure("edits did not compile")
        }
        #expect(edits.filters == export.plan.video!.filters && edits.trim == export.plan.trim)
        return edits
    }

    @Test func editedStillsAndSamplesMatchTheExport() async throws {
        let scratch = try Scratch()
        let recipe = EditRecipe(trim: range("0.5", "1.75"), crop: CropRect(x: 40, y: 20, width: 200, height: 160),
                                rotation: .clockwise90, flipHorizontal: true)
        let export = try await export("av-basic", recipe, in: scratch)
        let edits = try compiled(export)
        let snapshot = await PlanningFixtures.snapshot(runner: runner, tools: tools)
        let fingerprint = try #require(snapshot.fingerprint)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "previews"))
        let sourcePath = export.source.source.path

        for seconds in ["0", "0.4", "1"] {
            let request = PreviewService.Request(kind: .still, ffmpegPath: tools.ffmpegPath, toolchain: fingerprint, source: export.source.source) { output in
                PreviewArguments.still(sourcePath: sourcePath, videoStreamIndex: 0, edits: edits, at: time(seconds), outputPath: output)
            }
            let still = try await service.generate(request).path(percentEncoded: false)
            let output = try await frame(export.path, at: seconds, into: scratch, name: "out-\(seconds)")
            #expect(try await psnr(still, output) > 30, "still at edited \(seconds) s matches the export")
        }

        // A sample starting at edited 0.4 s: its time 0 is output time 0.4 (the sample origin).
        let window = try #require(PreviewArguments.sampleWindow(startingAt: time("0.4"), seconds: 2, edits: edits))
        #expect(window == range("0.4", "1.25"), "clamped to the 1.25 s output")
        let request = PreviewService.Request(kind: .sample, ffmpegPath: tools.ffmpegPath, toolchain: fingerprint, source: export.source.source) { output in
            PreviewArguments.sample(sourcePath: sourcePath, videoStreamIndex: 0, audioStreamIndex: 1, audioChannels: 1,
                                    edits: edits, window: window, outputPath: output)
        }
        let sample = try await service.generate(request).path(percentEncoded: false)
        let sampleAsset = try await MediaInspector(runner: runner).inspect(path: sample, ffprobePath: tools.ffprobePath, assetID: "sample")
        #expect(abs((sampleAsset.duration?.seconds ?? 0) - 0.85) < 0.1)
        #expect(sampleAsset.videoStreams.first?.video.map { ($0.width, $0.height) } ?? (0, 0) == (160, 200))
        #expect(sampleAsset.audioStreams.count == 1)
        let sampleStart = try await frame(sample, at: "0", into: scratch, name: "sample-0")
        let outputAtOrigin = try await frame(export.path, at: "0.4", into: scratch, name: "out-origin")
        let outputNext = try await frame(export.path, at: "0.433333", into: scratch, name: "out-origin-next")
        let match = try await psnr(sampleStart, outputAtOrigin)
        let neighbor = try await psnr(sampleStart, outputNext)
        #expect(match > 30 && match > neighbor + 3, "sample time 0 = edited 0.4 s")
    }

    /// What Set Start promises: the frame on screen is the first frame of the export.
    @Test func stillsInALongGOPFileMatchTheFirstFrameOfATrimThere() async throws {
        let scratch = try Scratch()
        let path = scratch.path("long-gop.mp4")
        let made = try await ffmpeg(["-hide_banner", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=20",
                                     "-c:v", "libx264", "-g", "600", "-keyint_min", "600", "-sc_threshold", "0", "-bf", "3",
                                     "-pix_fmt", "yuv420p", "file:" + path])
        try #require(made.succeeded, "\(text(made.standardError))")
        let source = try await MediaInspector(runner: runner).inspect(path: path, ffprobePath: tools.ffprobePath, assetID: "long-gop")
        let video = try #require(source.videoStreams.first?.video)
        func still(_ milliseconds: Int, _ name: String) async throws -> String {
            let out = scratch.path(name + ".png")
            let arguments = try #require(PreviewArguments.sourceStill(sourcePath: path, videoStreamIndex: 0, video: video,
                                                                      at: MediaTime(value: Int64(milliseconds), timescale: 1000)!, outputPath: out))
            #expect(try await ffmpeg(arguments).succeeded)
            return out
        }
        for position in (0..<20).map({ _ in Int.random(in: 100...19_000) }) {
            let start = MediaTime(value: Int64(position), timescale: 1000)!
            let export = try await export(path: path, name: "trim-\(position)",
                                          EditRecipe(trim: TimeRange(start: start, end: MediaTime(value: Int64(position + 200), timescale: 1000)!)), in: scratch)
            let first = try await frame(export.path, at: "0", into: scratch, name: "first-\(position)")
            let match = try await psnr(first, try await still(position, "still-\(position)"))
            let before = try await psnr(first, try await still(position - 34, "before-\(position)"))
            let after = try await psnr(first, try await still(position + 34, "after-\(position)"))
            #expect(match > 30 && match > before + 3 && match > after + 3, "at \(position) ms: \(match) dB, neighbors \(before) and \(after)")
        }
    }

    /// The crop box is drawn over the upright still, so it must cut that same area.
    @Test func cropOfARotatedPhoneVideoCutsTheAreaShown() async throws {
        let scratch = try Scratch()
        let crop = CropRect(x: 40, y: 60, width: 120, height: 200)
        let export = try await export("portrait-rotation", EditRecipe(crop: crop), in: scratch)
        let video = try #require(export.source.videoStreams.first?.video)
        let whole = scratch.path("whole.png")
        let still = try #require(PreviewArguments.sourceStill(sourcePath: export.source.source.path, videoStreamIndex: 0, video: video,
                                                              at: .zero, outputPath: whole))
        #expect(try await ffmpeg(still).succeeded)
        let first = try await frame(export.path, at: "0", into: scratch, name: "out")
        func area(x: Int, y: Int) async throws -> Double {
            let path = scratch.path("area-\(x)-\(y).png")
            #expect(try await ffmpeg(["-hide_banner", "-v", "error", "-noautorotate", "-i", "file:" + whole, "-vf", "crop=120:200:\(x):\(y)",
                                      "-update", "1", "file:" + path]).succeeded)
            return try await psnr(first, path)
        }
        let match = try await area(x: 40, y: 60)
        let shifted = max(try await area(x: 42, y: 60), try await area(x: 40, y: 62))
        #expect(match > 30 && match > shifted + 3, "\(match) dB, \(shifted) dB two pixels off")
    }

    @Test(arguments: [VideoFilter.denoise(.strong), .deinterlace, .frameRate(Rational(12, 1)!)])
    func temporalStillsMatchTheFullFilterGraph(_ filter: VideoFilter) async throws {
        let scratch = try Scratch()
        let path = PlanningFixtures.path("av-basic")
        let source = try await MediaInspector(runner: runner).inspect(path: path, ffprobePath: tools.ffprobePath, assetID: "temporal")
        let video = try #require(source.videoStreams.first?.video)
        var recipe = EditRecipe()
        recipe.fadeIn = time("0.2")
        switch filter {
        case .denoise(let level): recipe.denoise = level
        case .deinterlace: recipe.deinterlace = true
        case .frameRate(let rate): recipe.frameRate = .constant(rate)
        default: throw PlanningFixtures.Failure("unexpected test filter")
        }
        let edits = try #require(EditCompiler.compile(recipe, video: video, sourceDuration: source.duration, alignment: .none).edits)
        let timeline = try #require(edits.timeline)
        let segment = try #require(timeline.segments.first)
        let graph = TimelineGraph.build(timeline, videoStreamIndex: 0, spatial: edits.filters.spatial,
                                        frameRate: edits.filters.frameRate, includeAudio: false)
        let expected = scratch.path("full.png"), actual = scratch.path("still.png")
        let full = try await ffmpeg(FFmpegArguments.quietHeader +
            ["-noautorotate", "-t", Timecode.ffmpegSeconds(segment.duration), "-i", "file:" + path,
             "-filter_complex", graph.text, "-map", graph.videoLabel, "-ss", "1", "-frames:v", "1",
             "-c:v", "png", "-f", "image2", "-update", "1", "file:" + expected])
        let still = try #require(PreviewArguments.still(sourcePath: path, videoStreamIndex: 0, edits: edits, at: .seconds(1),
                                                        outputPath: actual, maximumSide: nil))
        #expect(full.succeeded)
        #expect(try await ffmpeg(still).succeeded)
        #expect(try await psnr(actual, expected) == .infinity)
    }

    @Test func sourceStillsWorkForFilesAVFoundationCannotPlay() async throws {
        // Matroska is not playable by AVPlayer; FFmpeg stills and export still work (section 10).
        let scratch = try Scratch()
        let source = try await MediaInspector(runner: runner).inspect(path: PlanningFixtures.path("vfr"), ffprobePath: tools.ffprobePath, assetID: "vfr")
        let video = try #require(source.videoStreams.first?.video)
        let fingerprint = try #require(await PlanningFixtures.snapshot(runner: runner, tools: tools).fingerprint)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "previews"))
        let path = source.source.path
        let still = try await service.generate(PreviewService.Request(kind: .still, ffmpegPath: tools.ffmpegPath, toolchain: fingerprint, source: source.source) { output in
            PreviewArguments.sourceStill(sourcePath: path, videoStreamIndex: 0, video: video, at: .seconds(1), outputPath: output)
        })
        let stillAsset = try await MediaInspector(runner: runner).inspect(path: still.path(percentEncoded: false), ffprobePath: tools.ffprobePath, assetID: "still")
        #expect(stillAsset.videoStreams.first?.video.map { ($0.width, $0.height) } ?? (0, 0) == (320, 240))
        _ = try await export("vfr", EditRecipe(trim: range("0.2", "1.2")), in: scratch)
    }
}
