import Testing
@testable import ConversionCore

/// M7 planning (specification sections 5.3, 5.4, 8.2): target-size budgets and two-pass
/// arguments, VideoToolbox gating, stream copy, and rate controls that never leak.
@Suite("Advanced encoding (M7)")
struct AdvancedEncodingTests {
    func outcome(_ name: String = "av-basic", preset: Preset = PresetRegistry.generalMP4,
                 hardware: [EncoderID: HardwareStatus] = hardwareUsable, edit: (inout ConversionDraft.Settings) -> Void = { _ in }) throws -> Planner.Outcome {
        try planned(name, preset: preset, capabilities: try ffmpeg9Capabilities(), hardware: hardware, edit: edit)
    }

    // MARK: Target size

    @Test func budgetArithmeticFollowsTheSpecification() throws {
        // 10 MiB over 60 s with 128 kb/s audio: 10 × 2^20 × 8 × 0.97 / 60 − 128 000.
        let budget = try TargetSizeBudget.budget(targetBytes: 10 << 20, duration: .seconds(60), audioBitsPerSecond: 128_000,
                                                 videoRange: 100_000...200_000_000).get()
        let expected: Double = Double(10 << 20) * 8 * 0.97 / 60 - 128_000
        #expect(budget.videoBitsPerSecond == Int(expected.rounded(.down)))
        #expect(budget.videoBitsPerSecond == 1_228_158 && budget.reserveFraction == 0.03)

        #expect(TargetSizeBudget.budget(targetBytes: 1 << 20, duration: nil, audioBitsPerSecond: 0, videoRange: 1...10) == .failure(.durationUnknown))
        #expect(TargetSizeBudget.budget(targetBytes: 1 << 20, duration: .seconds(1), audioBitsPerSecond: nil, videoRange: 1...10_000_000)
                == .failure(.audioNotBudgetable))
        guard case .failure(.tooSmall(let minimum)) = TargetSizeBudget.budget(targetBytes: 100_000, duration: .seconds(60),
                                                                             audioBitsPerSecond: 128_000, videoRange: 100_000...200_000_000) else {
            Issue.record("a tiny budget is rejected, not encoded into mush")
            return
        }
        // The suggested minimum really is enough.
        let atMinimum = try TargetSizeBudget.budget(targetBytes: minimum, duration: .seconds(60), audioBitsPerSecond: 128_000,
                                                    videoRange: 100_000...200_000_000).get()
        #expect(atMinimum.videoBitsPerSecond >= 100_000)
        guard case .failure(.tooLarge) = TargetSizeBudget.budget(targetBytes: 50 << 30, duration: .seconds(10), audioBitsPerSecond: 0,
                                                                 videoRange: 100_000...200_000_000) else {
            Issue.record("a budget above the encoder's range is rejected")
            return
        }
    }

    @Test func oversizeRetriesGetSmallerAndStop() throws {
        let budget = SizeBudget(targetBytes: 10_000_000, videoBitsPerSecond: 1_000_000, audioBitsPerSecond: 128_000, reserveFraction: 0.03)
        let smaller = try #require(TargetSizeBudget.recalculated(budget, actualBytes: 11_000_000, videoRange: 100_000...200_000_000))
        #expect(smaller.videoBitsPerSecond == Int((1_000_000.0 * 10 / 11 * 0.97).rounded(.down)))
        #expect(smaller.targetBytes == budget.targetBytes)
        #expect(TargetSizeBudget.recalculated(budget, actualBytes: 9_000_000, videoRange: 100_000...200_000_000) == nil, "not oversize")
        #expect(TargetSizeBudget.recalculated(budget, actualBytes: 900_000_000, videoRange: 100_000...200_000_000) == nil,
                "below the encoder's minimum: no endless retries")
    }

    @Test func targetSizePlansTwoIdenticalPassesWithoutFileSizeTruncation() throws {
        let plan = try planned(try outcome { $0.video.rateControl = .targetSize(bytes: 2 << 20); $0.edits.rotation = .clockwise90 })
        let budget = try #require(plan.video!.budget)
        #expect(plan.video!.passCount == 2 && plan.expected.sizeLimitBytes == 2 << 20)
        #expect(budget.audioBitsPerSecond == 160_000)
        #expect(plan.notes.contains(.twoPassPlanned))

        let prefix = "/staging/.VideoConverter-a/pass"
        #expect(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/s/out.mp4") == nil, "a two-pass plan needs a pass")
        let first = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/s/out.mp4", pass: .init(number: 1, logPrefix: prefix)))
        let second = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/s/out.mp4", pass: .init(number: 2, logPrefix: prefix)))
        for arguments in [first, second] {
            #expect(!arguments.contains("-fs"), "never truncate to meet a size")
            #expect(arguments.adjacent("-b:v", String(budget.videoBitsPerSecond)) && !arguments.contains("-crf"))
            #expect(arguments.adjacent("-passlogfile", prefix) && arguments.adjacent("-filter:v", "transpose=clock"))
        }
        #expect(first.adjacent("-pass", "1") && first.suffix(3) == ["-f", "null", "-"] && first.contains("-an"))
        #expect(!first.contains("0:1"), "pass 1 analyses video only")
        #expect(second.adjacent("-pass", "2") && second.adjacent("-map", "0:1") && second.adjacent("-c:a", "aac"))
        #expect(second.suffix(3) == ["-f", "mp4", "file:/s/out.mp4"])
        // Everything that shapes the video is the same in both passes.
        func video(_ arguments: [String]) -> [String] {
            arguments.filter { !["-an", "-map", "0:1", "-c:a", "aac", "-b:a", "160000", "-ac", "1", "-pass", "1", "2", "-movflags", "+faststart",
                                 "-f", "mp4", "null", "-", "file:/s/out.mp4"].contains($0) }
        }
        #expect(video(first) == video(second))
        #expect(FFmpegArguments.Pass.files(logPrefix: prefix).allSatisfy { $0.hasPrefix(prefix) })
    }

    @Test func targetSizeIsRefusedWhereItCannotBeHonest() throws {
        // Uncompressed audio cannot be budgeted.
        #expect(blockingCodes(try outcome(preset: PresetRegistry.editingMOV) {
            $0.video = .init(encoder: .libx264, rateControl: .targetSize(bytes: 5 << 20), speed: "medium")
        }) == [.targetSizeInvalid])
        // Unknown length.
        var media = try asset("av-basic")
        media.container.duration = nil
        for index in media.streams.indices { media.streams[index].duration = nil }
        var draft = ConversionDraft.make(for: media, outputDirectory: "/Users/test/Movies")
        draft.edit { $0.video.rateControl = .targetSize(bytes: 5 << 20) }
        #expect(blockingCodes(Planner.plan(draft, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: try ffmpeg9Capabilities()),
                                           planID: "p")).contains(.targetSizeInvalid))
        // Not offered for encoders without a tested two-pass path.
        #expect(!ProfileRegistry.videoEncoders[.libx265]!.rateModes.contains(.targetSize))
        #expect(ProfileRegistry.videoEncoders[.libx264]!.rateModes.contains(.targetSize))
        #expect(ProfileRegistry.videoEncoders[.libvpxVP9]!.rateModes.contains(.targetSize))
        #expect(!ProfileRegistry.videoEncoders[.h264VideoToolbox]!.rateModes.contains(.targetSize))
    }

    // MARK: Hardware

    @Test func videoToolboxIsOfferedOnlyAfterItsSmokeTestPasses() throws {
        let fast = PresetRegistry.fastMP4
        let caps = try ffmpeg9Capabilities()
        #expect(PresetRegistry.unavailableReason(fast, capabilities: caps)?.hasPrefix("Checking") == true)
        #expect(blockingCodes(try outcome(preset: fast, hardware: [:])) == [.hardwareUnchecked])

        let broken: [EncoderID: HardwareStatus] = [.h264VideoToolbox: .unusable(reason: "the test encode failed: Error: cannot create compression session")]
        #expect(PresetRegistry.unavailableReason(fast, capabilities: caps, hardware: broken)?.contains("compression session") == true)
        guard case .blocked(let issues) = try outcome(preset: fast, hardware: broken),
              let issue = issues.first(where: { $0.code == .hardwareUnusable }) else {
            Issue.record("listed-but-unusable hardware blocks with a reason")
            return
        }
        #expect(issue.message.contains("cannot create compression session") && issue.recovery == "Choose H.264 (x264) instead.")

        let plan = try planned(try outcome(preset: fast))
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/s/out.mp4"))
        #expect(arguments.adjacent("-c:v", "h264_videotoolbox") && arguments.adjacent("-allow_sw", "0") && arguments.adjacent("-b:v", "8000000"))
        #expect(arguments.adjacent("-profile:v", "high") && !arguments.contains("-crf") && arguments.adjacent("-pix_fmt", "yuv420p"))

        let hevc = try planned(try outcome(preset: fast) { $0.video = .init(encoder: .hevcVideoToolbox, rateControl: .averageBitrate(bitsPerSecond: 5_000_000), speed: "default") })
        let hevcArguments = try #require(FFmpegArguments.encode(hevc, inputPath: "/in", outputPath: "/s/out.mp4"))
        #expect(hevcArguments.adjacent("-tag:v", "hvc1") && hevcArguments.adjacent("-profile:v", "main"))
        // Hardware paths are limited to tested MP4/MOV.
        #expect(!ProfileRegistry.containers[.matroska]!.videoEncoders.contains(.h264VideoToolbox))
        #expect(ProfileRegistry.videoEncoders[.h264VideoToolbox]?.softwareEquivalent == .libx264)
    }

    #if os(Linux)
    /// The upload comes after every other filter: alone, in a simple chain, and inside a timeline's graph.
    @Test func vaapiUploadsFramesAfterEveryOtherFilter() throws {
        var caps = try ffmpeg9Capabilities()
        caps.encoders.insert("h264_vaapi")
        func arguments(_ edit: (inout EditRecipe) -> Void) throws -> [String] {
            let plan = try planned(try planned("av-basic", preset: PresetRegistry.generalMP4, capabilities: caps) {
                $0 = FormatChanges.changeVideoEncoder($0, to: .h264VAAPI).settings
                edit(&$0.edits)
            })
            #expect(plan.expected.video?.pixelFormat == "yuv420p")
            return try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/s/out.mp4"))
        }
        let plain = try arguments { _ in }
        #expect(plain.adjacent("-filter:v", "format=nv12,hwupload") && plain.adjacent("-vaapi_device", "/dev/dri/renderD128"))
        #expect(try #require(plain.firstIndex(of: "-vaapi_device")) < #require(plain.firstIndex(of: "-i")))
        #expect(plain.adjacent("-c:v", "h264_vaapi") && plain.adjacent("-rc_mode", "VBR") && plain.adjacent("-b:v", "8000000") && plain.adjacent("-bsf:v", "extract_extradata") && !plain.contains("-pix_fmt"))

        let chain = try arguments { $0.resize = .width(160); $0.frameRate = .constant(Rational(24, 1)!) }
        let filters = try #require(chain.firstIndex(of: "-filter:v").map { chain[$0 + 1] })
        #expect(filters.contains("scale=160") && filters.contains("fps=24") && filters.hasSuffix(",format=nv12,hwupload"))

        let timeline = try arguments { $0.speed = PlaybackSpeed(Rational(2, 1)!) }
        let graph = try #require(timeline.firstIndex(of: "-filter_complex").map { timeline[$0 + 1] })
        #expect(graph.contains("format=nv12,hwupload[vout]") && !timeline.contains("-filter:v"))
    }
    #endif

    @Test func rateControlsNeverLeakBetweenEncoderFamilies() throws {
        let media = try asset("av-basic")
        var settings = ConversionDraft.make(for: media, outputDirectory: "/tmp").settings
        // CRF 23 means nothing to VideoToolbox: it starts from its own default bitrate.
        settings = FormatChanges.changeVideoEncoder(settings, to: .h264VideoToolbox).settings
        #expect(settings.video.rateControl == .averageBitrate(bitsPerSecond: 8_000_000) && settings.video.speed == "default")
        // A target size never carries over to another encoder, even one that supports it.
        settings = FormatChanges.changeVideoEncoder(settings, to: .libx264).settings
        settings.video.rateControl = .targetSize(bytes: 5 << 20)
        let vp9 = FormatChanges.changeVideoEncoder(settings, to: .libvpxVP9).settings
        #expect(vp9.video.rateControl == .quality(32))
        // Copy and back.
        let copied = FormatChanges.changeVideoEncoder(settings, to: .copy).settings
        #expect(copied.video.rateControl == .copy)
        #expect(FormatChanges.changeVideoEncoder(copied, to: .libx264).settings.video.rateControl == .quality(23))
    }

    @Test func softwareRetryIsExplicitAndKeepsTheBitrate() throws {
        let base = FormatChanges.apply(PresetRegistry.fastMP4, to: ConversionDraft.make(for: try asset("av-basic"), outputDirectory: "/tmp").settings)
        let retry = try #require(FormatChanges.softwareFallback(base))
        #expect(retry.settings.video.encoder == .libx264 && retry.settings.video.rateControl == .averageBitrate(bitsPerSecond: 8_000_000))
        #expect(retry.settings.video.speed == "medium" && retry.settings.presetID == nil, "no longer the Fast MP4 preset")
        #expect(FormatChanges.softwareFallback(retry.settings) == nil, "software encoders have no fallback")
    }

    // MARK: Stream copy

    @Test func copyKeepsCompatibleStreamsAsTheyAre() throws {
        let plan = try planned(try outcome {
            $0.video = .init(encoder: .copy, rateControl: .copy, speed: "default")
            $0.audioEncoding.encoder = .copy
        })
        #expect(plan.video!.isCopy && plan.audio?.isCopy == true && plan.summary == "MP4 · H.264 (kept) · AAC (kept)")
        #expect(plan.expected.video!.codec == .h264 && plan.expected.video!.width == 320 && plan.expected.video!.height == 240)
        #expect(plan.expected.video!.copiedGeometry?.sampleAspectRatio == Rational(1, 1)! && plan.expected.audio?.codec == .aac)
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/s/out.mp4"))
        #expect(arguments.adjacent("-c:v", "copy") && arguments.adjacent("-c:a", "copy"))
        #expect(!arguments.contains("-filter:v") && !arguments.contains("-pix_fmt") && !arguments.contains("-b:a") && !arguments.contains("-fps_mode"))

        // Non-square pixels and display matrices are kept, not normalized.
        let anamorphic = try planned(try outcome("anamorphic-sar") { $0.video = .init(encoder: .copy, rateControl: .copy, speed: "default") })
        #expect(anamorphic.expected.video!.copiedGeometry?.sampleAspectRatio != Rational(1, 1)!)
        #expect(!anamorphic.notes.contains(.squarePixelsApplied))
        let portrait = try planned(try outcome("portrait-rotation") { $0.video = .init(encoder: .copy, rateControl: .copy, speed: "default") })
        let portraitArguments = try #require(FFmpegArguments.encode(portrait, inputPath: "/in", outputPath: "/s/out.mp4"))
        #expect(!portraitArguments.contains { $0.hasPrefix("-display_rotation") } && !portrait.video!.clearsDisplayMatrix)
        if case .rotatedClockwise? = portrait.expected.video!.copiedGeometry?.orientation {} else { Issue.record("orientation kept") }
    }

    @Test func copyRejectsEditsTrimsAndIncompatibleMuxing() throws {
        let keepVideo: (inout ConversionDraft.Settings) -> Void = { $0.video = .init(encoder: .copy, rateControl: .copy, speed: "default") }
        #expect(blockingCodes(try outcome { keepVideo(&$0); $0.edits.trim = TimeRange(start: .zero, end: .seconds(1)) }) == [.copyUnsupported])
        #expect(blockingCodes(try outcome { keepVideo(&$0); $0.edits.crop = CropRect(x: 0, y: 0, width: 160, height: 120) }) == [.copyUnsupported])
        #expect(blockingCodes(try outcome { keepVideo(&$0); $0.edits.frameRate = .constant(Rational(25, 1)!) }) == [.copyUnsupported])
        // H.264 can't go into WebM as it is.
        #expect(blockingCodes(try outcome(preset: PresetRegistry.webm) { keepVideo(&$0) }) == [.copyUnsupported])
        // AAC can't go into WebM as it is; audio is never copied across a trim.
        #expect(blockingCodes(try outcome(preset: PresetRegistry.webm) { $0.audioEncoding.encoder = .copy }) == [.copyUnsupported])
        #expect(blockingCodes(try outcome {
            $0.audioEncoding.encoder = .copy
            $0.edits.trim = TimeRange(start: .zero, end: .seconds(1))
        }) == [.copyUnsupported])
        // Changing the container keeps the choice and lets the planner explain.
        let base = ConversionDraft.make(for: try asset("av-basic"), outputDirectory: "/tmp").settings
        let kept = FormatChanges.changeVideoEncoder(base, to: .copy).settings
        #expect(FormatChanges.changeContainer(kept, to: .webm).settings.video.encoder == .copy)
    }

    @Test func sharingLimitsRoundDownToWholeMiB() {
        #expect([10, 25, 50, 100].map { TargetSizeBudget.bytes(underMegabytes: $0) / TargetSizeBudget.bytesPerMiB } == [9, 23, 47, 95])
    }

    @Test func verificationAcceptsCopiedGeometryOnlyWhenPromised() throws {
        let anamorphic = try asset("anamorphic-sar")
        let copy = try planned(try outcome("anamorphic-sar") { $0.video = .init(encoder: .copy, rateControl: .copy, speed: "default") })
        #expect(!OutputVerifier.mismatches(copy.expected, actual: anamorphic).contains { if case .videoSize = $0 { true } else { false } })
        var reencode = copy.expected
        reencode.video?.copiedGeometry = nil
        #expect(OutputVerifier.mismatches(reencode, actual: anamorphic).contains { if case .videoSize = $0 { true } else { false } },
                "a re-encode must have square pixels")
    }
}
