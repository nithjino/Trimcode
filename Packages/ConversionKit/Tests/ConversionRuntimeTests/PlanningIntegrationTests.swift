import ConversionCore
import Foundation
import Testing
@testable import ConversionRuntime

/// End-to-end evidence for the M2 planner against real FFmpeg and the generated fixtures:
/// inspect → draft → plan → encode → inspect output → verify (specification section 13.3).
/// Runs only when `scripts/test-integration.sh` provides the tool pair and fixture directory.
@Suite(
    "Planning integration",
    .integrationFixtures,
    .timeLimit(.minutes(5))
)
struct PlanningIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()

    var inspector: MediaInspector { MediaInspector(runner: runner) }

    struct Conversion {
        var source: MediaAsset
        var plan: ConversionPlan
        var output: MediaAsset
        var outputPath: String
    }

    /// Plans the default General MP4 conversion of a fixture, runs it, and verifies the output.
    func convert(_ fixture: String, in scratch: Scratch, edit: (inout ConversionDraft.Settings) -> Void = { _ in }) async throws -> Conversion {
        let path = PlanningFixtures.path(fixture)
        let source = try await inspector.inspect(path: path, ffprobePath: tools.ffprobePath, assetID: fixture)
        var draft = ConversionDraft.make(for: source, outputDirectory: scratch.root.path(percentEncoded: false))
        draft.edit(edit)
        let snapshot = await PlanningFixtures.snapshot(runner: runner, tools: tools)
        let outcome = Planner.plan(draft, in: Planner.Context(asset: source, toolchain: snapshot.fingerprint,
                                                              capabilities: snapshot.capabilities?.capabilities), planID: "plan-\(fixture)")
        guard case .planned(let plan) = outcome else { throw PlanningFixtures.Failure("not planned: \(outcome)") }

        let staging = scratch.path("staging-\(fixture)")
        try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: false)
        let outputPath = staging + "/output." + plan.container.fileExtension
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: source.source.path, outputPath: outputPath))
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffmpegPath), arguments: arguments, timeout: .seconds(120)))
        guard result.succeeded else { throw PlanningFixtures.Failure("encode failed: \(text(result.standardError))") }
        #expect(text(result.standardOutput).contains("progress=end"))

        let output = try await inspector.inspect(path: outputPath, ffprobePath: tools.ffprobePath, assetID: "out-\(fixture)")
        let mismatches = OutputVerifier.mismatches(plan.expected, actual: output)
        #expect(mismatches.isEmpty, "\(fixture): \(mismatches)")
        return Conversion(source: source, plan: plan, output: output, outputPath: outputPath)
    }

    @Test(arguments: ["av-basic", "video-only", "multi-audio", "attached-artwork", "raw-h264", "hostile-name"])
    func convertsAndVerifies(_ fixture: String) async throws {
        let scratch = try Scratch()
        let conversion = try await convert(fixture, in: scratch)
        #expect(conversion.output.streams.count == (conversion.plan.audio == nil ? 1 : 2))
        #expect(MediaInspector.isUnchanged(conversion.source.source), "the source file is never modified")
    }

    @Test func audioLessStaysAudioLessAndChosenNoneDropsAudio() async throws {
        let scratch = try Scratch()
        #expect(try await convert("video-only", in: scratch).output.audioStreams.isEmpty)
        #expect(try await convert("av-basic", in: scratch, edit: { $0.audio = .none }).output.audioStreams.isEmpty)
    }

    @Test func orientationIsAppliedOnceAndMatchesFFmpegAutorotate() async throws {
        let scratch = try Scratch()
        let conversion = try await convert("portrait-rotation", in: scratch)
        let video = try #require(conversion.output.videoStreams.first?.video)
        #expect(video.width == 240 && video.height == 320)
        #expect(video.orientation == .upright && !video.hasDisplayMatrix, "no stale display matrix in the output")

        // Oracle: FFmpeg's own autorotation of the same source, and a deliberately wrong turn.
        let reference = scratch.path("autorotate.mp4")
        let wrong = scratch.path("wrong.mp4")
        try await make(["-i", "file:" + PlanningFixtures.path("portrait-rotation"), "-map", "0:0", "-c:v", "libx264", "-crf", "18", "file:" + reference])
        try await make(["-noautorotate", "-display_rotation:0", "0", "-i", "file:" + PlanningFixtures.path("portrait-rotation"),
                          "-map", "0:0", "-vf", "transpose=clock", "-c:v", "libx264", "-crf", "18", "file:" + wrong])
        let matching = try await psnr(conversion.outputPath, reference, autorotate: true)
        let mismatched = try await psnr(wrong, reference, autorotate: true)
        print("evidence orientation: planned vs autorotate PSNR \(matching) dB; wrong turn vs autorotate PSNR \(mismatched) dB")
        #expect(matching > 30, "planned output matches the upright reference (PSNR \(matching) dB)")
        #expect(mismatched < 20, "control: the opposite rotation does not match (PSNR \(mismatched) dB)")
    }

    @Test func nonSquareAndOddSizesBecomeEvenSquarePixels() async throws {
        let scratch = try Scratch()
        let anamorphic = try #require(try await convert("anamorphic-sar", in: scratch).output.videoStreams.first?.video)
        #expect(anamorphic.width == 426 && anamorphic.height == 240 && anamorphic.sampleAspectRatio == Rational(1, 1))
        let odd = try #require(try await convert("odd-dimensions", in: scratch).output.videoStreams.first?.video)
        #expect(odd.width == 320 && odd.height == 240 && odd.sampleAspectRatio == Rational(1, 1))
    }

    @Test func timeOriginIsZeroAndAudioVideoOffsetIsPreserved() async throws {
        let scratch = try Scratch()
        let conversion = try await convert("nonzero-start", in: scratch)
        let sourceOffset = try offset(conversion.source)
        let outputOffset = try offset(conversion.output)
        let videoStart = try #require(conversion.output.videoStreams.first?.startTime)
        print("evidence time origin: source A−V offset \(sourceOffset) s, output \(outputOffset) s, output video start \(videoStart.seconds) s")
        #expect(videoStart.seconds.magnitude < 0.05, "output starts near zero, not at 10 s (was \(videoStart.seconds))")
        #expect((outputOffset - sourceOffset).magnitude <= 0.03,
                "audio−video start offset preserved: source \(sourceOffset) s, output \(outputOffset) s")
    }

    @Test func variableFrameTimingIsPreserved() async throws {
        let scratch = try Scratch()
        let conversion = try await convert("vfr", in: scratch)
        let sourceTimes = try await packetTimes(PlanningFixtures.path("vfr"))
        let outputTimes = try await packetTimes(conversion.outputPath)
        #expect(outputTimes.count == sourceTimes.count, "no frames duplicated or dropped (\(sourceTimes.count) → \(outputTimes.count))")
        let deltas = zip(outputTimes, outputTimes.dropFirst()).map { $1 - $0 }
        print("evidence VFR: \(sourceTimes.count) source frames, \(outputTimes.count) output frames, gaps \(deltas.min() ?? 0)…\(deltas.max() ?? 0) s")
        #expect((deltas.max() ?? 0) > 1.5 * (deltas.min() ?? 0), "irregular gaps survive")
    }

    @Test func hdrAndAlphaFixturesNeverProduceAPlan() async throws {
        for fixture in ["hdr-tagged", "alpha-prores"] {
            let source = try await inspector.inspect(path: PlanningFixtures.path(fixture), ffprobePath: tools.ffprobePath, assetID: fixture)
            let snapshot = await PlanningFixtures.snapshot(runner: runner, tools: tools)
            let outcome = Planner.plan(ConversionDraft.make(for: source, outputDirectory: "/tmp"),
                                       in: Planner.Context(asset: source, toolchain: snapshot.fingerprint, capabilities: snapshot.capabilities?.capabilities),
                                       planID: "p")
            guard case .blocked(let issues) = outcome else { Issue.record("\(fixture) was planned"); continue }
            #expect(issues.contains(.hdrUnsupported) || issues.contains(.alphaUnsupported))
        }
    }

    @Test func inspectionFailuresAreSpecific() async throws {
        let scratch = try Scratch()
        let text = scratch.path("notes.txt")
        try "just text".write(toFile: text, atomically: true, encoding: .utf8)
        let playlist = scratch.path("remote.m3u8")
        // A valid HLS playlist whose only segment is remote (port 9 on localhost: never fetched).
        try "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:10.0,\nhttp://127.0.0.1:9/segment.ts\n#EXT-X-ENDLIST\n"
            .write(toFile: playlist, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: scratch.path("Folder.mov"), withIntermediateDirectories: false)

        func failure(_ path: String) async -> InspectionError? {
            do {
                _ = try await inspector.inspect(path: path, ffprobePath: tools.ffprobePath, assetID: "x")
                return nil
            } catch {
                return error
            }
        }
        #expect(await failure(scratch.path("missing.mp4")) == .notFound(path: scratch.path("missing.mp4")))
        #expect(await failure(scratch.path("Folder.mov")) == .notAFile(path: scratch.path("Folder.mov")))
        #expect(await failure("relative.mp4") == .notAbsolute(path: "relative.mp4"))
        if case .unreadableMedia? = await failure(text) {} else { Issue.record("text file should be unreadable media") }
        // Remote entries are refused by the protocol allowlist instead of being fetched.
        if case .unreadableMedia(let excerpt)? = await failure(playlist) {
            #expect(excerpt.contains("whitelist") || excerpt.contains("not on"), "\(excerpt)")
        } else {
            Issue.record("remote playlist must be refused")
        }
    }

    @Test func changedSourceIsDetected() async throws {
        let scratch = try Scratch()
        let copy = scratch.path("copy.mp4")
        try FileManager.default.copyItem(atPath: PlanningFixtures.path("av-basic"), toPath: copy)
        let source = try await inspector.inspect(path: copy, ffprobePath: tools.ffprobePath, assetID: "copy")
        #expect(MediaInspector.isUnchanged(source.source))
        try Data("x".utf8).write(to: URL(filePath: copy), options: .atomic)
        #expect(!MediaInspector.isUnchanged(source.source))
    }

    // MARK: Helpers

    func make(_ arguments: [String]) async throws {
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffmpegPath),
                                                         arguments: ["-hide_banner", "-nostdin", "-v", "error", "-y"] + arguments,
                                                         timeout: .seconds(60)))
        guard result.succeeded else { throw PlanningFixtures.Failure(text(result.standardError)) }
    }

    func packetTimes(_ path: String) async throws -> [Double] {
        let result = try await runner.run(ProcessRequest(
            executable: URL(filePath: tools.ffprobePath),
            arguments: ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0", "file:" + path],
            timeout: .seconds(30)
        ))
        return text(result.standardOutput).split(separator: "\n").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.sorted()
    }

    func offset(_ media: MediaAsset) throws -> Double {
        let audio = try #require(media.audioStreams.first?.startTime)
        let video = try #require(media.videoStreams.first?.startTime)
        return audio.seconds - video.seconds
    }
}

enum PlanningFixtures {
    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    static let directory = ProcessInfo.processInfo.environment["VC_FIXTURES"]
    static var available: Bool { ExternalTools.selection != nil && directory != nil }

    static func path(_ name: String) -> String {
        let manifest = ["raw-h264": "raw-h264.h264", "multi-audio": "multi-audio.mkv", "vfr": "vfr.mkv",
                        "odd-dimensions": "odd-dimensions.mkv", "alpha-prores": "alpha-prores.mov",
                        "hostile-name": "-clip — Zoë 'quoted' [1] $(id); 50% #.mp4"]
        return directory! + "/" + (manifest[name] ?? "\(name).mp4")
    }

    static func snapshot(runner: ProcessRunner, tools: ToolSelection) async -> ToolchainSnapshot {
        let service = ToolchainService(runner: runner, discovery: ToolDiscovery(runner: runner, policy: .none, environmentPATH: nil), store: nil)
        return await service.setExplicitSelection(tools)
    }
}
