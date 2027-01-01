import ConversionCore
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
import ImageIO
#else
import CLinux
#endif
import Testing
@testable import ConversionRuntime

/// M9 acceptance with real FFmpeg (specification section 12, M9): soft subtitle tracks keep
/// non-Latin text and punctuation, embedded stream selection is exact, missing libass explains
/// only burn-in, caption text stays literal, and overlay position, opacity, and timing match the
/// preview at export size. Hostile file names are used for every accessory file.
@Suite(
    "Subtitles integration",
    .integrationFixtures,
    .timeLimit(.minutes(10))
)
struct SubtitlesIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()
    static let hostile = "-x — Zoë 'quoted' [1] $(id); 50% #,=:"

    static let cues = [
        "日本語の字幕です",
        "مرحبا بالعالم",
        "Quotes \"double\" and 'single': [brackets] 50% {braces} \\back",
        "Two lines,\nsecond line ✨",
    ]

    func make(_ path: String, _ arguments: [String]) async throws {
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-v", "error", "-y"] + arguments + ["file:" + path])
        guard result.succeeded else { throw PlanningFixtures.Failure(String(decoding: result.standardError, as: UTF8.self)) }
    }

    /// Cue i from i × 0.4 s to i × 0.4 + 0.3 s.
    func srt(_ cues: [String], at path: String) throws {
        func stamp(_ milliseconds: Int) -> String {
            "00:00:" + String(format: "%02d,%03d", milliseconds / 1000, milliseconds % 1000)
        }
        let body = cues.enumerated().map { index, text in
            "\(index + 1)\n\(stamp(index * 400)) --> \(stamp(index * 400 + 300))\n\(text)\n"
        }.joined(separator: "\n")
        try body.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func video(_ scratch: Scratch, seconds: Int = 2, color: String = "black") async throws -> String {
        let path = scratch.path("video.mp4")
        try await make(path, ["-f", "lavfi", "-i", "color=c=\(color):size=320x240:rate=30:duration=\(seconds)",
                              "-f", "lavfi", "-i", "sine=duration=\(seconds)", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest"])
        return path
    }

    func inspect(_ path: String) async throws -> MediaAsset {
        try await MediaInspector(runner: runner).inspect(path: path, ffprobePath: tools.ffprobePath, assetID: UUID().uuidString)
    }

    func plan(_ asset: MediaAsset, destination: String, preset: Preset = PresetRegistry.generalMP4,
              _ edit: (inout ConversionDraft.Settings) -> Void) async throws -> (ConversionPlan, ToolchainService) {
        let service = await toolchain()
        let snapshot = await service.validatedSnapshot()
        var draft = ConversionDraft.make(for: asset, preset: preset, outputDirectory: destination)
        draft.edit(edit)
        let outcome = Planner.plan(draft, in: Planner.Context(asset: asset, toolchain: snapshot.fingerprint, capabilities: snapshot.capabilities?.capabilities),
                                   planID: UUID().uuidString)
        guard case .planned(let plan) = outcome else { throw PlanningFixtures.Failure("not planned: \(outcome)") }
        return (plan, service)
    }

    func run(_ plan: ConversionPlan, _ service: ToolchainService) async -> JobOutcome {
        await ConversionJob(plan: plan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1)).run()
    }

    func export(_ asset: MediaAsset, in scratch: Scratch, name: String, preset: Preset = PresetRegistry.generalMP4,
                _ edit: (inout ConversionDraft.Settings) -> Void) async throws -> (ConversionPlan, String) {
        let out = scratch.path("Out-" + name)
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        let (plan, service) = try await plan(asset, destination: out, preset: preset, edit)
        let outcome = await run(plan, service)
        guard case .completed(let output) = outcome else { throw PlanningFixtures.Failure("\(name) did not complete: \(outcome)") }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: out)) ?? []) == [output.fileName], "\(name): no staging or accessory files left")
        return (plan, output.path)
    }

    /// The text of every cue of the first subtitle track, via FFmpeg's SRT writer.
    func cueTexts(_ path: String) async throws -> [String] {
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-v", "error", "-i", "file:" + path, "-map", "0:s:0", "-c:s", "srt", "-f", "srt", "pipe:1"])
        let text = String(decoding: result.standardOutput, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        return text.components(separatedBy: "\n\n").compactMap { block -> String? in
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard lines.count >= 3 else { return nil }
            return lines.dropFirst(2).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
    }

    /// RGBA of pixel (x, y) of the first frame at or after `seconds`.
    func pixel(_ path: String, at seconds: String, x: Int, y: Int, scratch: Scratch) async throws -> (r: Int, g: Int, b: Int) {
        let png = scratch.path("frame-\(UUID().uuidString).png")
        try await make(png, ["-ss", seconds, "-i", "file:" + path, "-frames:v", "1", "-c:v", "png", "-pix_fmt", "rgb24", "-update", "1"])
        return try Self.pixel(png, x: x, y: y)
    }

    @Test func splitAndKeyedLayersRenderAtTheOutputPlayhead() async throws {
        let scratch = try Scratch()
        let striped = scratch.path("striped.mp4")
        try await make(striped, ["-f", "lavfi", "-i",
                                 "testsrc2=s=320x240:r=30:d=3,geq=lum='if(mod(floor(X/4),2),235,16)':cb=128:cr=128",
                                 "-c:v", "libx264", "-qp", "0", "-pix_fmt", "yuv420p"])
        let source = try await inspect(striped)
        let blur = BlurRegion(x: 0, y: 32, width: 80, height: 80)
        var recipe = EditRecipe()
        recipe.blurs = [blur]
        let duration = try #require(source.duration)
        var split = try #require(recipe.splitting(.blur(0), at: time("1.5"), duration: duration, frame: MediaTime(value: 1, timescale: 30)!))
        split.blurs[1].x = 240
        let (stepped, steppedPath) = try await export(source, in: scratch, name: "split") { $0.edits = split }
        let graph = try #require(FFmpegArguments.encode(stepped, inputPath: striped, outputPath: "/out.mp4")?
            .first { $0.contains("boxblur") })
        #expect(graph.contains("between(t,0.000000,1.500000)") && graph.contains("between(t,1.500000,3.000000)"))

        func frame(_ path: String, at seconds: String) async throws -> String {
            let png = scratch.path("frame-\(UUID().uuidString).png")
            try await make(png, ["-ss", seconds, "-i", "file:" + path, "-frames:v", "1", "-c:v", "png", "-update", "1"])
            return png
        }
        func variances(_ png: String) throws -> [Double] {
            let (width, _, pixels) = try Self.rgba(png)
            return [20, 140, 260].map { start in
                let samples = (start..<(start + 40)).map { Double(pixels[(72 * width + $0) * 4]) }
                let mean = samples.reduce(0, +) / Double(samples.count)
                return samples.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(samples.count)
            }
        }
        let before = try variances(await frame(steppedPath, at: "1"))
        let seam = try variances(await frame(steppedPath, at: "1.5"))
        let after = try variances(await frame(steppedPath, at: "2"))
        #expect(before[0] < 100 && before[2] > 8000, "first half: \(before)")
        #expect(seam[0] > 8000 && seam[2] < 100, "exactly one half draws on the split frame: \(seam)")
        #expect(after[0] > 8000 && after[2] < 100, "second half: \(after)")

        let png = scratch.path("red.png")
        try await make(png, ["-f", "lavfi", "-i", "color=c=red:s=32x32", "-frames:v", "1", "-c:v", "png", "-update", "1"])
        let image = try MediaInspector.identity(of: png)
        let (moving, movingPath) = try await export(source, in: scratch, name: "keys") {
            var blur = blur
            blur.keyframes = [LayerKey(time: time("0.5"), x: 0, y: 32), LayerKey(time: time("2.5"), x: 240, y: 32)]
            $0.edits.blurs = [blur]
            $0.edits.overlays = [ImageOverlay(source: image, imageWidth: 32, imageHeight: 32, x: 0, y: 160, width: 32,
                                             keyframes: [LayerKey(time: time("0.5"), x: 0, y: 160), LayerKey(time: time("2.5"), x: 240, y: 160)])]
        }
        let middlePNG = try await frame(movingPath, at: "1.5")
        let middle = try variances(middlePNG)
        #expect(middle[0] > 8000 && middle[1] < 100 && middle[2] > 8000, "interpolated blur: \(middle)")
        let red = try Self.pixel(middlePNG, x: 130, y: 172)
        #expect(red.r > 180 && red.g < 40 && red.b < 40, "interpolated image: \(red)")
        let first = try variances(await frame(movingPath, at: "0.25"))
        let last = try variances(await frame(movingPath, at: "2.75"))
        #expect(first[0] < 100 && first[2] > 8000 && last[0] > 8000 && last[2] < 100, "motion holds before and after its keys")

        let video = try #require(source.stream(at: 0)?.video)
        let edits = try #require(EditCompiler.compile(moving.edits, video: video, sourceDuration: duration, alignment: .none).edits)
        let timeline = try #require(edits.timeline)
        let preview = PreviewService(runner: runner, directory: scratch.root.appending(path: "previews"))
        let request = PreviewService.Request(kind: .still, ffmpegPath: tools.ffmpegPath, toolchain: moving.toolchain,
                                             source: source.source, accessories: .init(timeline: timeline, captions: [])) { output, assets in
            PreviewArguments.still(sourcePath: striped, videoStreamIndex: 0, edits: edits, at: time("1.5"), outputPath: output, assets: assets)
        }
        let still = try await preview.generate(request).path(percentEncoded: false)
        let previewVariance = try variances(still)
        let previewRed = try Self.pixel(still, x: 130, y: 172)
        #expect(previewVariance[0] > 8000 && previewVariance[1] < 100 && previewVariance[2] > 8000, "fast-seek preview: \(previewVariance)")
        #expect(previewRed.r > 180 && previewRed.g < 40 && previewRed.b < 40, "preview image: \(previewRed)")

        let window = try #require(PreviewArguments.sampleWindow(startingAt: time("1.5"), edits: edits))
        let sampleRequest = PreviewService.Request(kind: .sample, ffmpegPath: tools.ffmpegPath, toolchain: moving.toolchain,
                                                   source: source.source, accessories: .init(timeline: timeline, captions: [])) { output, assets in
            PreviewArguments.sample(sourcePath: striped, videoStreamIndex: 0, audioStreamIndex: nil, audioChannels: 2, edits: edits,
                                    window: window, outputPath: output, assets: assets)
        }
        let sample = try await preview.generate(sampleRequest).path(percentEncoded: false)
        let samplePNG = try await frame(sample, at: "0")
        let sampleVariance = try variances(samplePNG)
        let sampleRed = try Self.pixel(samplePNG, x: 130, y: 172)
        #expect(sampleVariance[0] > 8000 && sampleVariance[1] < 100 && sampleVariance[2] > 8000, "sample starts at the same key position")
        #expect(sampleRed.r > 180 && sampleRed.g < 40 && sampleRed.b < 40, "sample image: \(sampleRed)")
    }

    /// Pixels brighter than 200 in every channel within `rows`.
    static func brightPixels(_ png: String, rows: Range<Int>) throws -> Int {
        var count = 0
        let (width, height, bytes) = try rgba(png)
        for y in rows where y < height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                if bytes[offset] > 200, bytes[offset + 1] > 200, bytes[offset + 2] > 200 { count += 1 }
            }
        }
        return count
    }

    static func rgba(_ png: String) throws -> (Int, Int, [UInt8]) {
        #if os(Linux)
        let surface = cairo_image_surface_create_from_png(png)
        defer { cairo_surface_destroy(surface) }
        let converted = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, cairo_image_surface_get_width(surface), cairo_image_surface_get_height(surface))
        defer { cairo_surface_destroy(converted) }
        let context = cairo_create(converted)
        defer { cairo_destroy(context) }
        cairo_set_source_surface(context, surface, 0, 0)
        cairo_paint(context)
        cairo_surface_flush(converted)
        guard cairo_surface_status(surface) == CAIRO_STATUS_SUCCESS, let data = cairo_image_surface_get_data(converted) else {
            throw PlanningFixtures.Failure("unreadable PNG")
        }
        let (width, height) = (Int(cairo_image_surface_get_width(converted)), Int(cairo_image_surface_get_height(converted)))
        var bytes = Array(UnsafeBufferPointer(start: data, count: width * height * 4)) // Premultiplied BGRA.
        for offset in stride(from: 0, to: bytes.count, by: 4) { bytes.swapAt(offset, offset + 2) }
        return (width, height, bytes)
        #else
        guard let source = CGImageSourceCreateWithURL(URL(filePath: png) as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw PlanningFixtures.Failure("unreadable PNG")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: image.width * image.height * 4))
        return (image.width, image.height, bytes)
        #endif
    }

    static func pixel(_ png: String, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
        let (width, _, bytes) = try rgba(png)
        let offset = (y * width + x) * 4 // Bitmap rows run top to bottom here.
        return (Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]))
    }

    // MARK: Soft tracks

    @Test func softTracksKeepNonLatinTextAndPunctuationLiterally() async throws {
        let scratch = try Scratch()
        let subtitles = scratch.path(Self.hostile + ".srt")
        try srt(Self.cues, at: subtitles)
        let file = try await inspect(subtitles)
        let stream = try #require(file.streams.first { $0.kind == .subtitle })
        let choice = SubtitleChoice(source: .external(source: file.source, streamIndex: stream.index, codecName: stream.codecName ?? "subrip"), mode: .softTrack)
        let source = try await inspect(try await video(scratch))
        for (preset, name) in [(PresetRegistry.generalMP4, "mp4"), (PresetRegistry.av1, "mkv"), (PresetRegistry.webm, "webm")] {
            let (plan, path) = try await export(source, in: scratch, name: name, preset: preset) { $0.edits.subtitles = choice }
            let output = try await inspect(path)
            #expect(output.streams.filter { $0.kind == .subtitle }.map(\.codecName) == [plan.expected.subtitle?.rawValue], "\(name)")
            let texts = try await cueTexts(path)
            if name == "webm" {
                // Known FFmpeg 9 limitation (D19, warned in the inspector): WebVTT keeps the internal
                // escapes of "{" and "\". Everything else, non-Latin text included, is exact.
                #expect(texts.count == Self.cues.count && texts.enumerated().allSatisfy { $0.offset == 2 || $0.element == Self.cues[$0.offset] }, "\(texts)")
                #expect(texts.count > 2 && texts[2].contains("\\{{}braces}"), "if FFmpeg fixes this, remove the warning: \(texts)")
                #expect(plan.notes.contains { $0.message.contains("curly braces") })
            } else {
                #expect(texts == Self.cues, "\(name) keeps every cue literally")
            }
        }
    }

    @Test func embeddedSubtitleSelectionIsExact() async throws {
        let scratch = try Scratch()
        let first = scratch.path("eng.srt"), second = scratch.path("jpn.srt")
        try srt(["English one", "English two"], at: first)
        try srt(["日本語いち", "日本語に"], at: second)
        let mkv = scratch.path("two-tracks.mkv")
        try await make(mkv, ["-f", "lavfi", "-i", "color=c=black:size=320x240:rate=30:duration=2", "-i", "file:" + first, "-i", "file:" + second,
                             "-map", "0:v", "-map", "1:s", "-map", "2:s", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:s", "srt",
                             "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=jpn"])
        let source = try await inspect(mkv)
        let japanese = try #require(source.streams.first { $0.kind == .subtitle && $0.language == "jpn" })
        let (_, path) = try await export(source, in: scratch, name: "exact") {
            $0.edits.subtitles = SubtitleChoice(source: .embedded(streamIndex: japanese.index, codecName: japanese.codecName ?? "subrip"), mode: .softTrack)
        }
        #expect(try await cueTexts(path) == ["日本語いち", "日本語に"], "the chosen track, not the first one")
    }

    @Test func missingLibassExplainsOnlyBurnIn() async throws {
        let scratch = try Scratch()
        let snapshot = await PlanningFixtures.snapshot(runner: runner, tools: tools)
        guard let capabilities = snapshot.capabilities?.capabilities, !capabilities.listsFilter("subtitles") else {
            // This FFmpeg has libass: the burn-in tests below render and check the pixels instead.
            return
        }
        let subtitles = scratch.path("cues.srt")
        try srt(Self.cues, at: subtitles)
        let file = try await inspect(subtitles)
        let source = try await inspect(try await video(scratch))
        let burn = SubtitleChoice(source: .external(source: file.source, streamIndex: 0, codecName: "subrip"), mode: .burnIn)
        var draft = ConversionDraft.make(for: source, outputDirectory: scratch.directory)
        draft.edit { $0.edits.subtitles = burn }
        guard case .blocked(let issues) = Planner.plan(draft, in: Planner.Context(asset: source, toolchain: snapshot.fingerprint, capabilities: capabilities), planID: "p") else {
            Issue.record("burn-in must be refused without libass")
            return
        }
        #expect(issues.map(\.code) == [.libassMissing] && issues[0].message.contains("libass"))
        draft.edit { $0.edits.subtitles = SubtitleChoice(source: burn.source, mode: .softTrack); $0.edits.captions = [Caption(text: "Fine")] }
        let remaining = Planner.validate(draft, in: Planner.Context(asset: source, toolchain: snapshot.fingerprint, capabilities: capabilities))
            .filter { $0.blocksExport }
        #expect(remaining.isEmpty, "subtitle tracks and captions still work: \(remaining)")
    }

    // MARK: Burn-in (needs libass)

    var hasLibass: Bool {
        get async { await PlanningFixtures.snapshot(runner: runner, tools: tools).capabilities?.capabilities?.listsFilter("subtitles") ?? false }
    }

    /// Bright pixels in the bottom third of the output frame at `seconds`.
    func burnedText(_ path: String, at seconds: String, scratch: Scratch) async throws -> Int {
        let frame = scratch.path("burn-\(UUID().uuidString).png")
        try await make(frame, ["-ss", seconds, "-i", "file:" + path, "-frames:v", "1", "-c:v", "png", "-pix_fmt", "rgb24", "-update", "1"])
        return try Self.brightPixels(frame, rows: 160..<240)
    }

    @Test func burnedInSubtitlesFollowSourceTimeThroughSegmentsAndSpeed() async throws {
        guard await hasLibass else { return } // Recorded as BLOCKED when the FFmpeg lacks libass.
        let scratch = try Scratch()
        // One cue at source 2.5–3.0 s in a 4 s black video.
        let subtitles = scratch.path(Self.hostile + ".srt")
        try "1\n00:00:02,500 --> 00:00:03,000\nBURNED IN\n".write(toFile: subtitles, atomically: true, encoding: .utf8)
        let file = try await inspect(subtitles)
        let source = try await inspect(try await video(scratch, seconds: 4))
        let choice = SubtitleChoice(source: .external(source: file.source, streamIndex: 0, codecName: "subrip"), mode: .burnIn)

        // Unedited: shown exactly during the cue.
        let (plainPlan, plain) = try await export(source, in: scratch, name: "plain") { $0.edits.subtitles = choice }
        let estimate = await SizeEstimator.estimate(plainPlan, sourceDuration: source.duration, ffmpegPath: tools.ffmpegPath, runner: runner)
        #expect((estimate ?? 0) > 0, "burned-in subtitle samples use the staged file")
        #expect(try await burnedText(plain, at: "2.75", scratch: scratch) > 50, "cue drawn at 2.75 s")
        let before = try await burnedText(plain, at: "1.5", scratch: scratch)
        let after = try await burnedText(plain, at: "3.5", scratch: scratch)
        #expect(before == 0 && after == 0, "nothing drawn outside the cue")

        // Segments [2, 4) then [0, 1) at 2× speed: the cue lands at output (2.5 − 2) / 2 = 0.25 s to 0.5 s,
        // and never in the second segment, which has no cue.
        let (plan, edited) = try await export(source, in: scratch, name: "edited") {
            $0.edits.subtitles = choice
            $0.edits.segments = [TimeRange(start: .seconds(2), end: .seconds(4))!, TimeRange(start: .zero, end: .seconds(1))!]
            $0.edits.speed = PlaybackSpeed(Rational(2, 1)!)
        }
        #expect(plan.expected.duration == MediaTime(value: 3, timescale: 2)!)
        #expect(try await burnedText(edited, at: "0.375", scratch: scratch) > 50, "cue follows its source time")
        #expect(try await burnedText(edited, at: "0.75", scratch: scratch) == 0, "gone after the cue ends")
        #expect(try await burnedText(edited, at: "1.25", scratch: scratch) == 0, "the second segment has no cue")
    }

    @Test func attachedFontsAreUsedPrivatelyAndNeverInstalled() async throws {
        guard await hasLibass else { return } // Recorded as BLOCKED when the FFmpeg lacks libass.
        let scratch = try Scratch()
        let font = scratch.path(Self.hostile + " font.ttf")
        try FileManager.default.copyItem(atPath: isLinux ? "/usr/share/fonts/liberation-serif-fonts/LiberationSerif-Regular.ttf" : "/System/Library/Fonts/Supplemental/Georgia.ttf", toPath: font)
        let ass = scratch.path("styled.ass")
        try """
            [Script Info]
            ScriptType: v4.00+
            PlayResX: 320
            PlayResY: 240

            [V4+ Styles]
            Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
            Style: Default,\(isLinux ? "Liberation Serif" : "Georgia"),36,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1

            [Events]
            Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            Dialogue: 0,0:00:00.50,0:00:01.50,Default,,0,0,0,,Attached font 字幕

            """.write(toFile: ass, atomically: true, encoding: .utf8)
        let mkv = scratch.path("with-font.mkv")
        try await make(mkv, ["-f", "lavfi", "-i", "color=c=black:size=320x240:rate=30:duration=2", "-i", "file:" + ass,
                             "-attach", font, "-metadata:s:t", "mimetype=application/x-truetype-font",
                             "-map", "0:v", "-map", "1:s", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:s", "ass"])
        let source = try await inspect(mkv)
        let subtitle = try #require(source.streams.first { $0.kind == .subtitle })
        let attachment = try #require(source.streams.first { $0.kind == .attachment })
        let userFonts = FileManager.default.homeDirectoryForCurrentUser.appending(path: isLinux ? ".local/share/fonts" : "Library/Fonts").path(percentEncoded: false)
        let before = (try? FileManager.default.contentsOfDirectory(atPath: userFonts)) ?? []

        let (plan, path) = try await export(source, in: scratch, name: "fonts") {
            $0.edits.subtitles = SubtitleChoice(source: .embedded(streamIndex: subtitle.index, codecName: "ass"), mode: .burnIn)
        }
        #expect(plan.timeline?.burnIn?.fontAttachments == [attachment.index])
        #expect(try await burnedText(path, at: "1", scratch: scratch) > 50, "the ASS line is drawn")
        #expect(try await burnedText(path, at: "1.8", scratch: scratch) == 0)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: userFonts)) ?? []) == before, "no font installed")

        // The staged copy is the attachment, under a generated name, in the private folder only.
        let staging = scratch.path("staging")
        try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: true)
        guard case .success(let prepared) = await AccessoryStaging.prepare(try #require(plan.timeline), captions: [], sourcePath: mkv, subtitle: nil,
                                                                           into: staging, ffmpegPath: tools.ffmpegPath, runner: runner) else {
            Issue.record("staging")
            return
        }
        #expect(prepared.files.map { ($0 as NSString).lastPathComponent }.sorted() == ["font-0.ttf", "subtitles.ass"])
        #expect(FileManager.default.contentsEqual(atPath: staging + "/font-0.ttf", andPath: font))
        #expect(prepared.assets.workingDirectory == staging)
    }

    // MARK: Captions and overlays

    @Test func captionTextIsDrawnLiterallyAndThePreviewMatches() async throws {
        let scratch = try Scratch()
        let source = try await inspect(try await video(scratch))
        let caption = Caption(text: Self.cues[2] + "\n" + Self.cues[0], size: 0.08, position: .bottom, color: .white, outline: true)
        let data = try #require(CaptionRenderer.png(caption, width: 320, height: 240))
        let rendered = scratch.path("caption.png")
        try data.write(to: URL(filePath: rendered))
        let center = try Self.pixel(rendered, x: 160, y: 120)
        #expect(center == (0, 0, 0), "transparent away from the text")

        let (plan, path) = try await export(source, in: scratch, name: "caption") { $0.edits.captions = [caption] }
        let estimate = await SizeEstimator.estimate(plan, sourceDuration: source.duration, ffmpegPath: tools.ffmpegPath, runner: runner)
        #expect((estimate ?? 0) > 0, "caption samples render the caption into their own temporary folder")
        // Text in the bottom area, nothing at the top.
        let frame = scratch.path("caption-frame.png")
        try await make(frame, ["-ss", "1", "-i", "file:" + path, "-frames:v", "1", "-c:v", "png", "-pix_fmt", "rgb24", "-update", "1"])
        let bottom = try Self.brightPixels(frame, rows: 150..<240)
        let top = try Self.brightPixels(frame, rows: 0..<100)
        #expect(bottom > 50 && top == 0, "caption drawn near the bottom: \(bottom) bright pixels below, \(top) above")

        // The preview uses the same rendered PNG and graph.
        let video = try #require(source.stream(at: 0)?.video)
        guard case .compiled(let edits, _) = EditCompiler.compile(plan.edits, video: video, sourceDuration: source.duration, alignment: .init(width: 2, height: 2, codecName: "H.264"),
                                                                  audio: .init(streamIndex: 1, properties: source.stream(at: 1)?.audio)) else {
            Issue.record("compiles")
            return
        }
        let previewDirectory = scratch.path("preview-assets")
        try FileManager.default.createDirectory(atPath: previewDirectory, withIntermediateDirectories: true)
        guard case .success(let prepared) = await AccessoryStaging.prepare(try #require(edits.timeline), captions: plan.edits.captions,
                                                                           sourcePath: source.source.path, subtitle: nil, into: previewDirectory,
                                                                           ffmpegPath: tools.ffmpegPath, runner: runner) else {
            Issue.record("preview assets")
            return
        }
        let still = scratch.path("still.png")
        let arguments = try #require(PreviewArguments.still(sourcePath: source.source.path, videoStreamIndex: 0, edits: edits, at: .seconds(1),
                                                            outputPath: still, assets: prepared.assets))
        #expect(try await ffmpeg(arguments).succeeded)
        let exported = scratch.path("exported.png")
        try await make(exported, ["-ss", "1", "-i", "file:" + path, "-frames:v", "1", "-c:v", "png", "-update", "1"])
        let psnr = try await ffmpeg(["-hide_banner", "-nostdin", "-i", "file:" + still, "-i", "file:" + exported, "-lavfi", "[0:v][1:v]psnr", "-f", "null", "-"])
        let log = String(decoding: psnr.standardError, as: UTF8.self)
        let value = log.range(of: "average:").map { Double(log[$0.upperBound...].prefix { !$0.isWhitespace }) ?? 0 } ?? 0
        #expect(value > 28 || log.contains("average:inf"), "preview still matches the export: \(value) dB")
    }

    @Test func imageOverlaysKeepPositionOpacityAndTiming() async throws {
        let scratch = try Scratch()
        let image = scratch.path(Self.hostile + ".png")
        try await make(image, ["-f", "lavfi", "-i", "color=c=red:size=20x20", "-frames:v", "1", "-c:v", "png", "-update", "1"])
        let picture = try await inspect(image)
        let overlay = ImageOverlay(source: picture.source, imageWidth: 20, imageHeight: 20, x: 30, y: 40, width: 40, opacity: 0.5,
                                   interval: TimeRange(start: MediaTime(value: 1, timescale: 2)!, end: MediaTime(value: 3, timescale: 2)!))
        let source = try await inspect(try await video(scratch))
        let (_, path) = try await export(source, in: scratch, name: "overlay") { $0.edits.overlays = [overlay] }
        let inside = try await pixel(path, at: "1", x: 50, y: 60, scratch: scratch)
        #expect(abs(inside.r - 128) < 25 && inside.g < 30, "half-opaque red over black at the requested place: \(inside)")
        let edge = try await pixel(path, at: "1", x: 75, y: 85, scratch: scratch)
        #expect(edge.r < 20, "the overlay is 40×40 from (30, 40): \(edge)")
        let before = try await pixel(path, at: "0.2", x: 50, y: 60, scratch: scratch)
        #expect(before.r < 20, "not shown before 0.5 s: \(before)")

        // A changed overlay file stops the conversion instead of using something else.
        let (plan, service) = try await self.plan(source, destination: scratch.directory) { $0.edits.overlays = [overlay] }
        try await make(image, ["-f", "lavfi", "-i", "color=c=blue:size=20x20", "-frames:v", "1", "-c:v", "png", "-update", "1"])
        guard case .failed(let failure) = await run(plan, service) else { Issue.record("a changed overlay must fail"); return }
        #expect(failure.kind == .sourceChanged && failure.message.contains("overlay image"))
    }
}
