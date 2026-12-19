import Foundation
import Testing
@testable import ConversionCore

/// M8 planning (specification section 6.3): ordered and repeated segments, speed with pitch
/// kept, reverse admission, fades inside the output, the three replacement audio policies,
/// explicit range conversion, filter availability, and saved recipes.
@Suite("Timeline (M8)")
struct TimelineTests {

    func plan(_ name: String = "av-basic", _ edit: (inout EditRecipe) -> Void) throws -> Planner.Outcome {
        try planned(name, preset: PresetRegistry.generalMP4, capabilities: try ffmpeg9Capabilities()) { edit(&$0.edits) }
    }

    func arguments(_ plan: ConversionPlan) throws -> [String] {
        try #require(FFmpegArguments.encode(plan, inputPath: "/in.mp4", outputPath: "/s/out.mp4"))
    }

    @Test func segmentsKeepTheirOrderAndRepeatsWithOneInputEach() throws {
        let plan = try planned(try plan { $0.segments = [range("1", "1.5"), range("0", "0.5"), range("1", "1.5")] })
        let timeline = try #require(plan.timeline)
        #expect(timeline.segments == [range("1", "1.5"), range("0", "0.5"), range("1", "1.5")])
        #expect(plan.trim == nil && plan.expected.duration == time("1.5"))
        #expect(plan.notes.contains(.segmentsJoined))
        let arguments = try arguments(plan)
        // Each segment is its own input with the same accurate seek as a single trim.
        #expect(arguments.filter { $0 == "-i" }.count == 3)
        #expect(arguments.adjacent("-ss", "1.000000") && arguments.adjacent("-t", "0.500000"))
        #expect(graph(arguments) == "[0:1]aresample=async=1:first_pts=0,apad,atrim=duration=0.500000[a0];"
                + "[1:1]aresample=async=1:first_pts=0,apad,atrim=duration=0.500000[a1];[2:1]aresample=async=1:first_pts=0,apad,atrim=duration=0.500000[a2];"
                + "[0:0][a0][1:0][a1][2:0][a2]concat=n=3:v=1:a=1[vcat][acat];[vcat]null[vout];[acat]anull[aout]")
        #expect(arguments.adjacent("-map", "[vout]") && arguments.adjacent("-map", "[aout]") && !arguments.contains("-filter:v"))
        // A tolerance of one more frame per joined segment.
        #expect(plan.expected.durationTolerance == MediaTime(value: 4, timescale: 30)!)
    }

    @Test func joinedVideosAreWholeInputsAfterTheSegments() throws {
        let sound = try #require(JoinedClip(try asset("av-basic", path: "/Users/test/Movies/b.mp4")))
        let silent = try #require(JoinedClip(try asset("video-only", path: "/Users/test/Movies/c.mp4")))
        let plan = try planned(try plan { $0.trim = range("0", "1"); $0.joinedClips = [sound, silent] })
        #expect(plan.expected.duration == .seconds(5) && plan.timeline?.readInputs == 3)
        #expect(plan.notes.contains(.segmentsJoined))
        let arguments = try arguments(plan)
        #expect(arguments.filter { $0 == "-i" }.count == 3)
        #expect(arguments.adjacent("-i", "file:/Users/test/Movies/b.mp4") && arguments.adjacent("-i", "file:/Users/test/Movies/c.mp4"))
        // A video without sound joins with silence of its length.
        #expect(graph(arguments) == "[0:1]aresample=async=1:first_pts=0,apad,atrim=duration=1.000000[a0];"
                + "[1:1]aresample=async=1:first_pts=0,apad,atrim=duration=2.000000[a1];anullsrc=r=48000:cl=stereo,atrim=duration=2.000000[a2];"
                + "[0:0][a0][1:0][a1][2:0][a2]concat=n=3:v=1:a=1[vcat][acat];[vcat]null[vout];[acat]anull[aout]")
        // Joining needs the same picture, and can't loop or burn in subtitles.
        let odd = try #require(JoinedClip(try asset("odd-dimensions", path: "/Users/test/Movies/d.mp4")))
        #expect(blockingCodes(try self.plan { $0.joinedClips = [odd] }) == [.timelineInvalid])
        var recipe = EditRecipe.none
        recipe.joinedClips = [sound]
        #expect(recipe.changesTimeline && recipe.changesTiming, "a soft subtitle track can't follow a joined timeline")
    }

    @Test func speedScalesDurationAndKeepsPitchByDefault() throws {
        let double = try planned(try plan { $0.speed = PlaybackSpeed(Rational(2, 1)!) })
        #expect(double.expected.duration == .seconds(1))
        #expect(graph(try arguments(double)) == "[0:0]setpts=PTS*1/2[vout];[0:1]atempo=2[aout]")
        let quarter = try planned(try plan { $0.speed = PlaybackSpeed(Rational(1, 4)!) })
        #expect(quarter.expected.duration == .seconds(8))
        #expect(graph(try arguments(quarter)).hasSuffix("[0:1]atempo=0.5,atempo=0.5[aout]"))
        #expect(TimelineGraph.atempo(Rational(3, 1)!) == ["atempo=2", "atempo=1.5"])
        #expect(TimelineGraph.atempo(Rational(3, 4)!) == ["atempo=0.75"])
        // Mute is explicit and reported.
        let muted = try planned(try plan { $0.speed = PlaybackSpeed(Rational(3, 2)!); $0.speedAudio = .mute })
        #expect(muted.audio == nil && muted.expected.audio == nil && muted.notes.contains(.audioLeftOut))
        #expect(try arguments(muted).contains("-an"))
        // Only offered speeds.
        #expect(blockingCodes(try plan { $0.speed = PlaybackSpeed(Rational(7, 3)!) }) == [.timelineInvalid])
    }

    @Test func geometryAndFadesFollowTheCanonicalOrder() throws {
        let plan = try planned(try plan {
            $0.trim = range("0.5", "1.5")
            $0.speed = PlaybackSpeed(Rational(2, 1)!)
            $0.crop = CropRect(x: 0, y: 0, width: 160, height: 120)
            $0.fadeIn = time("0.1")
            $0.fadeOut = time("0.2")
            $0.frameRate = .constant(Rational(25, 1)!)
        })
        #expect(plan.expected.duration == time("0.5"))
        #expect(graph(try arguments(plan)) == "[0:0]setpts=PTS*1/2,crop=160:120:0:0:exact=1,fade=t=in:st=0:d=0.100000,"
                + "fade=t=out:st=0.300000:d=0.200000,fps=25/1[vout];[0:1]atempo=2,afade=t=in:st=0:d=0.100000,afade=t=out:st=0.300000:d=0.200000[aout]")
        // Fades never extend the output.
        #expect(blockingCodes(try self.plan { $0.fadeIn = .seconds(1); $0.fadeOut = time("1.5") }) == [.fadeInvalid])
        let silentFades = try planned(try self.plan { $0.fadeIn = time("0.5"); $0.fadeAudio = false })
        #expect(!graph(try arguments(silentFades)).contains("afade"))
    }

    @Test func reverseIsAdmittedOnlyWithinTheMemoryBudget() throws {
        let short = try planned(try plan { $0.reverse = true })
        #expect(graph(try arguments(short)) == "[0:0]reverse[vout];[0:1]areverse[aout]")
        let silent = try planned(try plan { $0.reverse = true; $0.reverseAudio = false })
        #expect(silent.audio == nil && silent.notes.contains(.audioLeftOut))
        // 60 s of 1280×720 4:2:0 at 30 fps is about 2.5 GB of decoded frames: refused before running.
        var long = try asset("av-basic")
        long.container.duration = .seconds(60)
        for index in long.streams.indices {
            long.streams[index].duration = .seconds(60)
            long.streams[index].video?.width = 1280
            long.streams[index].video?.height = 720
        }
        var draft = ConversionDraft.make(for: long, outputDirectory: "/Users/test/Movies")
        draft.edit { $0.edits.reverse = true }
        guard case .blocked(let issues) = Planner.plan(draft, in: Planner.Context(asset: long, toolchain: testToolchain, capabilities: nil), planID: "p"),
              let issue = issues.first(where: { $0.code == .reverseTooLong }) else {
            Issue.record("a long reverse is refused")
            return
        }
        #expect(issue.message.contains("MB of memory") && issue.recovery?.contains("seconds") == true)
        // Reversing a smaller picture fits: the estimate uses the final size.
        draft.edit { $0.edits.resize = .width(320) }
        if case .blocked(let issues) = Planner.plan(draft, in: Planner.Context(asset: long, toolchain: testToolchain, capabilities: nil), planID: "p") {
            #expect(!issues.contains(.reverseTooLong), "\(issues)")
        }
    }

    func replacement(seconds: String, policy: AudioDurationPolicy) -> ReplacementAudio {
        ReplacementAudio(source: SourceIdentity(path: "/Users/test/Music/song.m4a", resolvedPath: "/Users/test/Music/song.m4a",
                                                device: 1, inode: 9, size: 100, modificationTimeNanoseconds: 1),
                         streamIndex: 0, codecName: "aac", channels: 2, duration: time(seconds), policy: policy)
    }

    @Test func replacementAudioPoliciesDefineTheDuration() throws {
        // Fit to Video: the video's 2 s; shorter audio is padded with silence, longer audio cut.
        let fit = try planned(try plan { $0.replacementAudio = replacement(seconds: "1", policy: .fitToVideo) })
        #expect(fit.expected.duration == .seconds(2) && fit.audio?.channels == 2 && fit.omitted.contains { $0.index == 1 })
        let fitArguments = try arguments(fit)
        #expect(fitArguments.suffix(from: fitArguments.firstIndex(of: "-filter_complex")! - 4).prefix(4) == ["-protocol_whitelist", "file,pipe", "-i", "file:/Users/test/Music/song.m4a"])
        #expect(graph(fitArguments) == "[0:0]null[vout];[1:0]apad=whole_dur=2.000000,atrim=duration=2.000000[aout]")

        // Loop Video to Audio: 5 s of audio repeats the 2 s video three times, then cuts at 5 s.
        let loop = try planned(try plan { $0.replacementAudio = replacement(seconds: "5", policy: .loopVideo) })
        #expect(loop.expected.duration == .seconds(5) && loop.timeline?.segments.count == 3)
        #expect(graph(try arguments(loop)) == "[0:0][1:0][2:0]concat=n=3:v=1:a=0[vcat];[vcat]trim=duration=5.000000[vout];[3:0]atrim=duration=5.000000[aout]")

        // Keep Audio Length: longer audio holds the last frame; shorter audio cuts the video.
        let hold = try planned(try plan { $0.replacementAudio = replacement(seconds: "3.5", policy: .keepAudioLength) })
        #expect(hold.expected.duration == time("3.5") && hold.timeline?.holdLastFrame == time("1.5"))
        #expect(graph(try arguments(hold)).hasPrefix("[0:0]tpad=stop_mode=clone:stop_duration=1.500000[vout]"))
        let cut = try planned(try plan { $0.replacementAudio = replacement(seconds: "1.25", policy: .keepAudioLength) })
        #expect(cut.expected.duration == time("1.25"))
        #expect(graph(try arguments(cut)).hasPrefix("[0:0]trim=duration=1.250000[vout]"))
        // Fades apply to the final duration, on the replacement audio too.
        let faded = try planned(try plan { $0.replacementAudio = replacement(seconds: "3", policy: .keepAudioLength); $0.fadeOut = .seconds(1) })
        #expect(graph(try arguments(faded)).hasSuffix("atrim=duration=3.000000,afade=t=out:st=2.000000:d=1.000000[aout]"))
        // Audio copy can't follow a replacement or any timeline edit.
        #expect(blockingCodes(try planned("av-basic", preset: PresetRegistry.generalMP4, capabilities: try ffmpeg9Capabilities()) {
            $0.edits.replacementAudio = replacement(seconds: "1", policy: .fitToVideo)
            $0.audioEncoding.encoder = .copy
        }) == [.copyUnsupported])
    }

    /// Code review R09 / D22: admission counts the inputs FFmpeg will open — segments after
    /// repeats, the replacement audio, and every caption or image — not each limit separately.
    @Test func expandedTimelinesAreBoundedByTotalInputs() throws {
        let twenty = Array(repeating: range("0", "1"), count: 20)
        // The review's case: 20 segments × 50 repeats would open 1,001 inputs.
        let reviewCase = try plan { $0.segments = twenty; $0.replacementAudio = replacement(seconds: "1000", policy: .loopVideo) }
        guard case .blocked(let issues) = reviewCase else {
            Issue.record("1,001 inputs must not plan")
            return
        }
        #expect(issues.contains { $0.code == .timelineInvalid && $0.message.contains("1001 inputs") }, "\(issues.map(\.message))")

        // 20 segments × 3 repeats + audio = 61 inputs: allowed.
        let looped = try planned(try plan { $0.segments = twenty; $0.replacementAudio = replacement(seconds: "60", policy: .loopVideo) })
        #expect(looped.timeline?.segments.count == 60 && looped.timeline?.nextInput == 61)
        #expect(try arguments(looped).filter { $0 == "-i" }.count == 61)
        // Captions are inputs too: three more reach the limit exactly; a fourth exceeds it.
        let full = try planned(try plan {
            $0.segments = twenty
            $0.replacementAudio = replacement(seconds: "60", policy: .loopVideo)
            $0.captions = (1...3).map { Caption(text: "Caption \($0)") }
        })
        #expect(full.timeline?.nextInput == EditCompiler.defaultMaximumTimelineInputs)
        #expect(blockingCodes(try plan {
            $0.segments = twenty
            $0.replacementAudio = replacement(seconds: "60", policy: .loopVideo)
            $0.captions = (1...4).map { Caption(text: "Caption \($0)") }
        }) == [.timelineInvalid])
        // Without repeats the separate limits still apply as before.
        #expect(try planned(try plan { $0.segments = twenty }).timeline?.nextInput == 20)
    }

    /// The limit is a setting (D22): a higher one admits more inputs, the same for preview and
    /// export, and values outside the accepted range are clamped.
    @Test func theInputLimitIsConfigurable() throws {
        let media = try asset("av-basic")
        var draft = ConversionDraft.make(for: media, outputDirectory: "/Users/test/Movies")
        draft.edit {
            $0.edits.segments = Array(repeating: range("0", "1"), count: 20)
            $0.edits.replacementAudio = replacement(seconds: "60", policy: .loopVideo)
            $0.edits.captions = (1...4).map { Caption(text: "Caption \($0)") } // 65 inputs
        }
        func outcome(_ limit: Int) -> Planner.Outcome {
            Planner.plan(draft, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: nil, maximumTimelineInputs: limit),
                         planID: "p")
        }
        #expect(blockingCodes(outcome(64)) == [.timelineInvalid])
        let raised = try planned(outcome(128))
        #expect(raised.timeline?.nextInput == 65)
        guard case .compiled(let preview, _)? = Planner.compileEdits(draft.settings, asset: media, maximumTimelineInputs: 128) else {
            Issue.record("the preview admits it with the same limit")
            return
        }
        #expect(preview.timeline == raised.timeline)
        if case .compiled? = Planner.compileEdits(draft.settings, asset: media) { Issue.record("the default limit still refuses it") }
        // Below the range: clamped up to 8, so a plain 20-segment timeline is still refused, not crashed.
        var segments = draft
        segments.edit { $0.edits.replacementAudio = nil; $0.edits.captions = [] }
        #expect(blockingCodes(Planner.plan(segments, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: nil,
                                                                          maximumTimelineInputs: 0), planID: "p")) == [.timelineInvalid])
        #expect(try planned(Planner.plan(segments, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: nil,
                                                                       maximumTimelineInputs: 5000), planID: "p")).timeline?.nextInput == 20)
    }

    @Test func aHugeAudioToVideoRatioIsRejectedWithoutTrapping() throws {
        let outcome = try plan { $0.replacementAudio = replacement(seconds: "999999999999.999", policy: .loopVideo) }
        guard case .blocked(let issues) = outcome else {
            Issue.record("must not plan")
            return
        }
        #expect(issues.contains { $0.code == .timelineInvalid })
    }

    @Test func twoPassAnalysisUsesTheSameVideoGraphWithoutAudio() throws {
        let plan = try planned(try planned("av-basic", preset: PresetRegistry.generalMP4, capabilities: try ffmpeg9Capabilities()) {
            $0.edits.segments = [range("1", "2"), range("0", "1")]
            $0.video.rateControl = .targetSize(bytes: 1 << 20)
        })
        let pass1 = try #require(FFmpegArguments.encode(plan, inputPath: "/in.mp4", outputPath: "/s/o.mp4", pass: .init(number: 1, logPrefix: "/s/pass")))
        let pass2 = try #require(FFmpegArguments.encode(plan, inputPath: "/in.mp4", outputPath: "/s/o.mp4", pass: .init(number: 2, logPrefix: "/s/pass")))
        #expect(graph(pass1) == "[0:0][1:0]concat=n=2:v=1:a=0[vcat];[vcat]null[vout]")
        #expect(graph(pass2) == "[0:1]aresample=async=1:first_pts=0,apad,atrim=duration=1.000000[a0];[1:1]aresample=async=1:first_pts=0,apad,atrim=duration=1.000000[a1];"
                + "[0:0][a0][1:0][a1]concat=n=2:v=1:a=1[vcat][acat];[vcat]null[vout];[acat]anull[aout]")
        #expect(pass1.contains("-an") && !pass1.contains("[aout]"))
    }

    @Test func perFrameEffectsAndRangeConversionChangeSamplesAndTags() throws {
        let plan = try planned(try self.plan { $0.deinterlace = true; $0.denoise = .medium })
        #expect(plan.timeline == nil, "per-frame effects use the simple path")
        let effectArguments = try arguments(plan)
        #expect(effectArguments.adjacent("-filter:v", "bwdif=mode=send_frame:parity=auto:deint=all,hqdn3d=4:3:6:4.5"))

        var full = try asset("av-basic")
        full.streams[0].video?.colorRange = "pc"
        var draft = ConversionDraft.make(for: full, outputDirectory: "/Users/test/Movies")
        draft.edit { $0.edits.rangeConversion = .fullToLimited }
        let converted = try planned(Planner.plan(draft, in: Planner.Context(asset: full, toolchain: testToolchain, capabilities: try ffmpeg9Capabilities()), planID: "p"))
        let convertedArguments = try arguments(converted)
        #expect(convertedArguments.adjacent("-filter:v", "scale=in_range=full:out_range=limited") && convertedArguments.adjacent("-color_range", "tv"))
        #expect(convertedArguments.adjacent("-movflags", "+faststart+write_colr"), "MP4 needs a colr atom for the limited-range tag")
        #expect(converted.expected.video!.colorRange == "tv")
        // The wrong direction, or an untagged source, is refused rather than guessed.
        draft.edit { $0.edits.rangeConversion = .limitedToFull }
        #expect(blockingCodes(Planner.plan(draft, in: Planner.Context(asset: full, toolchain: testToolchain, capabilities: nil), planID: "p")) == [.rangeConversionInvalid])
        #expect(blockingCodes(try self.plan { $0.rangeConversion = .fullToLimited }).contains(.rangeConversionInvalid))
        // Verification checks the tag: the untouched full-range source is not what was promised.
        #expect(OutputVerifier.mismatches(converted.expected, actual: full).contains { if case .colorRange = $0 { true } else { false } })
    }

    @Test func missingFiltersExplainOnlyTheAffectedEdit() throws {
        var caps = try ffmpeg9Capabilities()
        caps.filters = ["concat", "setpts", "fade"] // No reverse, atempo, bwdif …
        let outcome = try planned("av-basic", preset: PresetRegistry.generalMP4, capabilities: caps) { $0.edits.reverse = true }
        guard case .blocked(let issues) = outcome else { Issue.record("blocked"); return }
        #expect(issues.filter { $0.code == .filterUnavailable }.map(\.message).sorted()
                == ["This FFmpeg installation does not include the areverse filter these edits need.",
                    "This FFmpeg installation does not include the reverse filter these edits need."])
        // Plain conversion still works with the same FFmpeg.
        #expect(blockingCodes(try planned("av-basic", preset: PresetRegistry.generalMP4, capabilities: caps)).isEmpty)
    }

    @Test func temporalStillsReadOnlyAShortPreroll() throws {
        let video = try #require(try asset("av-basic").stream(at: 0)?.video)
        var recipe = EditRecipe()
        recipe.denoise = .strong
        recipe.segments = [range("10", "50"), range("0", "5")]
        recipe.fadeIn = time("0.5")
        let timeline = try #require(EditCompiler.compile(recipe, video: video, sourceDuration: .seconds(60), alignment: .none).edits)
        // Edited 30 s is source 40 s: the read starts 2 s earlier, at source 38 s, shifted to 28 s.
        let still = try #require(PreviewArguments.still(sourcePath: "/in.mp4", videoStreamIndex: 0, edits: timeline, at: .seconds(30), outputPath: "/p.png"))
        #expect(still.adjacent("-ss", "38.000000") && still.adjacent("-ss", "30.000000"))
        #expect(still.contains { $0.contains("setpts=PTS+28.000000/TB") })
        // Edited 41 s is 1 s into the second segment: the preroll stops at the cut.
        let afterCut = try #require(PreviewArguments.still(sourcePath: "/in.mp4", videoStreamIndex: 0, edits: timeline, at: .seconds(41), outputPath: "/p.png"))
        #expect(afterCut.adjacent("-t", "5.000000") && afterCut.contains { $0.contains("setpts=PTS+40.000000/TB") })

        // Without a timeline the read starts on the export's 23.976 fps grid: frame 671 at 671671/24000 s.
        recipe = EditRecipe()
        recipe.frameRate = .constant(Rational(24000, 1001)!)
        let plain = try #require(EditCompiler.compile(recipe, video: video, sourceDuration: .seconds(60), alignment: .none).edits)
        #expect(plain.timeline == nil)
        let start = MediaTime(value: 671_671, timescale: 24000)!
        let grid = try #require(PreviewArguments.still(sourcePath: "/in.mp4", videoStreamIndex: 0, edits: plain, at: .seconds(30), outputPath: "/p.png"))
        #expect(grid.adjacent("-ss", Timecode.ffmpegSeconds(start)))
        #expect(grid.adjacent("-ss", Timecode.ffmpegSeconds(.seconds(30).subtracting(start)!)))
    }

    @Test func previewsUseTheExportGraphCutOnTheOutputSide() throws {
        let media = try asset("av-basic")
        let video = try #require(media.stream(at: 0)?.video)
        var recipe = EditRecipe()
        recipe.segments = [range("1", "2"), range("0", "1")]
        recipe.fadeIn = time("0.5")
        guard case .compiled(let edits, _) = EditCompiler.compile(recipe, video: video, sourceDuration: media.duration,
                                                                  alignment: .none, audio: .init(streamIndex: 1, properties: media.stream(at: 1)?.audio)) else {
            Issue.record("compiles")
            return
        }
        #expect(PreviewArguments.sourceTime(forEdited: .seconds(1), edits: edits) == .zero, "first frame of the second segment")
        #expect(PreviewArguments.isWithinOutput(time("1.5"), edits: edits) && !PreviewArguments.isWithinOutput(.seconds(2), edits: edits))
        let still = try #require(PreviewArguments.still(sourcePath: "/in.mp4", videoStreamIndex: 0, edits: edits, at: time("1.5"), outputPath: "/p.png"))
        #expect(still.adjacent("-ss", "1.500000") && still.adjacent("-frames:v", "1") && still.adjacent("-compression_level", "1"))
        #expect(still.firstIndex(of: "-filter_complex")! < still.lastIndex(of: "-ss")!, "output-side seek after the graph")
        // 1.5 s is 0.5 s into the second segment (0–1): only that read, from 0.5 s, shifted to 1.5 s.
        #expect(still.filter { $0 == "-i" }.count == 1 && still.adjacent("-ss", "0.500000") && still.adjacent("-t", "0.500000"))
        #expect(still.contains { $0.contains("setpts=PTS+1.500000/TB") && $0.contains("fade=t=in:st=0") })
        var reversed = edits
        reversed.timeline?.reverse = true
        let full = try #require(PreviewArguments.still(sourcePath: "/in.mp4", videoStreamIndex: 0, edits: reversed, at: time("1.5"), outputPath: "/p.png"))
        #expect(full.filter { $0 == "-i" }.count == 2 && !full.contains { $0.contains("setpts=PTS+") }, "reverse decodes the whole output")
        let window = try #require(PreviewArguments.sampleWindow(startingAt: .seconds(1), seconds: 5, edits: edits))
        let sample = try #require(PreviewArguments.sample(sourcePath: "/in.mp4", videoStreamIndex: 0, audioStreamIndex: 1, audioChannels: 1,
                                                          edits: edits, window: window, outputPath: "/p.mp4"))
        #expect(sample.adjacent("-t", "1.000000") && sample.contains("[aout]") && sample.contains { $0.contains("fade=t=in") })
    }

    @Test func playheadMapsTrimGapsRepeatsAndSpeed() throws {
        let media = try asset("av-basic")
        let video = try #require(media.stream(at: 0)?.video)
        var recipe = EditRecipe(trim: range("0.5", "1.5"))
        let trimmed = try #require(EditCompiler.compile(recipe, video: video, sourceDuration: media.duration, alignment: .none).edits)
        #expect(PreviewArguments.editedTime(forSource: time("0.25"), edits: trimmed) == .zero)
        #expect(PreviewArguments.editedTime(forSource: time("1.25"), edits: trimmed) == time("0.75"))
        #expect(PreviewArguments.sourceTime(forEdited: time("0.75"), edits: trimmed) == time("1.25"))
        #expect(PreviewArguments.editedTime(forSource: time("1.75"), edits: trimmed) == .seconds(1))

        recipe.trim = nil
        recipe.segments = [range("0", "0.5"), range("1", "1.5"), range("0", "0.5")]
        recipe.speed = PlaybackSpeed(Rational(2, 1)!)
        let edited = try #require(EditCompiler.compile(recipe, video: video, sourceDuration: media.duration, alignment: .none).edits)
        let timeline = try #require(edited.timeline)
        #expect(timeline.editedTime(forSource: time("0.25")) == time("0.125"))
        #expect(timeline.sourceTime(forEdited: time("0.625")) == time("0.25"))
        #expect(timeline.editedTime(forSource: time("0.75")) == time("0.25"))
        #expect(timeline.sourceTime(forEdited: time("0.25")) == .seconds(1))
        #expect(timeline.editedTime(forSource: time("1.25")) == time("0.375"))
        #expect(timeline.sourceTime(forEdited: time("0.375")) == time("1.25"))
        #expect(timeline.editedTime(forSource: time("1.75")) == timeline.duration)
    }

    @Test func playheadMapsReverseAndRejectsHeldAndJoinedFrames() throws {
        let clip = try #require(JoinedClip(try asset("av-basic", path: "/join.mp4")))
        let reversed = try planned(try plan {
            $0.trim = range("0.5", "1.5")
            $0.speed = PlaybackSpeed(Rational(2, 1)!)
            $0.reverse = true
            $0.joinedClips = [clip]
        })
        let timeline = try #require(reversed.timeline)
        let lastSourceFrame = MediaTime(value: 44, timescale: 30)!
        #expect(timeline.sourceTime(forEdited: time("0.999")) == nil, "the frame is still in the joined clip")
        #expect(timeline.sourceTime(forEdited: .seconds(1)) == lastSourceFrame)
        #expect(timeline.editedTime(forSource: lastSourceFrame) == .seconds(1))
        #expect(timeline.sourceTime(forEdited: MediaTime(value: 89, timescale: 60)!) == time("0.5"))

        let held = try planned(try plan { $0.replacementAudio = replacement(seconds: "3", policy: .keepAudioLength) })
        let hold = try #require(held.timeline)
        #expect(hold.sourceTime(forEdited: time("1.5")) == time("1.5"))
        #expect(hold.sourceTime(forEdited: .seconds(2)) == nil)
        #expect(hold.sourceTime(forEdited: time("2.5")) == nil)
        let joined = try planned(try plan { $0.joinedClips = [clip] })
        #expect(joined.timeline?.sourceTime(forEdited: .seconds(2)) == nil)
    }

    /// Synthesized Codable (D24): every stored edit is saved and loaded; a recipe missing one fails.
    @Test func timelineRecipesRoundTrip() throws {
        let old = #"{"rotation":90,"flipHorizontal":false,"flipVertical":true,"resize":{"original":{}},"frameRate":{"preserve":{}}}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(EditRecipe.self, from: Data(old.utf8)) }
        var full = EditRecipe()
        full.segments = [range("0", "1"), range("1", "2")]
        full.speed = PlaybackSpeed(Rational(3, 2)!)
        full.fadeOut = time("0.3")
        full.replacementAudio = replacement(seconds: "1", policy: .loopVideo)
        #expect(try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(full)) == full)
    }
}
