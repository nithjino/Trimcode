import ConversionCore
import Foundation
import Testing
@testable import ConversionRuntime

/// M8 acceptance with real FFmpeg (specification section 12, M8). Oracles are decoded frames:
/// a "ramp" source whose luma encodes its frame number (Y = 2 × frame, lossless) shows exactly
/// which source frame each output frame came from; flash/beep markers show sync; FFmpeg's
/// astats and silencedetect measure pitch, loudness, and silence.
@Suite(
    "Effects integration",
    .integrationFixtures,
    .timeLimit(.minutes(10))
)
struct EffectsIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()

    struct Export {
        var source: MediaAsset
        var plan: ConversionPlan
        var path: String
    }

    func make(_ scratch: Scratch, _ name: String, _ arguments: [String]) async throws -> String {
        let path = scratch.path(name)
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-v", "error", "-y"] + arguments + ["file:" + path])
        guard result.succeeded else { throw PlanningFixtures.Failure("making \(name): \(String(decoding: result.standardError, as: UTF8.self))") }
        return path
    }

    /// 160×120, 30 fps, Y = 2 × frame number, lossless H.264, with a 440 Hz mono tone.
    func ramp(_ scratch: Scratch, seconds: Int = 4) async throws -> String {
        try await make(scratch, "ramp.mp4", [
            "-f", "lavfi", "-i", "nullsrc=size=160x120:rate=30:duration=\(seconds),geq=lum='min(2*N,255)':cb=128:cr=128",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=\(seconds)",
            "-c:v", "libx264", "-qp", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k", "-shortest",
        ])
    }

    func tone(_ scratch: Scratch, _ name: String, seconds: String, frequency: Int = 1000) async throws -> String {
        try await make(scratch, name, ["-f", "lavfi", "-i", "sine=frequency=\(frequency):sample_rate=48000:duration=\(seconds)",
                                       "-ac", "2", "-c:a", "aac", "-b:a", "128k"])
    }

    func export(_ source: String, in scratch: Scratch, name: String = UUID().uuidString,
                _ edit: (inout ConversionDraft.Settings) -> Void) async throws -> Export {
        let service = await toolchain()
        let snapshot = await service.validatedSnapshot()
        let asset = try await MediaInspector(runner: runner).inspect(path: source, ffprobePath: tools.ffprobePath, assetID: "src")
        let out = scratch.path("Out-" + name)
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        var draft = ConversionDraft.make(for: asset, outputDirectory: out)
        draft.edit(edit)
        let outcome = Planner.plan(draft, in: Planner.Context(asset: asset, toolchain: snapshot.fingerprint,
                                                              capabilities: snapshot.capabilities?.capabilities), planID: name)
        guard case .planned(let plan) = outcome else { throw PlanningFixtures.Failure("did not plan: \(outcome)") }
        let job = ConversionJob(plan: plan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1))
        let outcomeOfJob = await job.run()
        guard case .completed(let published) = outcomeOfJob else { throw PlanningFixtures.Failure("did not complete: \(outcomeOfJob)") }
        // The job's own verification already compared the duration with the planned one.
        #expect(MediaInspector.isUnchanged(asset.source), "the source is never modified")
        return Export(source: asset, plan: plan, path: published.path)
    }

    /// Mean luma of every decoded frame, in order.
    func lumas(_ path: String) async throws -> [Double] {
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-nostats", "-v", "info", "-i", "file:" + path,
                                       "-vf", "signalstats,metadata=print:key=lavfi.signalstats.YAVG", "-an", "-f", "null", "-"])
        return String(decoding: result.standardError, as: UTF8.self).components(separatedBy: "lavfi.signalstats.YAVG=").dropFirst()
            .compactMap { Double($0.prefix { !$0.isWhitespace }) }
    }

    /// Source frame numbers of a ramp-derived output.
    func frames(_ path: String) async throws -> [Int] {
        try await lumas(path).map { Int(($0 / 2).rounded()) }
    }

    func duration(_ path: String) async throws -> Double {
        let asset = try await MediaInspector(runner: runner).inspect(path: path, ffprobePath: tools.ffprobePath, assetID: "d")
        return asset.duration?.seconds ?? 0
    }

    /// FFmpeg astats summary value (e.g. "Zero crossings rate", "RMS level dB") over `window`.
    func audioStat(_ path: String, _ key: String, from start: String = "0", length: String? = nil) async throws -> Double? {
        var filter = "atrim=start=\(start)"
        if let length { filter += ":duration=\(length)" }
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-nostats", "-v", "info", "-i", "file:" + path, "-vn",
                                       "-af", filter + ",astats", "-f", "null", "-"])
        let log = String(decoding: result.standardError, as: UTF8.self)
        guard let range = log.range(of: key + ":", options: .backwards) else { return nil }
        return Double(log[range.upperBound...].trimmingCharacters(in: .whitespaces).prefix { !$0.isWhitespace })
    }

    func silences(_ path: String) async throws -> [Double] {
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-nostats", "-i", "file:" + path, "-vn",
                                       "-af", "silencedetect=noise=-40dB:d=0.1", "-f", "null", "-"])
        return String(decoding: result.standardError, as: UTF8.self).components(separatedBy: "silence_start:").dropFirst()
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces).prefix { !$0.isWhitespace }) }
    }

    func near(_ value: Int, _ expected: Int, _ tolerance: Int = 1) -> Bool { abs(value - expected) <= tolerance }

    // MARK: Ranges

    @Test func reorderedAndRepeatedRangesPlayInTheListedOrder() async throws {
        let scratch = try Scratch()
        let export = try await export(try await ramp(scratch), in: scratch) {
            $0.edits.segments = [range("2", "2.5"), range("0", "0.5"), range("2", "2.5")]
        }
        let order = try await frames(export.path)
        #expect(order.count == 45, "15 frames per segment: \(order.count)")
        guard order.count == 45 else { return }
        #expect(near(order[0], 60) && near(order[14], 74) && near(order[15], 0) && near(order[29], 14) && near(order[30], 60) && near(order[44], 74),
                "\(order)")
        #expect(abs(try await duration(export.path) - 1.5) < 0.1)
    }

    @Test func joinedVideosPlayInOrderWithSilenceForOnesWithout() async throws {
        let scratch = try Scratch()
        let first = try await ramp(scratch, seconds: 2)
        // A second, silent video of the same size (D34): one second of Y = 200.
        let silent = try await make(scratch, "silent.mp4", ["-f", "lavfi", "-i", "nullsrc=size=160x120:rate=30:duration=1,geq=lum=200:cb=128:cr=128",
                                                            "-c:v", "libx264", "-qp", "0", "-pix_fmt", "yuv420p"])
        let asset = try await MediaInspector(runner: runner).inspect(path: silent, ffprobePath: tools.ffprobePath, assetID: "j")
        let clip = try #require(JoinedClip(asset))
        let export = try await export(first, in: scratch) { $0.edits.joinedClips = [clip] }
        #expect(abs(try await duration(export.path) - 3.0) < 0.1)
        let order = try await frames(export.path)
        #expect(order.count == 90 && near(order[59], 59) && near(order[60], 100) && near(order[89], 100), "\(order)")
        let joined = try #require(try await audioStat(export.path, "RMS level dB", from: "2.1"))
        #expect(joined < -60, "the silent video joins with silence: \(joined) dB")
    }

    @Test func joinedRangesKeepAudioAndVideoInSync() async throws {
        let scratch = try Scratch()
        // av-sync: a flash and a beep together at 1, 2, 3 s (audio stream offset by 0.25 s).
        let export = try await export(PlanningFixtures.path("av-sync"), in: scratch) {
            $0.edits.segments = [range("1.5", "2.5"), range("0.5", "1.5")]
        }
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-nostats", "-i", "file:" + export.path,
                                       "-vf", "blackdetect=d=0.03:pix_th=0.10", "-af", "silencedetect=noise=-30dB:d=0.05", "-f", "null", "-"])
        let log = String(decoding: result.standardError, as: UTF8.self)
        func values(_ key: String) -> [Double] {
            log.components(separatedBy: key).dropFirst().compactMap { Double($0.trimmingCharacters(in: .whitespaces).prefix { !$0.isWhitespace && $0 != "|" }) }
                .filter { $0 < 1.9 }
        }
        let flashes = values("black_end:"), beeps = values("silence_end:")
        #expect(flashes.count == 2 && beeps.count == 2, "flashes \(flashes), beeps \(beeps)")
        for (flash, expected) in zip(flashes, [0.5, 1.5]) { #expect(abs(flash - expected) < 0.05, "flash at \(flash)") }
        for (flash, beep) in zip(flashes, beeps) { #expect(abs(flash - beep) < 0.05, "beep \(beep) vs flash \(flash) across the join") }
    }

    @Test func joiningASegmentWhoseAudioStartsLateKeepsTheDuration() async throws {
        let scratch = try Scratch()
        // av-sync's audio starts 0.25 s after its video, so the segment starting at 0 has an audio gap.
        let export = try await export(PlanningFixtures.path("av-sync"), in: scratch) {
            $0.edits.segments = [range("0", "1"), range("2", "3")]
            $0.edits.speed = PlaybackSpeed(Rational(2, 1)!)
            $0.edits.fadeIn = time("0.2")
        }
        #expect(abs(try await duration(export.path) - 1.0) < 0.1, "1 s of output, not 1.23 s")
        let streams = try await MediaInspector(runner: runner).inspect(path: export.path, ffprobePath: tools.ffprobePath, assetID: "o").streams
        for stream in streams { #expect(abs((stream.duration?.seconds ?? 0) - 1.0) < 0.1, "stream \(stream.index) is 1 s long") }
    }

    // MARK: Speed and reverse

    @Test func speedChangesDurationButNotPitch() async throws {
        let scratch = try Scratch()
        let source = try await ramp(scratch, seconds: 2)
        let export = try await export(source, in: scratch) { $0.edits.speed = PlaybackSpeed(Rational(2, 1)!) }
        #expect(abs(try await duration(export.path) - 1.0) < 0.1)
        let order = try await frames(export.path)
        #expect(order.count >= 58 && near(order.first ?? -9, 0) && near(order.last ?? -9, 59), "every frame, twice as fast: \(order.count)")
        let sourceRate = try #require(try await audioStat(source, "Zero crossings rate"))
        let outputRate = try #require(try await audioStat(export.path, "Zero crossings rate"))
        #expect(abs(outputRate / sourceRate - 1) < 0.05, "pitch kept: \(outputRate) vs \(sourceRate) (a naive speed-up doubles it)")
    }

    @Test func reverseReversesTheFramesAndLongReversesAreRefused() async throws {
        let scratch = try Scratch()
        let export = try await export(try await ramp(scratch, seconds: 2), in: scratch) { $0.edits.reverse = true }
        let order = try await frames(export.path)
        #expect(order.count == 60 && near(order.first ?? -9, 59) && near(order.last ?? -9, 0), "\(order.prefix(3))…\(order.suffix(3))")
        #expect(zip(order, order.dropFirst()).allSatisfy { $0 >= $1 }, "descending")
        let reversed = try #require(export.plan.timeline)
        for (index, actual) in order.enumerated() {
            let edited = MediaTime(value: Int64(index), timescale: 30)!
            let source = try #require(reversed.sourceTime(forEdited: edited))
            #expect(source == MediaTime(value: Int64(59 - index), timescale: 30))
            #expect(near(actual, Int((source.seconds * 30).rounded())))
            #expect(reversed.editedTime(forSource: source) == edited)
        }

        // 60 s of 720p would buffer about 2.5 GB: refused before anything runs.
        let long = try await MediaInspector(runner: runner).inspect(path: PlanningFixtures.path("long-av"), ffprobePath: tools.ffprobePath, assetID: "long")
        var draft = ConversionDraft.make(for: long, outputDirectory: scratch.directory)
        draft.edit { $0.edits.reverse = true }
        let snapshot = await PlanningFixtures.snapshot(runner: runner, tools: tools)
        let outcome = Planner.plan(draft, in: Planner.Context(asset: long, toolchain: snapshot.fingerprint, capabilities: snapshot.capabilities?.capabilities), planID: "p")
        if case .blocked(let issues) = outcome {
            #expect(issues.contains(.reverseTooLong), "\(issues)")
        } else {
            Issue.record("a 60 s 720p reverse must be refused")
        }
    }

    // MARK: Fades

    @Test func fadesStayInsideTheDuration() async throws {
        let scratch = try Scratch()
        let source = try await make(scratch, "bright.mp4", [
            "-f", "lavfi", "-i", "color=c=white:size=160x120:rate=30:duration=2", "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest",
        ])
        let export = try await export(source, in: scratch) { $0.edits.fadeIn = time("0.5"); $0.edits.fadeOut = time("0.5") }
        #expect(abs(try await duration(export.path) - 2.0) < 0.1, "fades never extend the output")
        let luma = try await lumas(export.path)
        #expect(luma.count == 60)
        guard luma.count == 60 else { return }
        #expect(luma[0] < 25 && luma[59] < 40 && luma[30] > 200, "black → white → black: \(luma[0]), \(luma[30]), \(luma[59])")
        let start = try #require(try await audioStat(export.path, "RMS level dB", from: "0", length: "0.05"))
        let middle = try #require(try await audioStat(export.path, "RMS level dB", from: "1", length: "0.05"))
        #expect(start < middle - 15, "audio fades in with the picture: \(start) vs \(middle) dB")
    }

    // MARK: Replacement audio

    @Test func replacementAudioPoliciesBehaveExactlyAsSpecified() async throws {
        let scratch = try Scratch()
        let video = try await ramp(scratch, seconds: 2)
        func replacement(_ path: String, _ policy: AudioDurationPolicy) async throws -> ReplacementAudio {
            let asset = try await MediaInspector(runner: runner).inspect(path: path, ffprobePath: tools.ffprobePath, assetID: "r")
            let stream = try #require(asset.audioStreams.first)
            return ReplacementAudio(source: asset.source, streamIndex: stream.index, codecName: stream.codecName, channels: stream.audio?.channels,
                                    duration: try #require(asset.duration), policy: policy)
        }
        let short = try await tone(scratch, "short.m4a", seconds: "1")
        let long = try await tone(scratch, "long.m4a", seconds: "3")

        // Fit to Video: the video's length; shorter audio continues as silence.
        let shortFit = try await replacement(short, .fitToVideo)
        let fitShort = try await export(video, in: scratch, name: "fit-short") { $0.edits.replacementAudio = shortFit }
        #expect(abs(try await duration(fitShort.path) - 2.0) < 0.1)
        let silence = try await silences(fitShort.path)
        #expect(silence.contains { abs($0 - 1.0) < 0.1 }, "silence after the 1 s audio: \(silence)")
        let longFit = try await replacement(long, .fitToVideo)
        let fitLong = try await export(video, in: scratch, name: "fit-long") { $0.edits.replacementAudio = longFit }
        #expect(abs(try await duration(fitLong.path) - 2.0) < 0.1, "longer audio is cut")

        // Loop Video to Audio: 3 s, the edited video starting again at 2 s.
        let longLoop = try await replacement(long, .loopVideo)
        let loop = try await export(video, in: scratch, name: "loop") { $0.edits.replacementAudio = longLoop }
        #expect(abs(try await duration(loop.path) - 3.0) < 0.1)
        let loopFrames = try await frames(loop.path)
        #expect(loopFrames.count == 90 && near(loopFrames[59], 59) && near(loopFrames[60], 0) && near(loopFrames[89], 29), "\(loopFrames.count)")

        // Keep Audio Length: longer audio holds the last frame; shorter audio cuts the video.
        let longKeep = try await replacement(long, .keepAudioLength)
        let hold = try await export(video, in: scratch, name: "hold") { $0.edits.replacementAudio = longKeep }
        #expect(abs(try await duration(hold.path) - 3.0) < 0.1)
        let held = try await frames(hold.path)
        #expect(held.count >= 89 && held.suffix(29).allSatisfy { near($0, 59) }, "the last frame is held: \(held.suffix(5))")
        let shortKeep = try await replacement(short, .keepAudioLength)
        let cut = try await export(video, in: scratch, name: "cut") { $0.edits.replacementAudio = shortKeep }
        #expect(abs(try await duration(cut.path) - 1.0) < 0.1)

        // The replacement, not the source tone, is what plays (1 kHz vs 440 Hz).
        let rate = try #require(try await audioStat(fitLong.path, "Zero crossings rate"))
        #expect(abs(rate - 2000.0 / 48_000) < 0.004, "zero-crossing rate \(rate)")
    }

    // MARK: Range conversion

    @Test func rangeConversionChangesSamplesAndTagsTogether() async throws {
        let scratch = try Scratch()
        let full = try await make(scratch, "full.mp4", [
            "-f", "lavfi", "-i", "color=c=black:size=160x120:rate=30:duration=1",
            "-vf", "scale=out_range=full,format=yuvj420p", "-c:v", "libx264", "-qp", "0", "-color_range", "pc",
        ])
        let limited = try await export(full, in: scratch, name: "to-limited") { $0.edits.rangeConversion = .fullToLimited }
        let limitedAsset = try await MediaInspector(runner: runner).inspect(path: limited.path, ffprobePath: tools.ffprobePath, assetID: "l")
        #expect(limitedAsset.videoStreams.first?.video?.colorRange == "tv")
        let limitedLuma = try await lumas(limited.path)
        #expect(limitedLuma.allSatisfy { abs($0 - 16) < 2 }, "full black (0) became limited black (16): \(limitedLuma.prefix(3))")

        let fullAgain = try await export(limited.path, in: scratch, name: "to-full") { $0.edits.rangeConversion = .limitedToFull }
        let fullAsset = try await MediaInspector(runner: runner).inspect(path: fullAgain.path, ffprobePath: tools.ffprobePath, assetID: "f")
        #expect(fullAsset.videoStreams.first?.video?.colorRange == "pc")
        #expect(try await lumas(fullAgain.path).allSatisfy { $0 < 2 }, "limited black (16) became full black (0)")
    }

    // MARK: Combined edits and preview

    @Test func combinedTrimSpeedCropFadeMatchesPreviewAndDuration() async throws {
        let scratch = try Scratch()
        let source = try await ramp(scratch)
        let export = try await export(source, in: scratch) {
            $0.edits.trim = range("0.5", "3.5")
            $0.edits.speed = PlaybackSpeed(Rational(2, 1)!)
            $0.edits.crop = CropRect(x: 40, y: 20, width: 80, height: 80)
            $0.edits.fadeIn = time("0.5")
        }
        #expect(export.plan.expected.duration == time("1.5"))
        #expect(abs(try await duration(export.path) - 1.5) < 0.1)
        let video = try #require(export.source.stream(at: 0)?.video)
        guard case .compiled(let edits, _) = EditCompiler.compile(export.plan.edits, video: video, sourceDuration: export.source.duration,
                                                                  alignment: .init(width: 2, height: 2, codecName: "H.264"),
                                                                  audio: .init(streamIndex: 1, properties: export.source.stream(at: 1)?.audio)) else {
            Issue.record("compiles")
            return
        }
        #expect(edits.timeline == export.plan.timeline && edits.filters == export.plan.video!.filters, "preview and export share one plan")
        let snapshot = await PlanningFixtures.snapshot(runner: runner, tools: tools)
        let service = PreviewService(runner: runner, directory: scratch.root.appending(path: "previews"))
        for seconds in ["0.25", "1"] {
            let request = PreviewService.Request(kind: .still, ffmpegPath: tools.ffmpegPath, toolchain: try #require(snapshot.fingerprint),
                                                 source: export.source.source) { output in
                PreviewArguments.still(sourcePath: source, videoStreamIndex: 0, edits: edits, at: time(seconds), outputPath: output)
            }
            let still = try await service.generate(request).path(percentEncoded: false)
            let stillLuma = try #require(try await lumas(still).first)
            let outputFrame = try await make(scratch, "frame-\(seconds).png", ["-ss", seconds, "-i", "file:" + export.path, "-frames:v", "1", "-c:v", "png", "-update", "1"])
            let outputLuma = try #require(try await lumas(outputFrame).first)
            #expect(abs(stillLuma - outputLuma) < 3, "edited still at \(seconds) s (\(stillLuma)) matches the export (\(outputLuma)), fade included")
        }
    }
}
