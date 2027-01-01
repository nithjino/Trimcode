import Foundation
import Testing
@testable import ConversionCore

let testToolchain = ToolchainFingerprint(
    ffmpeg: ToolFingerprint(kind: .ffmpeg, resolvedPath: "/opt/ffmpeg", device: 1, inode: 2, size: 3, modificationTimeNanoseconds: 4, versionText: "9.0.2"),
    ffprobe: ToolFingerprint(kind: .ffprobe, resolvedPath: "/opt/ffprobe", device: 1, inode: 5, size: 6, modificationTimeNanoseconds: 7, versionText: "9.0.2")
)

func capabilities(encoders: [String] = ["libx264", "aac"], muxers: Set<String> = ["mp4"]) -> CapabilitySet {
    CapabilitySet(encoders: Set(encoders), muxers: muxers, filters: [])
}

func plan(_ name: String, edit: (inout ConversionDraft.Settings) -> Void = { _ in },
          toolchain: ToolchainFingerprint? = testToolchain, capabilities caps: CapabilitySet? = capabilities()) throws -> (Planner.Outcome, ConversionDraft, MediaAsset) {
    let media = try asset(name)
    var draft = ConversionDraft.make(for: media, outputDirectory: "/Users/test/Movies")
    draft.edit(edit)
    return (Planner.plan(draft, in: Planner.Context(asset: media, toolchain: toolchain, capabilities: caps), planID: "plan-1"), draft, media)
}

func planned(_ outcome: Planner.Outcome) throws -> ConversionPlan {
    guard case .planned(let plan) = outcome else {
        Issue.record("expected a plan, got \(outcome)")
        throw CancellationError()
    }
    return plan
}

func blockingCodes(_ outcome: Planner.Outcome) -> Set<ValidationIssue.Code> {
    guard case .blocked(let issues) = outcome else { return [] }
    let allBlocking = issues.allSatisfy { $0.blocksExport }
    #expect(allBlocking)
    return Set(issues.map(\.code))
}

@Suite("Planner")
struct PlannerTests {
    @Test func generalMP4FromBasicSource() throws {
        let plan = try planned(try plan("av-basic").0)
        #expect(plan.container.muxer == "mp4")
        #expect(plan.video!.streamIndex == 0 && plan.video!.filters.isEmpty && !plan.video!.clearsDisplayMatrix)
        #expect(plan.video!.width == 320 && plan.video!.height == 240)
        #expect(plan.audio?.streamIndex == 1 && plan.audio?.channels == 1, "mono stays mono; never upmixed")
        #expect(plan.outputFileName == "av-basic-converted.mp4")
        #expect(plan.expected.duration == .seconds(2))
        #expect(plan.expected.durationTolerance == MediaTime(value: 1, timescale: 10), "max(2 frames at 30 fps, 100 ms)")
        #expect(plan.notes.isEmpty)
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in.mov", outputPath: "/staging/output.mp4"))
        #expect(arguments.contains("-n") && !arguments.contains("-y"))
        #expect(arguments.adjacent("-map", "0:0") && arguments.adjacent("-map", "0:1"))
        #expect(arguments.adjacent("-c:v", "libx264") && arguments.adjacent("-crf", "23") && arguments.adjacent("-preset", "medium"))
        #expect(arguments.adjacent("-pix_fmt", "yuv420p") && arguments.adjacent("-c:a", "aac") && arguments.adjacent("-b:a", "160000"))
        #expect(arguments.adjacent("-fps_mode", "passthrough") && arguments.adjacent("-movflags", "+faststart"))
        #expect(arguments.adjacent("-protocol_whitelist", "file,pipe") && arguments.contains("-noautorotate"))
        #expect(arguments.suffix(3) == ["-f", "mp4", "file:/staging/output.mp4"])
    }

    @Test func audioLessSourceStaysAudioLess() throws {
        let plan = try planned(try plan("video-only").0)
        #expect(plan.audio == nil && plan.expected.audio == nil)
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.contains("-an") && !arguments.contains("-c:a"))
    }

    @Test func choosingNoAudioOmitsIt() throws {
        let plan = try planned(try plan("av-basic", edit: { $0.audio = .none }).0)
        #expect(plan.audio == nil)
        #expect(plan.omitted.map(\.index) == [1])
        #expect(plan.notes.contains(.streamsOmitted))
    }

    @Test func multipleAudioUsesDefaultAndListsOmissions() throws {
        let chosen = try planned(try plan("multi-audio").0)
        #expect(chosen.audio?.streamIndex == 1)
        #expect(chosen.omitted == [OmittedStream(index: 2, kind: .audio, reason: "additional audio, fra")])
        let other = try planned(try plan("multi-audio", edit: { $0.audio = .stream(index: 2) }).0)
        #expect(other.audio?.streamIndex == 2)
    }

    @Test func attachedArtworkIsOmittedNotMapped() throws {
        let plan = try planned(try plan("attached-artwork").0)
        #expect(plan.video!.streamIndex == 0)
        #expect(plan.omitted.map(\.reason) == ["cover artwork"])
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(!arguments.contains("0:1"))
    }

    @Test func rotationIsAppliedOnceAndMatrixCleared() throws {
        let plan = try planned(try plan("portrait-rotation").0)
        #expect(plan.video!.filters == [.transposeCounterClockwise])
        #expect(plan.video!.clearsDisplayMatrix)
        #expect(plan.video!.width == 240 && plan.video!.height == 320)
        #expect(plan.notes.contains(.orientationApplied))
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-display_rotation:0", "0"))
        #expect(arguments.adjacent("-filter:v", "transpose=cclock"))
        // Input options must precede -i.
        let input = try #require(arguments.firstIndex(of: "-i"))
        #expect(arguments.firstIndex(of: "-display_rotation:0")! < input && arguments.firstIndex(of: "-noautorotate")! < input)
    }

    @Test func nonSquarePixelsBecomeSquareAndEven() throws {
        let plan = try planned(try plan("anamorphic-sar").0)
        #expect(plan.video!.filters == [.scale(width: 426, height: 240), .setSampleAspectRatioToSquare])
        #expect(plan.video!.width == 426 && plan.video!.height == 240)
        #expect(plan.notes.contains(.squarePixelsApplied) && plan.notes.contains(.dimensionsRounded))
    }

    @Test func oddDimensionsRoundDownToEven() throws {
        let plan = try planned(try plan("odd-dimensions").0)
        #expect(plan.video!.width == 320 && plan.video!.height == 240)
        #expect(plan.video!.filters == [.scale(width: 320, height: 240), .setSampleAspectRatioToSquare])
        #expect(plan.expected.duration == .seconds(1))
    }

    @Test func unknownDurationStillPlansWithStructuralValidation() throws {
        let plan = try planned(try plan("raw-h264").0)
        #expect(plan.expected.duration == nil)
        #expect(plan.notes.contains(.durationUnknown))
    }

    @Test func vfrTimingIsPreserved() throws {
        let plan = try planned(try plan("vfr").0)
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-fps_mode", "passthrough"))
        // Not 1/(average rate): irregular frames would collide on that grid.
        #expect(arguments.adjacent("-enc_time_base:v", "filter"))
    }

    @Test func hdrAlphaAndUnsupportedTransformsCannotReachExecution() throws {
        #expect(blockingCodes(try plan("hdr-tagged").0) == [.hdrUnsupported])
        #expect(blockingCodes(try plan("alpha-prores").0) == [.alphaUnsupported])
        let edge = try asset("edge-cases")
        var draft = ConversionDraft.make(for: edge, outputDirectory: "/tmp")
        draft.edit { $0.videoStreamIndex = 7 }
        let outcome = Planner.plan(draft, in: Planner.Context(asset: edge, toolchain: testToolchain, capabilities: capabilities()), planID: "p")
        #expect(blockingCodes(outcome) == [.orientationUnsupported])
    }

    /// D41: HDR converts only with Tone Map on; the export then tone-maps first and needs zscale and
    /// tonemap. D42: the Source still is never tone-mapped.
    @Test func hdrConvertsOnlyWhenToneMapped() throws {
        var withFilters = capabilities()
        withFilters.filters = ["zscale", "tonemap"]
        let (outcome, _, media) = try plan("hdr-tagged", edit: { $0.edits.toneMapHDR = true }, capabilities: withFilters)
        let toneMapped = try planned(outcome)
        let video = try #require(toneMapped.video)
        #expect(video.filters.first == .toneMapToSDR(hlg: false))
        let arguments = try #require(FFmpegArguments.encode(toneMapped, inputPath: "/in", outputPath: "/out"))
        let chain = try #require(arguments.firstIndex(of: "-filter:v").map { arguments[$0 + 1] })
        #expect(chain.hasPrefix("zscale=tin=smpte2084:pin=bt2020:min=bt2020nc:t=linear"))
        #expect(chain.contains("tonemap=tonemap=hable") && chain.contains("zscale=t=bt709:m=bt709:r=tv"))

        #expect(blockingCodes(try plan("hdr-tagged", edit: { $0.edits.toneMapHDR = true }).0) == [.filterUnavailable],
                "an FFmpeg without zscale/tonemap can't tone-map")

        let stream = try #require(media.videoStreams.first)
        let hdr = try #require(stream.video)
        let still = try #require(PreviewArguments.sourceStill(sourcePath: "/in", videoStreamIndex: stream.index, video: hdr,
                                                               at: .zero, outputPath: "/out.png"))
        #expect(!still.contains { $0.contains("tonemap") }, "Source stills stay HDR (D42)")
    }

    /// D43: an HDR sample that isn't tone-mapped stays 10-bit HEVC; otherwise 8-bit H.264.
    @Test func hdrSamplesStayTenBit() throws {
        let video = try #require(try asset("av-basic").videoStreams.first?.video)
        let compiled = try #require(EditCompiler.compile(.none, video: video, sourceDuration: .seconds(10), alignment: .none).edits)
        let window = try #require(TimeRange(start: .zero, end: .seconds(5)))
        let hdr = try #require(PreviewArguments.sample(sourcePath: "/in", videoStreamIndex: 0, audioStreamIndex: nil, audioChannels: 2,
                                                       edits: compiled, window: window, outputPath: "/out.mp4", hdr: true))
        #if os(Linux)
        #expect(hdr.adjacent("-c:v", "libx265") && hdr.adjacent("-pix_fmt", "yuv420p10le") && hdr.adjacent("-tag:v", "hvc1"))
        #else
        #expect(hdr.adjacent("-c:v", "hevc_videotoolbox") && hdr.adjacent("-pix_fmt", "p010le") && hdr.adjacent("-tag:v", "hvc1"))
        #endif
        #expect(!PreviewArguments.sampleEncoding(hdr: true, edits: compiled, audioStreamIndex: nil).hasAudio)
        #expect(hdr.contains("-an"))
        let sdr = try #require(PreviewArguments.sample(sourcePath: "/in", videoStreamIndex: 0, audioStreamIndex: nil, audioChannels: 2,
                                                       edits: compiled, window: window, outputPath: "/out.mp4"))
        #expect(sdr.adjacent("-c:v", "libx264") && sdr.adjacent("-pix_fmt", "yuv420p"))
    }

    @Test func estimateIdentityIgnoresOutputMetadataAndFollowsEncoding() throws {
        let original = try planned(try plan("av-basic").0)
        let renamed = try planned(try plan("av-basic", edit: {
            $0.outputDirectory = "/tmp"
            $0.outputFileName = "different.mp4"
            $0.title = "New title"
        }).0)
        let encoded = try planned(try plan("av-basic", edit: { $0.video.rateControl = .quality(30) }).0)
        #expect(SizeEstimate.Key(original) == SizeEstimate.Key(renamed))
        #expect(SizeEstimate.Key(original) != SizeEstimate.Key(encoded))
    }

    @Test func sampleAudioFollowsMuteAndReplacement() throws {
        let media = try asset("av-basic")
        let audio = try #require(media.audioStreams.first)
        var draft = ConversionDraft.make(for: media)
        draft.edit {
            $0.edits.speed = PlaybackSpeed(Rational(2, 1)!)
            $0.edits.speedAudio = .mute
        }
        let muted = try #require(Planner.compileEdits(draft.settings, asset: media)?.edits)
        #expect(!PreviewArguments.sampleEncoding(hdr: false, edits: muted, audioStreamIndex: audio.index).hasAudio)

        let duration = try #require(media.duration)
        draft.edit {
            $0.audio = .none
            $0.edits.replacementAudio = ReplacementAudio(source: media.source, streamIndex: audio.index, codecName: audio.codecName,
                                                          channels: audio.audio?.channels, duration: duration, policy: .fitToVideo)
        }
        let replaced = try #require(Planner.compileEdits(draft.settings, asset: media)?.edits)
        #expect(PreviewArguments.sampleEncoding(hdr: true, edits: replaced, audioStreamIndex: nil).hasAudio)
    }

    @Test func toneMapIsIgnoredForSDR() throws {
        let toneMapped = try planned(try plan("av-basic", edit: { $0.edits.toneMapHDR = true }).0)
        #expect(toneMapped.video?.filters.contains(.toneMapToSDR(hlg: false)) == false)
    }

    @Test func invalidSelectionsAndMissingCapabilitiesBlock() throws {
        #expect(blockingCodes(try plan("av-basic", edit: { $0.videoStreamIndex = 1 }).0) == [.videoStreamInvalid])
        #expect(blockingCodes(try plan("av-basic", edit: { $0.videoStreamIndex = 9 }).0) == [.videoStreamInvalid])
        #expect(blockingCodes(try plan("av-basic", edit: { $0.audio = .stream(index: 0) }).0) == [.audioStreamInvalid])
        #expect(blockingCodes(try plan("attached-artwork", edit: { $0.videoStreamIndex = 1 }).0) == [.videoStreamInvalid])
        #expect(blockingCodes(try plan("av-basic", edit: { $0.container = ContainerID(rawValue: "removed-format") }).0) == [.profileUnknown])
        #expect(blockingCodes(try plan("av-basic", edit: { $0.video.encoder = EncoderID(rawValue: "removed-encoder") }).0) == [.profileUnknown])
        #expect(blockingCodes(try plan("av-basic", toolchain: nil).0) == [.toolsUnavailable])
        #expect(blockingCodes(try plan("av-basic", capabilities: capabilities(encoders: ["aac"])).0) == [.encoderUnavailable])
        #expect(blockingCodes(try plan("av-basic", capabilities: capabilities(encoders: ["libx264"])).0) == [.encoderUnavailable])
        #expect(blockingCodes(try plan("av-basic", capabilities: capabilities(muxers: [])).0) == [.muxerUnavailable])
        // An audio-less export does not need the audio encoder (specification section 5.1).
        _ = try planned(try plan("av-basic", edit: { $0.audio = .none }, capabilities: capabilities(encoders: ["libx264"])).0)
    }

    @Test func unreadableCapabilitiesWarnButDoNotBlock() throws {
        let plan = try planned(try plan("av-basic", capabilities: nil).0)
        #expect(plan.notes.first { $0.code == .capabilitiesUnconfirmed }?.severity == .warning)
    }

    @Test func noVideoFileIsBlocked() throws {
        let json = #"{"format":{"format_name":"mp3","duration":"3.0"},"streams":[{"index":0,"codec_type":"audio","codec_name":"mp3","channels":2}]}"#
        let media = try ProbeNormalizer.normalize(try JSONDecoder().decode(ProbeDocument.self, from: Data(json.utf8)), id: "a",
                                                  source: SourceIdentity(path: "/a.mp3", resolvedPath: "/a.mp3", device: 0, inode: 0, size: 0, modificationTimeNanoseconds: 0))
        let outcome = Planner.plan(ConversionDraft.make(for: media, outputDirectory: "/tmp"),
                                   in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: capabilities()), planID: "p")
        #expect(blockingCodes(outcome) == [.noVideoStream])
    }

    @Test func surroundAudioIsDownmixedWithAWarning() throws {
        let edge = try asset("edge-cases")
        var draft = ConversionDraft.make(for: edge, outputDirectory: "/tmp")
        draft.edit { $0.videoStreamIndex = 6 }
        let plan = try planned(Planner.plan(draft, in: Planner.Context(asset: edge, toolchain: testToolchain, capabilities: capabilities()), planID: "p"))
        #expect(plan.audio?.streamIndex == 2 && plan.audio?.channels == 2)
        #expect(plan.notes.first { $0.code == .audioDownmixed }?.severity == .warning)
        #expect(plan.video!.filters == [.transposeClockwise] && !plan.video!.clearsDisplayMatrix, "legacy tag, no side data")
        #expect(Set(plan.omitted.map(\.index)) == [0, 1, 3, 4, 5, 7])
    }

    @Test func fileNamesAreValidatedAndExtensionsCanonical() throws {
        #expect(try planned(try plan("av-basic", edit: { $0.outputFileName = "Holiday.MP4" }).0).outputFileName == "Holiday.MP4")
        let adjusted = try planned(try plan("av-basic", edit: { $0.outputFileName = "clip.mov" }).0)
        #expect(adjusted.outputFileName == "clip.mp4" && adjusted.notes.contains(.outputExtensionAdjusted))
        for bad in ["", "a/b.mp4", "a:b.mp4", ".hidden.mp4", String(repeating: "x", count: 300)] {
            #expect(blockingCodes(try plan("av-basic", edit: { $0.outputFileName = bad }).0) == [.outputNameInvalid], "\(bad)")
        }
        #expect(blockingCodes(try plan("av-basic", edit: { $0.outputDirectory = "relative" }).0) == [.outputNameInvalid])
    }

    @Test func planSnapshotIsUnchangedByLaterDraftEdits() throws {
        let media = try asset("av-basic")
        var draft = ConversionDraft.make(for: media, outputDirectory: "/Users/test/Movies")
        let context = Planner.Context(asset: media, toolchain: testToolchain, capabilities: capabilities())
        let frozen = try planned(Planner.plan(draft, in: context, planID: "frozen"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encodedBefore = try encoder.encode(frozen)
        draft.edit { $0.audio = .none; $0.outputFileName = "other.mp4" }
        #expect(draft.revision == 2)
        #expect(frozen.draftRevision == 1)
        #expect(frozen.audio?.streamIndex == 1 && frozen.outputFileName == "av-basic-converted.mp4")
        #expect(try encoder.encode(frozen) == encodedBefore)
        #expect(try JSONDecoder().decode(ConversionPlan.self, from: encodedBefore) == frozen, "plans round-trip for the queue")
        let unchanged = draft.revision
        draft.edit { _ in }
        #expect(draft.revision == unchanged, "a no-op edit is not a revision")
    }

    @Test func hostileFileNamesStaySingleLiteralArguments() throws {
        let hostile = "/Users/test/Movies/-clip — Zoë 'quoted' [1] $(id); 50% #.mp4"
        let media = try asset("hostile-name", path: hostile)
        var draft = ConversionDraft.make(for: media)
        #expect(draft.settings.outputDirectory == "/Users/test/Movies")
        draft.edit { $0.outputFileName = "-out $(rm -rf ~) 'x'.mp4" }
        let plan = try planned(Planner.plan(draft, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: capabilities()), planID: "p"))
        let staging = "/Users/test/Movies/.VideoConverter-staging-1/output.mp4"
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: media.source.path, outputPath: staging))
        #expect(arguments.contains("file:" + hostile))
        #expect(arguments.last == "file:" + staging)
        #expect(arguments.filter { $0.contains("Zoë") }.count == 1)
        #expect(FFmpegArguments.probe(path: hostile).last == "file:" + hostile)
    }

    @Test func validateReportsTheSameFindingsAsPlan() throws {
        let media = try asset("anamorphic-sar")
        let draft = ConversionDraft.make(for: media, outputDirectory: "/tmp")
        let context = Planner.Context(asset: media, toolchain: testToolchain, capabilities: capabilities())
        let plan = try planned(Planner.plan(draft, in: context, planID: "p"))
        #expect(Planner.validate(draft, in: context) == plan.notes)
    }

    /// Code review R14: one planning pass gives the plan and the same findings `validate`
    /// reports, for planned and blocked drafts alike.
    @Test(arguments: ["av-basic", "multi-audio", "hdr-tagged", "edge-cases", "anamorphic-sar"])
    func onePassServesThePlanAndItsIssues(name: String) throws {
        let (outcome, draft, media) = try plan(name)
        let context = Planner.Context(asset: media, toolchain: testToolchain, capabilities: capabilities())
        #expect(outcome.issues == Planner.validate(draft, in: context))
        var trimmed = draft
        trimmed.edit { $0.edits.trim = TimeRange(start: .seconds(5), end: .seconds(1)) ?? TimeRange(start: .zero, end: .seconds(100)) }
        #expect(Planner.plan(trimmed, in: context, planID: "x").issues == Planner.validate(trimmed, in: context))
    }
}

@Suite("Output contracts")
struct OutputContractTests {
    @Test func defaultAndCollisionNames() {
        #expect(OutputNaming.defaultFileName(sourceFileName: "interview.mov", fileExtension: "mp4") == "interview-converted.mp4")
        #expect(OutputNaming.defaultFileName(sourceFileName: ".hidden", fileExtension: "mp4") == "hidden-converted.mp4")
        for source in ["2024-01-01 10:30:00.mkv", ".clip.mp4", ". .", "a\nb.mov", String(repeating: "é", count: 120) + ".mp4"] {
            let name = OutputNaming.defaultFileName(sourceFileName: source, fileExtension: "webm")
            #expect(OutputNaming.normalizedFileName(name, fileExtension: "webm") == .valid(name), "the suggested name for \(source) must be usable")
        }
        #expect(OutputNaming.defaultFileName(sourceFileName: "a.b.c.mkv", fileExtension: "mp4") == "a.b.c-converted.mp4")
        #expect(OutputNaming.candidate("clip-converted.mp4", number: 1) == "clip-converted.mp4")
        #expect(OutputNaming.candidate("clip-converted.mp4", number: 3) == "clip-converted-3.mp4")
    }

    @Test func reservationsNameTheFinalPath() throws {
        let plan = try planned(try plan("av-basic").0)
        let reservation = OutputReservation(directory: "/Users/test/Movies", fileName: plan.outputFileName, attemptID: "a1")
        #expect(reservation.path == "/Users/test/Movies/av-basic-converted.mp4")
    }
}

@Suite("Output verifier")
struct OutputVerifierTests {
    func expected(_ name: String) throws -> ExpectedOutput {
        try planned(try plan(name).0).expected
    }

    @Test func packetTimingFindsTheEndAndLongestGap() throws {
        // Decode order: the last line is not the last frame (B-frames), and a tail can cut a line.
        let csv = "0.5,0.0166\n0.010990,0.016667\n8.994323,0.016667\n8.600000,0.394323\nN/A,N/A\n"
        let timing = try #require(OutputVerifier.packetTiming(csv))
        #expect(timing.end == MediaTime.parse("9.01099"))
        #expect(timing.longestInterval == MediaTime.parse("8.1"))
        #expect(OutputVerifier.packetTiming("2.5,N/A")?.end == MediaTime.parse("2.5"))
        #expect(OutputVerifier.packetTiming("2.5,N/A")?.longestInterval == .zero)
        #expect(OutputVerifier.packetTiming("") == nil)
    }

    @Test func matchingOutputPasses() throws {
        #expect(OutputVerifier.mismatches(try expected("av-basic"), actual: try asset("av-basic")).isEmpty)
        #expect(OutputVerifier.mismatches(try expected("video-only"), actual: try asset("video-only")).isEmpty)
    }

    @Test func detectsEachKindOfDifference() throws {
        let basic = try expected("av-basic")
        #expect(OutputVerifier.mismatches(basic, actual: try asset("video-only")).contains(.audioPresence(expected: true, actual: 0)))
        #expect(OutputVerifier.mismatches(try expected("video-only"), actual: try asset("av-basic")).contains(.audioPresence(expected: false, actual: 1)))
        let rotated = OutputVerifier.mismatches(basic, actual: try asset("portrait-rotation"))
        #expect(rotated.contains { if case .orientation = $0 { true } else { false } }, "a stale display matrix fails verification")
        let anamorphic = OutputVerifier.mismatches(try expected("anamorphic-sar"), actual: try asset("anamorphic-sar"))
        #expect(anamorphic.contains { if case .videoSize = $0 { true } else { false } })
        let wrongContainer = OutputVerifier.mismatches(try expected("vfr"), actual: try asset("vfr"))
        #expect(wrongContainer.contains { if case .container = $0 { true } else { false } }, "Matroska is not MP4")
        let truncated = OutputVerifier.mismatches(basic, actual: try asset("odd-dimensions"))
        #expect(truncated.contains { if case .duration = $0 { true } else { false } }, "1 s output for a 2 s source")
        let artwork = OutputVerifier.mismatches(try expected("attached-artwork"), actual: try asset("attached-artwork"))
        #expect(artwork.isEmpty, "attached pictures are not counted as video streams")
    }

    @Test func unknownExpectedDurationIsStructuralOnly() throws {
        let raw = try expected("raw-h264")
        #expect(raw.duration == nil)
        #expect(!OutputVerifier.mismatches(raw, actual: try asset("raw-h264")).contains { if case .duration = $0 { true } else { false } })
    }
}

extension Array where Element == String {
    func adjacent(_ first: String, _ second: String) -> Bool {
        zip(self, dropFirst()).contains { $0 == first && $1 == second }
    }
}
