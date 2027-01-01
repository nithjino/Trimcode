import Foundation
import Testing
@testable import ConversionCore

/// Capabilities parsed from the real FFmpeg 9.0.2 listings (no libvorbis in this build).
func ffmpeg9Capabilities() throws -> CapabilitySet {
    CapabilitySet(
        encoders: try CapabilityListParser.parseCodecs(fixture("ffmpeg-9.0.2", "encoders"), header: "Encoders:"),
        muxers: try CapabilityListParser.parseFormats(fixture("ffmpeg-9.0.2", "muxers"), muxing: true),
        filters: try CapabilityListParser.parseFilters(fixture("ffmpeg-9.0.2", "filters"))
    )
}

/// Both VideoToolbox encoders passed their smoke test (M7); hardware gating is tested separately.
let hardwareUsable: [EncoderID: HardwareStatus] = [.h264VideoToolbox: .usable, .hevcVideoToolbox: .usable,
                                                     .h264VAAPI: .usable, .hevcVAAPI: .usable]

func planned(_ name: String, preset: Preset, capabilities caps: CapabilitySet?, hardware: [EncoderID: HardwareStatus] = hardwareUsable,
             edit: (inout ConversionDraft.Settings) -> Void = { _ in }) throws -> Planner.Outcome {
    let media = try asset(name)
    var draft = ConversionDraft.make(for: media, preset: preset, outputDirectory: "/Users/test/Movies")
    draft.edit(edit)
    return Planner.plan(draft, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: caps, hardware: hardware), planID: "p")
}

@Suite("Format profiles (M4)")
struct FormatProfileTests {
    @Test func registryIsInternallyConsistent() {
        for container in ProfileRegistry.orderedContainers {
            #expect(!container.videoEncoders.isEmpty || container.audioOnly, "\(container.displayName) has a picture")
            #expect(!container.audioEncoders.isEmpty || container.id == .gif, "only GIF has no sound")
            for encoder in container.videoEncoders { #expect(ProfileRegistry.videoEncoders[encoder] != nil, "\(encoder)") }
            for encoder in container.audioEncoders { #expect(ProfileRegistry.audioEncoders[encoder] != nil, "\(encoder)") }
        }
        for profile in ProfileRegistry.videoEncoders.values {
            #expect(profile.supports(profile.defaultRateControl), "\(profile.encoder) default rate control")
            #expect(profile.speeds.contains { $0.value == profile.defaultSpeed }, "\(profile.encoder) default speed")
            #expect(!profile.rateModes.isEmpty)
        }
        for preset in PresetRegistry.builtIn {
            let container = ProfileRegistry.containers[preset.container]!
            #expect(container.audioOnly || container.videoEncoders.contains(preset.video.encoder), "\(preset.name) video")
            #expect(container.audioEncoders.isEmpty || container.audioEncoders.contains(preset.audio.encoder), "\(preset.name) audio")
            #expect(ProfileRegistry.videoEncoders[preset.video.encoder]!.supports(preset.video.rateControl), "\(preset.name) rate")
        }
    }

    /// Encoder-specific options each profile's arguments rely on.
    static let requiredOptions: [EncoderID: Set<String>] = [
        .libx264: ["crf", "preset"], .libx265: ["crf", "preset", "x265-params"],
        .libvpxVP9: ["crf", "deadline", "cpu-used", "row-mt"], .libvpx: ["deadline", "cpu-used"],
        .libsvtav1: ["crf", "preset"], .proresKS: ["profile"],
        .h264VideoToolbox: ["allow_sw", "profile"], .hevcVideoToolbox: ["allow_sw", "profile"], .gif: [],
        .h264VAAPI: ["rc_mode", "profile"], .hevcVAAPI: ["rc_mode", "profile"],
    ]

    /// Spec section 8.2 (D23): options are validated against encoder help fixtures, not assumed from versions.
    @Test func profilesOnlyUseOptionsAndFormatsTheEncoderAdvertises() throws {
        #expect(Set(Self.requiredOptions.keys) == Set(ProfileRegistry.videoEncoders.keys), "every profile lists its options")
        for profile in ProfileRegistry.videoEncoders.values {
            let required = Self.requiredOptions[profile.encoder] ?? []
            let vaapi = profile.uploadFilter(hdr: false) != nil // Listed only by FFmpeg on Linux, which reads frames from the card.
            let help = try #require(EncoderHelp.parse(fixture(vaapi ? "ffmpeg-8.1.4" : "ffmpeg-9.0.2", "help-encoder-\(profile.encoder.rawValue)"), encoder: profile.encoder.rawValue),
                                    "\(profile.encoder) help fixture")
            #expect(help.optionNames.isSuperset(of: required), "\(profile.encoder): missing \(required.subtracting(help.optionNames))")
            #expect(help.pixelFormats.contains(vaapi ? "vaapi" : profile.pixelFormat), "\(profile.encoder) pixel format \(profile.pixelFormat)")
        }
        let opus = try #require(EncoderHelp.parse(fixture("ffmpeg-9.0.2", "help-encoder-libopus"), encoder: "libopus"))
        #expect(opus.sampleRates.contains(ProfileRegistry.audioEncoders[.libopus]!.sampleRate!))
        #expect(EncoderHelp.parse(try fixture("ffmpeg-9.0.2", "help-encoder-libvorbis"), encoder: "libvorbis") == nil, "absent in this build")
        let muxers = try ffmpeg9Capabilities().muxers
        for container in ProfileRegistry.orderedContainers { #expect(muxers.contains(container.muxer), "\(container.muxer)") }
    }

    @Test func everyPresetPlansWithTheRealFFmpeg9Capabilities() throws {
        let caps = try ffmpeg9Capabilities()
        for preset in PresetRegistry.builtIn {
            #expect(PresetRegistry.unavailableReason(preset, capabilities: caps, hardware: hardwareUsable) == nil, "\(preset.name)")
            let plan = try planned(try planned("av-basic", preset: preset, capabilities: caps))
            #expect(plan.presetID == preset.id)
            let audioOnly = ProfileRegistry.containers[preset.container]!.audioOnly
            #expect(plan.expected.video?.codec == (audioOnly ? nil : ProfileRegistry.videoEncoders[preset.video.encoder]!.codec))
            #expect(plan.outputFileName.hasSuffix("." + ProfileRegistry.containers[preset.container]!.fileExtension))
        }
    }

    @Test func presetArgumentsMatchTheirProfiles() throws {
        let caps = try ffmpeg9Capabilities()
        func arguments(_ preset: Preset) throws -> [String] {
            let plan = try planned(try planned("av-basic", preset: preset, capabilities: caps))
            return try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/s/out"))
        }
        let hevc = try arguments(PresetRegistry.smallerHEVC)
        #expect(hevc.adjacent("-c:v", "libx265") && hevc.adjacent("-crf", "26") && hevc.adjacent("-tag:v", "hvc1"))
        #expect(hevc.adjacent("-x265-params", "log-level=error") && hevc.adjacent("-f", "mp4"))

        let webm = try arguments(PresetRegistry.webm)
        #expect(webm.adjacent("-c:v", "libvpx-vp9") && webm.adjacent("-crf", "32") && webm.adjacent("-b:v", "0"))
        #expect(webm.adjacent("-deadline", "good") && webm.adjacent("-cpu-used", "4") && webm.adjacent("-row-mt", "1"))
        #expect(webm.adjacent("-c:a", "libopus") && webm.adjacent("-b:a", "96000") && webm.adjacent("-ar", "48000"))
        #expect(webm.adjacent("-f", "webm") && !webm.contains("-movflags"))

        let av1 = try arguments(PresetRegistry.av1)
        #expect(av1.adjacent("-c:v", "libsvtav1") && av1.adjacent("-preset", "8") && av1.adjacent("-crf", "32") && av1.adjacent("-f", "matroska"))

        let prores = try arguments(PresetRegistry.editingMOV)
        #expect(prores.adjacent("-c:v", "prores_ks") && prores.adjacent("-profile:v", "2") && prores.adjacent("-pix_fmt", "yuv422p10le"))
        #expect(prores.adjacent("-c:a", "pcm_s16le") && !prores.contains("-b:a") && !prores.contains("-crf"))
        #expect(prores.adjacent("-f", "mov") && prores.adjacent("-movflags", "+faststart"))
    }

    @Test func expectedOutputFollowsTheProfile() throws {
        let caps = try ffmpeg9Capabilities()
        let prores = try planned(try planned("av-basic", preset: PresetRegistry.editingMOV, capabilities: caps))
        #expect(prores.expected.video!.pixelFormat == "yuv422p10le" && prores.expected.probeFormatName == "mov")
        #expect(prores.expected.audio?.codec == .pcmS16LE)
        let av1 = try planned(try planned("av-basic", preset: PresetRegistry.av1, capabilities: caps))
        #expect(av1.expected.probeFormatName == "matroska" && av1.expected.audio?.codec == .opus)
        #expect(av1.summary == "MKV · AV1 · Opus")
        let av1MP4 = try planned(try planned("av-basic", preset: PresetRegistry.generalMP4, capabilities: caps) {
            $0 = FormatChanges.changeVideoEncoder($0, to: .libsvtav1).settings
        })
        #expect(av1MP4.expected.probeFormatName == "mp4" && av1MP4.summary == "MP4 · AV1 · AAC")
    }

    @Test func vorbisAbsenceIsHandledCleanly() throws {
        let caps = try ffmpeg9Capabilities()
        let outcome = try planned("av-basic", preset: PresetRegistry.webm, capabilities: caps) { $0.audioEncoding = .init(encoder: .libvorbis, bitrate: 128_000, channels: .original) }
        guard case .blocked(let issues) = outcome else { Issue.record("Vorbis must not plan on this build"); return }
        let issue = try #require(issues.first { $0.code == .encoderUnavailable })
        #expect(issue.recovery?.contains("Opus") == true)
        // Choosing WebM never picks the missing encoder.
        let base = ConversionDraft.make(for: try asset("av-basic"), outputDirectory: "/tmp").settings
        let webm = FormatChanges.changeContainer(base, to: .webm, capabilities: caps).settings
        #expect(webm.audioEncoding.encoder == .libopus)
        // And a video-only export is unaffected by any audio encoder's absence.
        let videoOnly = try planned("av-basic", preset: PresetRegistry.webm, capabilities: caps) { $0.audio = .none; $0.audioEncoding.encoder = .libvorbis }
        #expect(try planned(videoOnly).audio == nil)
    }

    @Test func invalidCombinationsCannotReachExecution() throws {
        let caps = try ffmpeg9Capabilities()
        func codes(_ edit: (inout ConversionDraft.Settings) -> Void) throws -> Set<ValidationIssue.Code> {
            blockingCodes(try planned("av-basic", preset: PresetRegistry.generalMP4, capabilities: caps, edit: edit))
        }
        #expect(try codes { $0.video.encoder = .libvpxVP9; $0.video.speed = "4" } == [.combinationUnsupported]) // VP9 in MP4
        #expect(try codes { $0.video.encoder = .proresKS; $0.video.rateControl = .quality(2); $0.video.speed = "default" } == [.combinationUnsupported])
        #expect(try codes { $0.audioEncoding = .init(encoder: .libopus, bitrate: 96_000, channels: .original) } == [.combinationUnsupported])
        #expect(try codes { $0.video.rateControl = .quality(99) } == [.rateControlInvalid])
        #expect(try codes { $0.video.rateControl = .quality(22.5) } == [.rateControlInvalid])
        #expect(try codes { $0.video.rateControl = .averageBitrate(bitsPerSecond: 10) } == [.rateControlInvalid])
        #expect(try codes { $0.video.rateControl = .targetSize(bytes: 10_000) } == [.targetSizeInvalid], "far too small for 2 s")
        #expect(try codes { $0.video.speed = "ludicrous" } == [.rateControlInvalid])
        #expect(try codes { $0.audioEncoding.bitrate = 1 } == [.audioStreamUnsupported])
        #expect(blockingCodes(try planned("av-basic", preset: PresetRegistry.editingMOV, capabilities: caps) { $0.audioEncoding.bitrate = 128_000 })
                == [.audioStreamUnsupported], "PCM has no bitrate")
        #expect(blockingCodes(try planned("av-basic", preset: PresetRegistry.av1, capabilities: caps) {
            $0.video.rateControl = .averageBitrate(bitsPerSecond: 2_000_000)
        }) == [.rateControlInvalid], "SVT-AV1 profile offers quality only")
        #expect(blockingCodes(try planned("av-basic", preset: PresetRegistry.av1, capabilities: caps) {
            $0.video.rateControl = .targetSize(bytes: 1_000_000)
        }) == [.rateControlInvalid], "two-pass target size is x264 and VP9 only")
    }

    @Test func formatChangesNeverLeaveAnInvalidCombination() throws {
        let caps = try ffmpeg9Capabilities()
        let media = try asset("av-basic")
        let base = ConversionDraft.make(for: media, outputDirectory: "/tmp").settings
        // Every container × every starting preset yields a plannable combination.
        for preset in PresetRegistry.builtIn {
            for container in ProfileRegistry.containerOrder {
                let changed = FormatChanges.changeContainer(FormatChanges.apply(preset, to: base), to: container, capabilities: caps).settings
                var draft = ConversionDraft.make(for: media, outputDirectory: "/tmp")
                draft.edit { $0 = changed }
                let outcome = Planner.plan(draft, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: caps,
                                                                      hardware: hardwareUsable), planID: "p")
                guard case .planned(let plan) = outcome else {
                    Issue.record("\(preset.name) → \(container.rawValue): \(outcome)")
                    continue
                }
                #expect(plan.container.id == container)
                #expect(plan.outputFileName.hasSuffix("." + plan.container.fileExtension))
            }
        }
        let toWebM = FormatChanges.changeContainer(base, to: .webm, capabilities: caps)
        #expect(toWebM.settings.video.encoder == .libvpxVP9 && toWebM.settings.audioEncoding.encoder == .libopus)
        #expect(toWebM.settings.outputFileName == "av-basic-converted.webm")
        #expect(toWebM.changes.count == 2)
        let keepsHEVC = FormatChanges.changeContainer(FormatChanges.apply(PresetRegistry.smallerHEVC, to: base), to: .matroska, capabilities: caps)
        #expect(keepsHEVC.settings.video.encoder == .libx265 && keepsHEVC.changes.isEmpty, "HEVC MKV keeps the codec")
    }

    @Test func rateControlsDoNotLeakBetweenEncoderFamilies() throws {
        let base = ConversionDraft.make(for: try asset("av-basic"), outputDirectory: "/tmp").settings
        let prores = FormatChanges.apply(PresetRegistry.editingMOV, to: base) // quality 2 = ProRes 422
        let toH264 = FormatChanges.changeVideoEncoder(prores, to: .libx264).settings
        #expect(toH264.video.rateControl == .quality(23), "ProRes profile 2 must not become CRF 2")
        var crf18 = base
        crf18.video.rateControl = .quality(18)
        #expect(FormatChanges.changeVideoEncoder(crf18, to: .libx265).settings.video.rateControl == .quality(26), "x264 CRF is not x265 CRF")
        #expect(FormatChanges.changeVideoEncoder(crf18, to: .libx264).settings.video.rateControl == .quality(18), "same encoder keeps it")
        var bitrate = base
        bitrate.video.rateControl = .averageBitrate(bitsPerSecond: 4_000_000)
        #expect(FormatChanges.changeVideoEncoder(bitrate, to: .libvpxVP9).settings.video.rateControl == .averageBitrate(bitsPerSecond: 4_000_000))
        #expect(FormatChanges.changeVideoEncoder(bitrate, to: .libsvtav1).settings.video.rateControl == .quality(32), "no bitrate mode on SVT-AV1 profile")
        #expect(FormatChanges.changeVideoEncoder(base, to: .libvpxVP9).settings.video.speed == "4", "x264 speed names don't apply")
        let pcm = FormatChanges.changeAudioEncoder(base, to: .pcmS16LE).settings
        #expect(pcm.audioEncoding.bitrate == nil)
        #expect(FormatChanges.changeAudioEncoder(pcm, to: .aac).settings.audioEncoding.bitrate == 160_000)
    }

    @Test func averageBitrateTitleAndCustomSettings() throws {
        let caps = try ffmpeg9Capabilities()
        let plan = try planned(try planned("av-basic", preset: PresetRegistry.generalMP4, capabilities: caps) {
            $0.video.rateControl = .averageBitrate(bitsPerSecond: 2_500_000)
            $0.title = "  Holiday 2026  "
        })
        #expect(plan.presetID == nil, "customized settings are not reported as the preset")
        #expect(plan.title == "Holiday 2026")
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-b:v", "2500000") && !arguments.contains("-crf"))
        #expect(arguments.adjacent("-metadata", "title=Holiday 2026") && arguments.adjacent("-map_metadata", "-1"))
        let untitled = try planned(try planned("av-basic", preset: PresetRegistry.generalMP4, capabilities: caps) { $0.title = "   " })
        #expect(untitled.title == nil)
    }

    @Test func recordingDateIsKept() throws {
        #expect(ProbeNormalizer.timestamp("2026-12-15T10:04:05.000000Z") == "2026-12-15T10:04:05.000000Z")
        #expect(ProbeNormalizer.timestamp("2026-12-15 10:04:05") == "2026-12-15 10:04:05")
        #expect(ProbeNormalizer.timestamp("now") == nil && ProbeNormalizer.timestamp("2026-12-15;x=1") == nil)
        var media = try asset("av-basic")
        media.container.creationTime = "2026-12-15T10:04:05.000000Z"
        let draft = ConversionDraft.make(for: media, preset: PresetRegistry.generalMP4, outputDirectory: "/Users/test/Movies")
        let plan = try planned(Planner.plan(draft, in: Planner.Context(asset: media, toolchain: testToolchain,
                                                                       capabilities: try ffmpeg9Capabilities(), hardware: hardwareUsable), planID: "p"))
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-metadata", "creation_time=2026-12-15T10:04:05.000000Z"))
        #expect(arguments.adjacent("-map_metadata", "-1") && arguments.adjacent("-map_chapters", "-1"))
    }

    @Test func gifIsASilentPaletteEncode() throws {
        let caps = try ffmpeg9Capabilities()
        let plan = try planned(try planned("av-basic", preset: PresetRegistry.gif, capabilities: caps) { $0.video.rateControl = .quality(128) })
        #expect(plan.audio == nil && plan.expected.audio == nil && plan.notes.contains(.audioLeftOut))
        #expect(plan.outputFileName.hasSuffix(".gif") && plan.expected.video!.pixelFormat == "bgra")
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/s/out"))
        #expect(arguments.adjacent("-c:v", "gif") && arguments.adjacent("-pix_fmt", "pal8") && arguments.adjacent("-f", "gif"))
        #expect(arguments.contains("-an") && !arguments.contains("-crf"))
        #expect(arguments.adjacent("-filter:v", "split[pal0][pal1];[pal0]palettegen=max_colors=128:stats_mode=diff[pal2];[pal1][pal2]paletteuse=dither=bayer:bayer_scale=3"))
        // In a timeline the palette comes after everything else, frame rate included.
        let timed = try planned(try planned("av-basic", preset: PresetRegistry.gif, capabilities: caps) {
            $0.edits.fadeIn = .seconds(1)
            $0.edits.frameRate = .constant(Rational(12, 1)!)
        })
        let graph = graph(try #require(FFmpegArguments.encode(timed, inputPath: "/in", outputPath: "/s/out")))
        #expect(graph.hasSuffix("fade=t=in:st=0:d=1.000000,fps=12/1,split[pal0][pal1];[pal0]palettegen=max_colors=256:stats_mode=diff[pal2];[pal1][pal2]paletteuse=dither=bayer:bayer_scale=3[vout]"), "\(graph)")
        // Faster than 50 fps would play slowly.
        #expect(blockingCodes(try planned("av-basic", preset: PresetRegistry.gif, capabilities: caps) {
            $0.edits.frameRate = .constant(Rational(60, 1)!)
        }).contains(.frameRateInvalid))
    }

    @Test func audioOnlyFormatsLeaveThePictureOut() throws {
        let caps = try ffmpeg9Capabilities()
        let m4a = try planned(try planned("av-basic", preset: PresetRegistry.audioM4A, capabilities: caps))
        #expect(m4a.video == nil && m4a.expected.video == nil && m4a.summary == "M4A · AAC" && m4a.outputFileName.hasSuffix(".m4a"))
        let audio = try #require(m4a.audio)
        let arguments = try #require(FFmpegArguments.encode(m4a, inputPath: "/in", outputPath: "/s/out"))
        #expect(arguments.adjacent("-map", "0:\(audio.streamIndex)") && arguments.filter { $0 == "-map" }.count == 1)
        #expect(arguments.contains("-vn") && !arguments.contains("-c:v") && arguments.adjacent("-f", "ipod"))
        #expect(arguments.adjacent("-c:a", "aac") && arguments.adjacent("-b:a", "192000") && arguments.adjacent("-movflags", "+faststart"))

        let mp3 = try planned(try planned("av-basic", preset: PresetRegistry.audioMP3, capabilities: caps))
        let mp3Arguments = try #require(FFmpegArguments.encode(mp3, inputPath: "/in", outputPath: "/s/out"))
        #expect(mp3Arguments.adjacent("-c:a", "libmp3lame") && mp3Arguments.adjacent("-f", "mp3") && mp3.expected.audio?.codec == .mp3)

        // Switching to an audio-only format keeps the video settings for a later switch back.
        let base = ConversionDraft.make(for: try asset("av-basic"), preset: PresetRegistry.generalMP4, outputDirectory: "/tmp").settings
        let flac = FormatChanges.changeContainer(base, to: .flac, capabilities: caps).settings
        #expect(flac.audioEncoding.encoder == .flac && flac.video == base.video)

        // Timing and sound edits apply; the timeline graph has no picture.
        let timed = try planned(try planned("av-basic", preset: PresetRegistry.audioM4A, capabilities: caps) {
            $0.edits.segments = [TimeRange(start: .seconds(1), end: .seconds(2))!, TimeRange(start: .zero, end: .seconds(1))!]
            $0.edits.fadeIn = .seconds(1)
        })
        let timedArguments = try #require(FFmpegArguments.encode(timed, inputPath: "/in", outputPath: "/s/out"))
        let text = graph(timedArguments)
        #expect(text.contains("concat=n=2:v=0:a=1[acat]") && text.contains("afade=t=in") && !text.contains("[vout]"), "\(text)")
        #expect(timedArguments.adjacent("-map", "[aout]") && !timedArguments.contains("[vout]") && timedArguments.contains("-vn"))

        // Picture edits and a conversion without sound are refused.
        #expect(blockingCodes(try planned("av-basic", preset: PresetRegistry.audioM4A, capabilities: caps) {
            $0.edits.crop = CropRect(x: 0, y: 0, width: 160, height: 120)
        }).contains(.combinationUnsupported))
        #expect(blockingCodes(try planned("av-basic", preset: PresetRegistry.audioM4A, capabilities: caps) { $0.audio = .none })
            .contains(.audioStreamInvalid))

        // The check rejects a file that still has a picture.
        #expect(OutputVerifier.mismatches(m4a.expected, actual: try asset("av-basic")).contains(.videoStreamCount(expected: 0, actual: 1)))
    }

    @Test func proResKeepsOddHeightsButNotOddWidths() throws {
        let caps = try ffmpeg9Capabilities()
        let prores = try planned(try planned("odd-dimensions", preset: PresetRegistry.editingMOV, capabilities: caps))
        #expect(prores.video!.width == 320 && prores.video!.height == 241, "4:2:2 needs even widths only")
        let h264 = try planned(try planned("odd-dimensions", preset: PresetRegistry.generalMP4, capabilities: caps))
        #expect(h264.video!.width == 320 && h264.video!.height == 240)
    }
}
