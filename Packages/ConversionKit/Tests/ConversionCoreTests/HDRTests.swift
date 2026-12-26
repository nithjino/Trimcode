import Testing
@testable import ConversionCore

/// D51: HDR stays HDR in codecs that can hold it, and every other case says so before converting.
@Suite("HDR")
struct HDRTests {
    let caps = {
        var set = capabilities(encoders: ["libx264", "libx265", "libsvtav1", "libvpx-vp9", "prores_ks", "hevc_videotoolbox", "aac", "libopus", "pcm_s16le"],
                               muxers: ["mp4", "mov", "matroska", "webm"])
        set.filters = ["zscale", "tonemap", "overlay", "subtitles"]
        return set
    }()

    /// Plans the HDR10 fixture after changing how its video stream is described.
    func outcome(_ change: (inout VideoProperties) -> Void = { _ in }, container: ContainerID = .mp4, encoder: EncoderID = .libx265,
                 edit: (inout ConversionDraft.Settings) -> Void = { _ in }) throws -> (Planner.Outcome, MediaAsset) {
        var media = try asset("hdr-tagged")
        let index = try #require(media.streams.firstIndex { $0.kind == .video })
        change(&media.streams[index].video!)
        var draft = ConversionDraft.make(for: media, outputDirectory: "/tmp")
        draft.edit { settings in
            settings = FormatChanges.changeContainer(settings, to: container).settings
            settings = FormatChanges.changeVideoEncoder(settings, to: encoder).settings
            edit(&settings)
        }
        let context = Planner.Context(asset: media, toolchain: testToolchain, capabilities: caps, hardware: [.hevcVideoToolbox: .usable])
        return (Planner.plan(draft, in: context, planID: "p"), media)
    }

    @Test func dolbyVisionBaseLayers() {
        func base(_ profile: Int, _ id: Int) -> DolbyVision.BaseLayer { DolbyVision(profile: profile, compatibilityID: id).baseLayer }
        #expect(base(5, 0) == .incompatible && base(8, 0) == .incompatible && base(10, 0) == .incompatible)
        #expect(base(7, 6) == .hdr10 && base(7, 0) == .hdr10 && base(8, 1) == .hdr10)
        #expect(base(8, 2) == .sdr && base(8, 4) == .hlg)
        #expect(DolbyVision(profile: 8, compatibilityID: 1).name == "Dolby Vision profile 8.1")
        #expect(DolbyVision(profile: 5, compatibilityID: 0).name == "Dolby Vision profile 5")
    }

    @Test(arguments: [(ContainerID.mp4, EncoderID.libx265, "yuv420p10le"), (.mp4, .hevcVideoToolbox, "p010le"), (.webm, .libsvtav1, "yuv420p10le"),
                      (.webm, .libvpxVP9, "yuv420p10le"), (.mov, .proresKS, "yuv422p10le")])
    func tenBitCodecsKeepHDR(container: ContainerID, encoder: EncoderID, pixelFormat: String) throws {
        let plan = try planned(try outcome(container: container, encoder: encoder).0)
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-pix_fmt", pixelFormat))
        #expect(!arguments.contains { $0.contains("tonemap") })
        #expect(plan.expected.video?.hdr?.transfer == "smpte2084", "the finished file must still say PQ")
        if encoder == .hevcVideoToolbox { #expect(arguments.adjacent("-profile:v", "main10")) }
    }

    @Test func h264IsRefusedWithAWayOut() throws {
        let (outcome, _) = try outcome(encoder: .libx264)
        #expect(blockingCodes(outcome) == [.hdrUnsupported])
        let issue = try #require(outcome.issues.first { $0.blocksExport })
        #expect(issue.message.contains("H.264"))
        #expect(HDRPolicy.encoder(keepingHDRIn: .mp4) == .libx265 && HDRPolicy.encoder(keepingHDRIn: .webm) == .libsvtav1)
        #expect(HDRPolicy.encoder(keepingHDRIn: .gif) == nil)
    }

    @Test func dolbyVision5IsRefusedBothWaysButCanBeKept() throws {
        let profile5: (inout VideoProperties) -> Void = { $0.dolbyVision = DolbyVision(profile: 5, compatibilityID: 0) }
        #expect(blockingCodes(try outcome(profile5).0) == [.hdrUnsupported])
        #expect(blockingCodes(try outcome(profile5) { $0.edits.toneMapHDR = true }.0) == [.hdrUnsupported], "tone mapping would give wrong colors")
        let kept = try planned(try outcome(profile5, encoder: .copy).0)
        let arguments = try #require(FFmpegArguments.encode(kept, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-tag:v", "dvh1") && arguments.adjacent("-strict", "unofficial"))
    }

    @Test func dolbyVision81BecomesHDR10AndSaysSo() throws {
        let plan = try planned(try outcome { $0.dolbyVision = DolbyVision(profile: 8, compatibilityID: 1) }.0)
        #expect(plan.notes.contains { $0.code == .dynamicMetadataDropped && $0.message.contains("HDR10") })
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-dolbyvision", "0"))
    }

    @Test func dolbyVision7CannotBeCopiedIntoMP4() throws {
        let profile7: (inout VideoProperties) -> Void = { $0.dolbyVision = DolbyVision(profile: 7, compatibilityID: 6) }
        #expect(blockingCodes(try outcome(profile7, encoder: .copy).0) == [.hdrUnsupported])
        #expect(blockingCodes(try outcome(profile7, container: .matroska, encoder: .copy).0).isEmpty)
    }

    @Test func hdr10PlusIsReadFromTheFirstFrame() throws {
        var video = try #require(try asset("hdr-tagged").videoStreams.first?.video)
        #expect(video.mayCarryFrameMetadata && video.hdrName == "HDR10")
        video.addFrameMetadata(#"{"frames":[{"side_data_list":[{"side_data_type":"HDR Dynamic Metadata SMPTE2094-40 (HDR10+)"}]}]}"#)
        #expect(video.hdrName == "HDR10+")
        // Dolby Vision without a container record: a picture with no transfer tag is profile 5.
        var unlabeled = video
        unlabeled.dynamicRange = .unspecified
        unlabeled.addFrameMetadata(#"{"frames":[{"side_data_list":[{"side_data_type":"Dolby Vision RPU Data"}]}]}"#)
        #expect(unlabeled.lacksUsableBaseLayer)
    }

    @Test func missingColorTagsAreAssumedAndWritten() throws {
        let plan = try planned(try outcome { $0.colorPrimaries = nil; $0.colorSpace = nil }.0)
        #expect(plan.notes.contains { $0.code == .hdrColorAssumed })
        #expect(plan.video?.filters.contains(.tagHDR(hlg: false)) == true)
    }

    @Test func unusualColorIsKeptButNotToneMapped() throws {
        let p3: (inout VideoProperties) -> Void = { $0.colorPrimaries = "smpte432" }
        #expect(blockingCodes(try outcome(p3).0).isEmpty)
        #expect(blockingCodes(try outcome(p3) { $0.edits.toneMapHDR = true }.0) == [.hdrUnsupported])
    }

    @Test func captionsNeedSDR() throws {
        #expect(blockingCodes(try outcome(edit: { $0.edits.captions = [Caption(text: "Hi")] }).0).contains(.hdrUnsupported))
        #expect(!blockingCodes(try outcome(edit: { $0.edits.captions = [Caption(text: "Hi")]; $0.edits.toneMapHDR = true }).0).contains(.hdrUnsupported))
    }

    @Test func aFileThatLostItsHDRFailsTheCheck() throws {
        let (outcome, media) = try outcome()
        let expected = try planned(outcome).expected
        func hdrMismatch(_ media: MediaAsset) -> Bool {
            OutputVerifier.mismatches(expected, actual: media).contains { if case .hdr = $0 { true } else { false } }
        }
        let sdr = try asset("av-basic")
        #expect(!hdrMismatch(media))
        #expect(hdrMismatch(sdr))
    }
}
