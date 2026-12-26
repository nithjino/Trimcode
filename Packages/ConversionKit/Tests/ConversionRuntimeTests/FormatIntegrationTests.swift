import ConversionCore
import Foundation
import Testing
@testable import ConversionRuntime

/// M4 acceptance: representative exports per format, through the real job runner and real FFmpeg
/// (specification section 12, M4). Each test checks the actual output — container, codecs,
/// pixel format, stream maps, metadata — not just exit status.
///
/// Run with `scripts/test-integration.sh`. Formats whose encoder this FFmpeg lacks are skipped
/// with the reason; an unavailable encoder is not proof of support.
@Suite(
    "Format integration",
    .integrationFixtures,
    .timeLimit(.minutes(10))
)
struct FormatIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()

    struct Export {
        var plan: ConversionPlan
        var output: MediaAsset
        var path: String
        var rawProbe: [String: Any]
    }

    /// Plans `preset` (plus edits) for a fixture, runs it as a ConversionJob, and verifies the result.
    func export(_ fixture: String = "av-basic", preset: Preset, edit: (inout ConversionDraft.Settings) -> Void = { _ in },
                source: String? = nil) async throws -> Export {
        let scratch = try Scratch()
        let service = await toolchain()
        let snapshot = await service.validatedSnapshot()
        let capabilities = snapshot.capabilities?.capabilities
        if let reason = PresetRegistry.unavailableReason(preset, capabilities: capabilities) {
            throw Skip(reason)
        }
        let inspector = MediaInspector(runner: runner)
        let media = try await inspector.inspect(path: source ?? PlanningFixtures.path(fixture), ffprobePath: tools.ffprobePath, assetID: fixture)
        var draft = ConversionDraft.make(for: media, preset: preset, outputDirectory: scratch.directory)
        draft.edit(edit)
        guard case .planned(let plan) = Planner.plan(draft, in: Planner.Context(asset: media, toolchain: snapshot.fingerprint,
                                                                                capabilities: capabilities), planID: "p") else {
            throw PlanningFixtures.Failure("\(preset.name) did not plan")
        }
        let job = ConversionJob(plan: plan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1))
        guard case .completed(let published) = await job.run() else {
            throw PlanningFixtures.Failure("\(preset.name) did not complete")
        }
        // Keep the file alive past the scratch directory for the assertions below.
        let kept = FileManager.default.temporaryDirectory.appending(path: "VCFormat-\(UUID().uuidString)-\(published.fileName)").path(percentEncoded: false)
        try FileManager.default.copyItem(atPath: published.path, toPath: kept)
        let output = try await inspector.inspect(path: kept, ffprobePath: tools.ffprobePath, assetID: "out")
        #expect(OutputVerifier.mismatches(plan.expected, actual: output).isEmpty, "\(preset.name)")
        let probe = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffprobePath), arguments: [
            "-v", "error", "-show_format", "-show_streams", "-of", "json", "file:" + kept,
        ], timeout: .seconds(30)))
        let raw = try JSONSerialization.jsonObject(with: probe.standardOutput) as? [String: Any] ?? [:]
        return Export(plan: plan, output: output, path: kept, rawProbe: raw)
    }

    struct Skip: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    func streams(_ export: Export) -> [[String: Any]] { export.rawProbe["streams"] as? [[String: Any]] ?? [] }
    func formatTags(_ export: Export) -> [String: String] {
        ((export.rawProbe["format"] as? [String: Any])?["tags"] as? [String: String]) ?? [:]
    }

    /// Runs a body, turning an unavailable encoder into a recorded skip rather than a pass.
    func requiring(_ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch let skip as Skip {
            withKnownIssue("Encoder unavailable on this FFmpeg: \(skip.description)") { throw skip }
        }
    }

    // MARK: Representative exports (M4 acceptance list)

    @Test func h264MP4() async throws {
        try await requiring {
            let result = try await export(preset: PresetRegistry.generalMP4)
            #expect(result.output.container.formatNames.contains("mp4"))
            #expect(result.output.videoStreams.first?.codecName == "h264" && result.output.audioStreams.first?.codecName == "aac")
        }
    }

    @Test func hevcMP4UsesTheAppleCompatibleTag() async throws {
        try await requiring {
            let result = try await export(preset: PresetRegistry.smallerHEVC)
            let video = try #require(streams(result).first { $0["codec_type"] as? String == "video" })
            #expect(video["codec_name"] as? String == "hevc")
            #expect(video["codec_tag_string"] as? String == "hvc1", "QuickTime/Apple players need hvc1")
        }
    }

    @Test func vp9OpusWebM() async throws {
        try await requiring {
            let result = try await export(preset: PresetRegistry.webm)
            #expect(result.output.container.formatNames.contains("webm"))
            #expect(result.output.videoStreams.first?.codecName == "vp9")
            let audio = try #require(result.output.audioStreams.first)
            #expect(audio.codecName == "opus" && audio.audio?.sampleRate == 48_000)
        }
    }

    @Test func hevcMKV() async throws {
        try await requiring {
            let result = try await export(preset: PresetRegistry.smallerHEVC) { settings in
                settings = FormatChanges.changeContainer(settings, to: .matroska).settings
            }
            #expect(result.plan.container.id == .matroska && result.plan.video!.codec == .hevc)
            #expect(result.output.container.formatNames.contains("matroska"))
            #expect(result.path.hasSuffix(".mkv"))
        }
    }

    @Test func proResMOVIsTenBit422WithPCM() async throws {
        try await requiring {
            let result = try await export(preset: PresetRegistry.editingMOV)
            let video = try #require(result.output.videoStreams.first?.video)
            #expect(result.output.videoStreams.first?.codecName == "prores" && video.pixelFormat == "yuv422p10le")
            #expect(!video.hasAlpha, "no alpha profiles in v1")
            #expect(result.output.audioStreams.first?.codecName == "pcm_s16le")
            // FFprobe names ProRes 422 "Standard"; the apcn four-character code identifies it exactly
            // (apco Proxy, apcs LT, apcn 422, apch HQ — verified against FFmpeg 9.0.2).
            let video0 = streams(result).first { $0["codec_type"] as? String == "video" }
            #expect(video0?["profile"] as? String == "Standard", "got \(video0?["profile"] as? String ?? "nil")")
            #expect(video0?["codec_tag_string"] as? String == "apcn", "ProRes 422 four-character code")
        }
    }

    @Test func av1MKV() async throws {
        try await requiring {
            let result = try await export(preset: PresetRegistry.av1)
            #expect(result.output.videoStreams.first?.codecName == "av1")
            #expect(result.output.audioStreams.first?.codecName == "opus")
            #expect(result.output.container.formatNames.contains("matroska"))
        }
    }

    @Test func av1MP4() async throws {
        try await requiring {
            let result = try await export(preset: PresetRegistry.generalMP4) { settings in
                settings = FormatChanges.changeVideoEncoder(settings, to: .libsvtav1).settings
            }
            let video = try #require(streams(result).first { $0["codec_type"] as? String == "video" })
            #expect(video["codec_name"] as? String == "av1" && video["codec_tag_string"] as? String == "av01")
            #expect(result.output.audioStreams.first?.codecName == "aac")
            #expect(result.output.container.formatNames.contains("mp4"))
        }
    }

    @Test func vp8WebMAtAverageBitrate() async throws {
        try await requiring {
            let result = try await export(preset: PresetRegistry.webm) { settings in
                settings = FormatChanges.changeVideoEncoder(settings, to: .libvpx).settings
            }
            #expect(result.plan.video!.rateControl.mode == .averageBitrate)
            #expect(result.output.videoStreams.first?.codecName == "vp8")
        }
    }

    // MARK: Rate control, metadata, streams

    @Test func averageBitrateLandsNearTheTarget() async throws {
        try await requiring {
            let scratch = try Scratch()
            let source = scratch.path("ten-seconds.mp4")
            let generate = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffmpegPath), arguments: [
                "-hide_banner", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=10",
                "-c:v", "libx264", "-preset", "ultrafast", "-crf", "18", "file:" + source,
            ], timeout: .seconds(120)))
            try #require(generate.succeeded)
            let target = 1_500_000
            let result = try await export(preset: PresetRegistry.generalMP4, edit: {
                $0.video.rateControl = .averageBitrate(bitsPerSecond: target)
            }, source: source)
            let video = try #require(streams(result).first { $0["codec_type"] as? String == "video" })
            let actual = Double(video["bit_rate"] as? String ?? "") ?? 0
            #expect(actual > Double(target) * 0.6 && actual < Double(target) * 1.4,
                    "average bitrate \(Int(actual)) b/s for a \(target) b/s target")
        }
    }

    @Test func gifIsASilentAnimationThatPassesItsCheck() async throws {
        try await requiring {
            let result = try await export(preset: PresetRegistry.gif) {
                $0.edits.frameRate = .constant(Rational(12, 1)!)
                $0.edits.fadeIn = .seconds(1)
            }
            #expect(result.output.container.formatNames.contains("gif") && result.output.audioStreams.isEmpty)
            #expect(result.output.videoStreams.first?.codecName == "gif")
            #expect(abs((result.output.duration?.seconds ?? 0) - 2) < 0.1, "delays add up to the source's 2 s")
        }
    }

    @Test func audioOnlyFormatsHoldJustTheSoundAndPassTheirCheck() async throws {
        try await requiring {
            let m4a = try await export(preset: PresetRegistry.audioM4A) { $0.edits.fadeOut = .seconds(1) }
            #expect(m4a.output.container.formatNames.contains("m4a") && m4a.output.videoStreams.isEmpty)
            #expect(m4a.output.audioStreams.first?.codecName == "aac")
            let flac = try await export(preset: PresetRegistry.audioM4A) { $0 = FormatChanges.changeContainer($0, to: .flac).settings }
            #expect(flac.output.container.formatNames.contains("flac") && flac.output.videoStreams.isEmpty)
            // MP3 needs libmp3lame, which not every FFmpeg build includes (skipped then).
            let mp3 = try await export(preset: PresetRegistry.audioMP3)
            #expect(mp3.output.container.formatNames.contains("mp3") && mp3.output.audioStreams.first?.codecName == "mp3")
        }
    }

    @Test func metadataIsStrippedExceptAnExplicitTitle() async throws {
        try await requiring {
            let titled = try await export(preset: PresetRegistry.generalMP4) { $0.title = "Holiday — Zoë's \"cut\"" }
            #expect(formatTags(titled)["title"] == "Holiday — Zoë's \"cut\"", "title written literally")
            let untitled = try await export(preset: PresetRegistry.generalMP4)
            #expect(formatTags(untitled)["title"] == nil)
            #expect(untitled.output.chapters.isEmpty)
        }
    }

    @Test func streamMapsMatchTheSummary() async throws {
        try await requiring {
            // Second audio track chosen; the first is omitted and listed in the plan.
            let result = try await export("multi-audio", preset: PresetRegistry.webm) { $0.audio = .stream(index: 2) }
            #expect(result.plan.audio?.streamIndex == 2)
            #expect(result.plan.omitted.map(\.index) == [1])
            #expect(result.output.streams.count == 2)
            #expect(result.plan.summary == "WebM · VP9 · Opus")
            // Video-only export: no audio stream at all, whatever the preset's audio codec.
            let silent = try await export(preset: PresetRegistry.editingMOV) { $0.audio = .none }
            #expect(silent.output.audioStreams.isEmpty && silent.plan.summary == "MOV · ProRes · no audio")
        }
    }

    @Test func surroundAudioIsDownmixedToStereoAsAnnounced() async throws {
        try await requiring {
            let scratch = try Scratch()
            let source = scratch.path("surround.mkv")
            let generate = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffmpegPath), arguments: [
                "-hide_banner", "-nostdin", "-v", "error", "-y",
                "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30:duration=2",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=2", "-filter_complex", "[1:a]aformat=channel_layouts=5.1[a]",
                "-map", "0:v", "-map", "[a]", "-c:v", "libx264", "-c:a", "flac", "file:" + source,
            ], timeout: .seconds(60)))
            try #require(generate.succeeded, "\(text(generate.standardError))")
            let result = try await export(preset: PresetRegistry.generalMP4, source: source)
            #expect(result.plan.notes.contains(.audioDownmixed))
            #expect(result.output.audioStreams.first?.audio?.channels == 2)
        }
    }

    // MARK: Audio options (D21)

    @Test func stereoMakesTwoChannelsFromAMonoSource() async throws {
        let result = try await export(preset: PresetRegistry.generalMP4) { $0.audioEncoding.channels = .stereo }
        #expect(result.output.audioStreams.first?.audio?.channels == 2, "av-basic's audio is mono")
    }

    @Test func monoAtAChosenBitrate() async throws {
        let result = try await export(preset: PresetRegistry.webm) { settings in
            settings.audioEncoding.channels = .mono
            settings.audioEncoding.bitrate = 64_000
        }
        let audio = try #require(result.output.audioStreams.first)
        #expect(audio.codecName == "opus" && audio.audio?.channels == 1)
        let raw = try #require(streams(result).first { $0["codec_type"] as? String == "audio" })
        #expect(result.plan.audio?.bitrate == 64_000 && (raw["channels"] as? Int) == 1)
    }
}
