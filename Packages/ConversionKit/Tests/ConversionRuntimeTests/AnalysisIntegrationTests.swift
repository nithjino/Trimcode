import ConversionCore
import Foundation
import Testing
@testable import ConversionRuntime

/// D51, D53–D55 with the real FFmpeg: HDR exports stay HDR, and the helpers behind the timeline,
/// suggested cuts, and the quality search return what the app expects. Speech (D56) is not
/// covered: it needs the model, which only the person may download.
@Suite("HDR and analysis integration", .integrationFixtures, .timeLimit(.minutes(10)))
struct AnalysisIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()

    var analyzer: SourceAnalyzer { SourceAnalyzer(ffmpegPath: tools.ffmpegPath, runner: runner) }

    func inspect(_ path: String) async throws -> MediaAsset {
        try await MediaInspector(runner: runner).inspect(path: path, ffprobePath: tools.ffprobePath, assetID: UUID().uuidString)
    }

    func make(_ arguments: [String], at path: String) async throws -> String {
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-v", "error", "-y"] + arguments + ["file:" + path])
        guard result.succeeded else { throw PlanningFixtures.Failure(text(result.standardError)) }
        return path
    }

    /// One second of HDR10 with the mastering display and light level real HDR10 files carry.
    func hdr10Source(_ scratch: Scratch) async throws -> String {
        try await make(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=1",
                        // libx265 drops primaries and transfer given as -color_* options; frame tags are kept.
                        "-vf", "format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv", "-c:v", "libx265", "-preset", "ultrafast",
                        "-x265-params", "log-level=error:hdr10=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400",
                        "-tag:v", "hvc1"], at: scratch.path("hdr10.mp4"))
    }

    /// Converts and returns the published file; the job's own final check must pass too.
    func export(_ media: MediaAsset, to scratch: Scratch, container: ContainerID, encoder: EncoderID,
                edit: (inout ConversionDraft.Settings) -> Void = { _ in }) async throws -> String {
        let service = await toolchain()
        let snapshot = await service.validatedSnapshot()
        var draft = ConversionDraft.make(for: media, outputDirectory: scratch.directory)
        draft.edit { settings in
            settings = FormatChanges.changeContainer(settings, to: container).settings
            settings = FormatChanges.changeVideoEncoder(settings, to: encoder).settings
            settings.outputFileName = "\(encoder.rawValue)-\(settings.outputFileName)"
            edit(&settings)
        }
        let context = Planner.Context(asset: media, toolchain: snapshot.fingerprint, capabilities: snapshot.capabilities?.capabilities,
                                      hardware: [.hevcVideoToolbox: .usable, .hevcVAAPI: .usable])
        guard case .planned(let plan) = Planner.plan(draft, in: context, planID: UUID().uuidString) else {
            throw PlanningFixtures.Failure("\(encoder.rawValue) did not plan: \(Planner.validate(draft, in: context).map(\.message))")
        }
        let outcome = await ConversionJob(plan: plan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1)).run()
        guard case .completed(let published) = outcome else { throw PlanningFixtures.Failure("\(encoder.rawValue): \(outcome)") }
        return published.path
    }

    @Test(arguments: [(ContainerID.mp4, EncoderID.libx265), (.mp4, .hevcVideoToolbox), (.mp4, .hevcVAAPI), (.mp4, .libsvtav1), (.webm, .libsvtav1), (.webm, .libvpxVP9), (.mov, .proresKS),
                      (.mp4, .copy)].filter { $0.1 != (isLinux ? .hevcVideoToolbox : .hevcVAAPI) && ($0.1 != .hevcVAAPI || hasGraphicsCard) })
    func hdr10ExportsStayHDR10(container: ContainerID, encoder: EncoderID) async throws {
        let scratch = try Scratch()
        let media = try await inspect(try await hdr10Source(scratch))
        let path = try await export(media, to: scratch, container: container, encoder: encoder)
        let video = try #require(try await inspect(path).videoStreams.first?.video)
        #expect(video.hdrName == "HDR10" && video.colorPrimaries == "bt2020" && video.colorSpace == "bt2020nc")
        #expect(video.pixelFormat?.contains("10le") == true)
        let probe = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffprobePath), arguments: [
            "-v", "error", "-select_streams", "v", "-read_intervals", "%+#1", "-show_streams", "-show_frames", "-of", "json", "file:" + path,
        ], timeout: .seconds(30)))
        let json = text(probe.standardOutput)
        #expect(json.contains("Mastering display metadata"), "\(encoder.rawValue) keeps the mastering display")
        #expect(json.contains("Content light level metadata"), "\(encoder.rawValue) keeps the light level")
    }

    @Test func hdr10ConvertsToTaggedSDR() async throws {
        let scratch = try Scratch()
        let media = try await inspect(try await hdr10Source(scratch))
        let path = try await export(media, to: scratch, container: .mp4, encoder: .libx264) { $0.edits.toneMapHDR = true }
        let video = try #require(try await inspect(path).videoStreams.first?.video)
        #expect(video.hdrName == nil && video.colorTransfer == "bt709" && video.pixelFormat == "yuv420p")
    }

    /// The tags the planner assumes are written into the file.
    @Test func missingColorTagsAreWritten() async throws {
        let scratch = try Scratch()
        var media = try await inspect(try await hdr10Source(scratch))
        let index = try #require(media.streams.firstIndex { $0.kind == .video })
        media.streams[index].video?.colorPrimaries = nil
        media.streams[index].video?.colorSpace = nil
        let path = try await export(media, to: scratch, container: .mp4, encoder: .libx265)
        #expect(try await inspect(path).videoStreams.first?.video?.colorPrimaries == "bt2020")
    }

    @Test func cutsAreFoundWhereTheyWereMade() async throws {
        let scratch = try Scratch()
        // Two seconds black and silent, then two seconds of picture and tone.
        let path = try await make(["-f", "lavfi", "-i", "color=black:size=320x180:rate=30:duration=2", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=2",
                                   "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono", "-f", "lavfi", "-i", "sine=duration=2:sample_rate=48000",
                                   "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0,format=yuv420p[v];[2:a]atrim=end=2[s];[s][3:a]concat=n=2:v=0:a=1[a]",
                                   "-map", "[v]", "-map", "[a]", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"], at: scratch.path("cuts.mp4"))
        let media = try await inspect(path)
        let duration = try #require(media.duration), video = try #require(media.videoStreams.first), audio = try #require(media.audioStreams.first)
        let findings = try await analyzer.findCuts(sourcePath: path, videoStreamIndex: video.index, audioStreamIndex: audio.index, duration: duration) { _ in }
        let silence = try #require(findings.silences.first), black = try #require(findings.blacks.first)
        #expect(findings.silences.count == 1 && abs(silence.end.seconds - 2) < 0.15)
        #expect(findings.blacks.count == 1 && abs(black.end.seconds - 2) < 0.1)
        #expect(findings.scenes.contains { abs($0.seconds - 2) < 0.1 })

        let frame = await analyzer.thumbnail(sourcePath: path, videoStreamIndex: video.index, video: try #require(video.video), at: .seconds(3), maximumSide: 160)
        let wave = await analyzer.waveform(sourcePath: path, audioStreamIndex: audio.index, duration: duration, width: 400, height: 40)
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        #expect(frame?.prefix(4) == png && wave?.prefix(4) == png)
    }

    @Test func qualitySearchReturnsATestedQuality() async throws {
        let service = await toolchain()
        let snapshot = await service.validatedSnapshot()
        let capabilities = snapshot.capabilities?.capabilities
        let media = try await inspect(PlanningFixtures.path("av-basic"))
        let draft = ConversionDraft.make(for: media, outputDirectory: "/tmp")
        guard case .planned(let plan) = Planner.plan(draft, in: Planner.Context(asset: media, toolchain: snapshot.fingerprint, capabilities: capabilities),
                                                     planID: "p") else { throw PlanningFixtures.Failure("did not plan") }
        #expect(QualitySearch.blockedReason(plan, capabilities: capabilities) == nil)
        let result = try await analyzer.findQuality(plan) { _ in }
        #expect((16...32).contains(result.crf) && (0...100).contains(result.score))
        #expect(result.reachedTarget == (result.score >= QualitySearch.targetScore))
        #expect((result.estimatedBytes ?? 0) > 0)
    }
}
