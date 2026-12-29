import Foundation
import Testing
@testable import ConversionCore

/// M9 planning (specification section 6.4): explicit subtitle policy with exact stream
/// selection, soft tracks only with unchanged timing, burn-in only with libass (and only that
/// feature refused without it), bitmap subtitles explained, and captions/overlays that never put
/// user text or paths into filtergraph syntax.
@Suite("Subtitles and overlays (M9)")
struct OverlayTests {
    @Test(arguments: [false, true]) func splittingPreservesAllLayerPropertiesAndOrder(timed: Bool) throws {
        let image = SourceIdentity(path: "/i.png", resolvedPath: "/i.png", device: 1, inode: 1, size: 1, modificationTimeNanoseconds: 1)
        let interval = timed ? range("0.5", "1.5") : nil
        let keys = [LayerKey(time: time("0.5"), x: 0, y: 0), LayerKey(time: time("1.5"), x: 100, y: 100)]
        var recipe = EditRecipe()
        recipe.blurs = [BlurRegion(x: 0, y: 0, width: 40, height: 40, interval: interval, keyframes: keys),
                        BlurRegion(x: 120, y: 0, width: 40, height: 40)]
        recipe.overlays = [ImageOverlay(source: image, imageWidth: 10, imageHeight: 10, x: 0, y: 0, width: 10,
                                       opacity: 0.5, interval: interval, keyframes: keys)]
        recipe.captions = [Caption(text: "Hello", position: .top, color: .yellow, interval: interval)]
        let duration = MediaTime.seconds(2), frame = MediaTime(value: 1, timescale: 30)!
        for layer in [EditRecipe.Layer.blur(0), .image(0), .caption(0)] {
            let split = try #require(recipe.splitting(layer, at: .seconds(1), duration: duration, frame: frame))
            #expect(split.shownRange(of: layer, duration: duration) == range(timed ? "0.5" : "0", "1"))
            #expect(split.shownRange(of: layer.following, duration: duration) == range("1", timed ? "1.5" : "2"))
            #expect(recipe.splitting(layer, at: time(timed ? "0.51" : "0.01"), duration: duration, frame: frame) == nil)
            #expect(recipe.splitting(layer, at: time(timed ? "1.49" : "1.99"), duration: duration, frame: frame) == nil)
            #expect(recipe.splitting(layer, at: .seconds(2), duration: duration, frame: frame) == nil)
            switch layer {
            case .blur:
                #expect(split.blurs[1].keyframes == keys && split.blurs[2] == recipe.blurs[1])
            case .image:
                #expect(split.overlays[1].source == image && split.overlays[1].opacity == 0.5 && split.overlays[1].keyframes == keys)
            case .caption:
                #expect(split.captions[1].text == "Hello" && split.captions[1].position == .top && split.captions[1].color == .yellow)
            }
        }
    }

    @Test func keyPositionsHoldInterpolateAndClamp() throws {
        let first = LayerKey(time: .seconds(1), x: -20, y: 0)
        let last = LayerKey(time: .seconds(3), x: 120, y: 30)
        let third = LayerKey(time: .seconds(4), x: 0, y: 0)
        func position(_ t: String, _ keys: [LayerKey]) -> (Int, Int) {
            LayerKey.position(at: time(t), in: keys, x: 10, y: 5, maxX: 100, maxY: 20)
        }
        #expect(position("2", []) == (10, 5))
        #expect(position("0", [first]) == (10, 5))
        #expect(position("2", [first]) == (0, 0))
        #expect(position("2", [first, last]) == (50, 15))
        #expect(position("4", [first, last]) == (100, 20))
        #expect(position("3.5", [first, last, third]) == (60, 15))
        #expect(position("5", [first, last, third]) == (0, 0))

        let frame = MediaTime(value: 1, timescale: 30)!
        let moved = try #require(LayerKey.setting(LayerKey(time: time("1.01"), x: 4, y: 8), in: [first, last], within: frame))
        #expect(moved == [LayerKey(time: .seconds(1), x: 4, y: 8), last])
        let adjacent = LayerKey(time: MediaTime(value: 31, timescale: 30)!, x: 10, y: 20)
        #expect(LayerKey.setting(adjacent, in: [first, last], within: frame) == [first, adjacent, last])
        let full = (0..<LayerKey.limit).map { LayerKey(time: .seconds(Int64($0)), x: 4, y: 8) }
        #expect(LayerKey.setting(LayerKey(time: .seconds(70), x: 4, y: 8), in: full, within: frame) == nil)
        #expect(LayerKey.setting(LayerKey(time: .seconds(1), x: 9, y: 8), in: full, within: frame)?.count == LayerKey.limit)
    }

    @Test func positionExpressionsUseExactTimesAndDynamicBounds() {
        let first = LayerKey(time: time("0.125"), x: -20, y: 0)
        let second = LayerKey(time: time("0.875"), x: 120, y: 30)
        let last = LayerKey(time: time("1.125"), x: 40, y: 20)
        #expect(TimelineGraph.position(10, keys: [], axis: \.x, limit: "in_w-out_w") == "10")
        #expect(TimelineGraph.position(10, keys: [first], axis: \.x, limit: "in_w-out_w")
                == "'clip(round(if(lt(t,0.125000),10,-20)),0,max(0,in_w-out_w))'")
        #expect(TimelineGraph.position(10, keys: [first, second], axis: \.x, limit: "in_w-out_w")
                == "'clip(round(if(lt(t,0.125000),10,if(lt(t,0.875000),-20+(120-(-20))*(t-0.125000)/(0.875000-0.125000),120))),0,max(0,in_w-out_w))'")
        let expression = TimelineGraph.position(5, keys: [first, second, last], axis: \.y, limit: "main_h-overlay_h")
        #expect(expression.contains("if(lt(t,1.125000),30+(20-(30))*(t-0.875000)/(1.125000-0.875000),20)"))
        #expect(expression.hasSuffix(",0,max(0,main_h-overlay_h))'"))
    }

    /// Keying an image never moves it: like an unkeyed image it may hang off the right and bottom
    /// edges. A blur's crop must stay inside the picture.
    @Test func keyedImagesMayHangOffTheEdgeButBlursMayNot() throws {
        let image = SourceIdentity(path: "/i.png", resolvedPath: "/i.png", device: 1, inode: 2, size: 10, modificationTimeNanoseconds: 1)
        let keys = [LayerKey(time: time("0.5"), x: 300, y: 10)]
        let plan = try planned(try plan(try subtitled()) {
            $0.edits.overlays = [ImageOverlay(source: image, imageWidth: 100, imageHeight: 50, x: 300, y: 10, width: 40, keyframes: keys)]
            $0.edits.blurs = [BlurRegion(x: 10, y: 10, width: 40, height: 40, keyframes: keys)]
        })
        let graph = graph(try arguments(plan))
        #expect(graph.contains("max(0,main_w-1)") && graph.contains("max(0,main_h-1)"), "\(graph)")
        #expect(graph.contains("max(0,main_w-overlay_w)") && graph.contains("max(0,main_h-overlay_h)"), "\(graph)")
        #expect(EditRecipe.Layer.image(0).maxPosition(width: 40, height: 20, frameWidth: 320, frameHeight: 240) == (319, 239))
        #expect(EditRecipe.Layer.blur(0).maxPosition(width: 40, height: 20, frameWidth: 320, frameHeight: 240) == (280, 220))
    }

    /// av-basic with two text subtitle streams (2: English SRT, 3: Japanese ASS) and one bitmap (4).
    func subtitled(_ name: String = "av-basic") throws -> MediaAsset {
        var media = try asset(name)
        func stream(_ index: Int, _ codec: String, _ language: String, bitmap: Bool = false) -> MediaStream {
            MediaStream(index: index, kind: .subtitle, codecName: codec, profile: nil, timeBase: nil, startTime: .zero, duration: nil, frameCount: nil,
                        isDefault: false, isAttachedPicture: false, isForced: false, language: language, title: nil, video: nil, audio: nil,
                        subtitle: SubtitleProperties(isBitmap: bitmap))
        }
        let base = media.streams.count
        media.streams += [stream(base, "subrip", "eng"), stream(base + 1, "ass", "jpn"), stream(base + 2, "hdmv_pgs_subtitle", "fra", bitmap: true)]
        return media
    }

    func plan(_ media: MediaAsset, preset: Preset = PresetRegistry.generalMP4, capabilities caps: CapabilitySet? = nil,
              _ edit: (inout ConversionDraft.Settings) -> Void) throws -> Planner.Outcome {
        var draft = ConversionDraft.make(for: media, preset: preset, outputDirectory: "/Users/test/Movies")
        draft.edit(edit)
        return Planner.plan(draft, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: try caps ?? ffmpeg9Capabilities()), planID: "p")
    }

    func arguments(_ plan: ConversionPlan, assets: AuxiliaryAssets = .none) throws -> [String] {
        try #require(FFmpegArguments.encode(plan, inputPath: "/in.mp4", outputPath: "/s/out.mp4", assets: assets))
    }

    @Test func softTracksUseTheExactStreamAndTheContainersCodec() throws {
        let media = try subtitled()
        let english = SubtitleChoice(source: .embedded(streamIndex: 2, codecName: "subrip"), mode: .softTrack)
        let mp4 = try planned(try plan(media) { $0.edits.subtitles = english })
        let arguments = try arguments(mp4)
        #expect(arguments.adjacent("-map", "0:2") && !arguments.contains("0:3") && arguments.adjacent("-c:s", "mov_text") && !arguments.contains("-sn"))
        #expect(mp4.expected.subtitle == CodecID(rawValue: "mov_text") && !mp4.omitted.contains { $0.index == 2 })
        #expect(mp4.omitted.contains { $0.index == 3 } && mp4.omitted.contains { $0.index == 4 }, "other tracks are listed as left out")

        let japanese = SubtitleChoice(source: .embedded(streamIndex: 3, codecName: "ass"), mode: .softTrack)
        let mkv = try planned(try plan(media, preset: PresetRegistry.av1) { $0.edits.subtitles = japanese })
        let mkvArguments = try self.arguments(mkv)
        #expect(mkvArguments.adjacent("-c:s", "ass") && mkv.notes.allSatisfy { $0.code != .subtitleStylingLost }, "MKV keeps ASS styling")
        let webm = try planned(try plan(media, preset: PresetRegistry.webm) { $0.edits.subtitles = japanese })
        let webmArguments = try self.arguments(webm)
        #expect(webmArguments.adjacent("-c:s", "webvtt") && webm.notes.contains(.subtitleStylingLost), "style loss is shown")

        // No subtitles unless chosen: never an implicit -map 0.
        let none = try planned(try plan(media) { _ in })
        let noneArguments = try self.arguments(none)
        #expect(noneArguments.contains("-sn") && none.expected.subtitle == nil)
        // A copy can carry a soft track (a stream choice, not an edit).
        #expect(blockingCodes(try plan(media) {
            $0 = FormatChanges.changeVideoEncoder($0, to: .copy).settings
            $0.edits.subtitles = english
        }).isEmpty)
    }

    @Test func externalSubtitleFilesAreInputsNeverFilterText() throws {
        let media = try subtitled()
        let hostile = "/Users/test/-subs — Zoë 'quoted' [1] $(id); 50% #,=:.srt"
        let file = SourceIdentity(path: hostile, resolvedPath: hostile, device: 1, inode: 77, size: 10, modificationTimeNanoseconds: 1)
        let plan = try planned(try plan(media) { $0.edits.subtitles = SubtitleChoice(source: .external(source: file, streamIndex: 0, codecName: "subrip"), mode: .softTrack) })
        let arguments = try arguments(plan)
        #expect(arguments.contains("file:" + hostile) && arguments.adjacent("-map", "1:0"))
        #expect(arguments.firstIndex(of: "file:" + hostile)! < arguments.firstIndex(of: "-map")!, "inputs precede output options")
    }

    @Test func softTracksNeedUnchangedTimingAndBitmapsAreExplained() throws {
        let media = try subtitled()
        let english = SubtitleChoice(source: .embedded(streamIndex: 2, codecName: "subrip"), mode: .softTrack)
        #expect(blockingCodes(try plan(media) { $0.edits.subtitles = english; $0.edits.trim = TimeRange(start: .zero, end: .seconds(1)) })
                == [.softSubtitlesNeedUnchangedTiming])
        #expect(blockingCodes(try plan(media) { $0.edits.subtitles = english; $0.edits.speed = PlaybackSpeed(Rational(2, 1)!) })
                == [.softSubtitlesNeedUnchangedTiming])
        // Geometry does not change subtitle timing.
        #expect(blockingCodes(try plan(media) { $0.edits.subtitles = english; $0.edits.rotation = .clockwise90 }).isEmpty)
        guard case .blocked(let issues) = try plan(media, { $0.edits.subtitles = SubtitleChoice(source: .embedded(streamIndex: 4, codecName: "hdmv_pgs_subtitle"), mode: .burnIn) }),
              let issue = issues.first else { Issue.record("bitmap refused"); return }
        #expect(issue.code == .subtitleInvalid && issue.message.contains("Picture-based"))
    }

    @Test func burnInNeedsLibassAndOnlyBurnInIsRefusedWithoutIt() throws {
        let media = try subtitled()
        let english = SubtitleChoice(source: .embedded(streamIndex: 2, codecName: "subrip"), mode: .burnIn)
        // The local FFmpeg 9.0.2 has no subtitles filter.
        #expect(blockingCodes(try plan(media) { $0.edits.subtitles = english }) == [.libassMissing])
        #expect(blockingCodes(try plan(media) { $0.edits.subtitles = SubtitleChoice(source: english.source, mode: .softTrack) }).isEmpty)
        #expect(blockingCodes(try plan(media) { $0.edits.captions = [Caption(text: "Still fine")] }).isEmpty, "captions don't need libass")

        var withLibass = try ffmpeg9Capabilities()
        withLibass.filters.insert("subtitles")
        let burned = try planned(try plan(media, capabilities: withLibass) {
            $0.edits.subtitles = english
            $0.edits.segments = [TimeRange(start: .seconds(1), end: .seconds(2))!, TimeRange(start: .zero, end: .seconds(1))!]
        })
        // Drawn at source time on each segment, before joining; no path in the graph.
        #expect(graph(try arguments(burned)).hasPrefix(
            "[0:0]setpts=PTS+1.000000/TB,subtitles=filename=subtitles.srt,setpts=PTS-STARTPTS[s0];[1:0]subtitles=filename=subtitles.srt[s1];"
            + "[0:1]aresample=async=1:first_pts=0,apad,atrim=duration=1.000000[a0];[1:1]aresample=async=1:first_pts=0,apad,atrim=duration=1.000000[a1];"
            + "[s0][a0][s1][a1]concat"))
        #expect(burned.timeline?.burnIn?.stagedName == "subtitles.srt" && burned.subtitle == nil && burned.expected.subtitle == nil)

        // On a portrait source, subtitles are drawn on the upright picture (after the transpose).
        var portrait = try asset("portrait-rotation")
        portrait.streams.append(MediaStream(index: portrait.streams.count, kind: .subtitle, codecName: "ass", profile: nil, timeBase: nil, startTime: .zero,
                                            duration: nil, frameCount: nil, isDefault: false, isAttachedPicture: false, isForced: false, language: nil,
                                            title: nil, video: nil, audio: nil, subtitle: SubtitleProperties(isBitmap: false)))
        let index = portrait.streams.count - 1
        let upright = try planned(try plan(portrait, capabilities: withLibass) {
            $0.edits.subtitles = SubtitleChoice(source: .embedded(streamIndex: index, codecName: "ass"), mode: .burnIn)
        })
        let uprightGraph = graph(try arguments(upright))
        #expect(uprightGraph.hasPrefix("[0:0]transpose=") && uprightGraph.contains(",subtitles=filename=subtitles.ass[s0]"), "\(uprightGraph)")
    }

    /// GIF can't hold a subtitle track: subtitles are burned in, visibly, and never dropped.
    @Test func gifBurnsSubtitlesIn() throws {
        let media = try subtitled()
        let track = SubtitleChoice(source: .embedded(streamIndex: 2, codecName: "subrip"), mode: .softTrack)
        #expect(ProfileRegistry.orderedContainers.filter { SubtitleChoice.defaultMode(for: $0.id) == .burnIn }.map(\.id) == [.gif])

        var settings = ConversionDraft.make(for: media, outputDirectory: "/Users/test/Movies").settings
        settings.edits.subtitles = track
        let changed = FormatChanges.changeContainer(settings, to: .gif)
        #expect(changed.settings.edits.subtitles == SubtitleChoice(source: track.source, mode: .burnIn))
        #expect(changed.changes.contains { $0.contains("burned into the picture") })
        #expect(FormatChanges.changeContainer(settings, to: .matroska).settings.edits.subtitles == track)

        var withLibass = try ffmpeg9Capabilities()
        withLibass.filters.insert("subtitles")
        let gif = try planned(try plan(media, preset: PresetRegistry.gif, capabilities: withLibass) { $0.edits.subtitles = changed.settings.edits.subtitles })
        #expect(graph(try arguments(gif)).contains("subtitles=filename=subtitles.srt"))
        // Settings that skipped the change are refused, and the advice fits the format.
        #expect(blockingCodes(try plan(media, preset: PresetRegistry.gif, capabilities: withLibass) { $0.edits.subtitles = track }) == [.subtitleInvalid])
        guard case .blocked(let issues) = try plan(media, preset: PresetRegistry.gif, { $0.edits.subtitles = changed.settings.edits.subtitles }) else {
            Issue.record("burn-in without libass is refused"); return
        }
        #expect(issues.map(\.code) == [.libassMissing] && issues[0].recovery?.contains("Choose Subtitle Track") == false)
    }

    @Test func captionsAndOverlaysAreLayersWithNoUserText() throws {
        let media = try subtitled()
        let hostileImage = "/Users/test/-logo 'quoted' [x]; 50% #,=.png"
        let image = SourceIdentity(path: hostileImage, resolvedPath: hostileImage, device: 1, inode: 88, size: 10, modificationTimeNanoseconds: 1)
        let text = "Quote \"this\": [brackets] 50% it's\nsecond line; a=b, c\\d"
        let plan = try planned(try plan(media) {
            $0.edits.captions = [Caption(text: text, interval: TimeRange(start: time("0.5"), end: time("1.5")))]
            $0.edits.overlays = [ImageOverlay(source: image, imageWidth: 100, imageHeight: 50, x: 10, y: 20, width: 40, opacity: 0.5)]
        })
        let timeline = try #require(plan.timeline)
        #expect(timeline.overlays.count == 2 && timeline.overlays[0].width == 320 && timeline.overlays[1].height == 20)
        #expect(FFmpegArguments.encode(plan, inputPath: "/in.mp4", outputPath: "/s/out.mp4") == nil, "captions must be rendered first")
        let arguments = try arguments(plan, assets: AuxiliaryAssets(captions: [0: "/s/caption-0.png"]))
        let graph = graph(arguments)
        #expect(graph == "[0:0]null[base];[1:v]format=rgba,scale=320:240[ov0];[base][ov0]overlay=x=0:y=0:eof_action=repeat:enable='between(t,0.500000,1.500000)*lt(t,1.500000)'[lay0];"
                + "[2:v]format=rgba,scale=40:20,colorchannelmixer=aa=0.5[ov1];[lay0][ov1]overlay=x=10:y=20:eof_action=repeat[lay1];[lay1]null[vout];[0:1]anull[aout]")
        // Paths are argument tokens; neither caption text nor names appear in the graph.
        #expect(arguments.contains("file:/s/caption-0.png") && arguments.contains("file:" + hostileImage))
        #expect(!graph.contains("quoted") && !graph.contains("second line") && !graph.contains("logo"))
        let allowed = Set("[]:;,=()'.-_/+*abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        #expect(graph.allSatisfy { allowed.contains($0) }, "only generated syntax: \(graph)")
        #expect(plan.edits.captions[0].text == text, "the caption text is kept literally for the renderer")
    }

    @Test func overlaysOutsideThePictureOrTimeAreRefused() throws {
        let media = try subtitled()
        let image = SourceIdentity(path: "/i.png", resolvedPath: "/i.png", device: 1, inode: 1, size: 1, modificationTimeNanoseconds: 1)
        #expect(blockingCodes(try plan(media) { $0.edits.overlays = [ImageOverlay(source: image, imageWidth: 10, imageHeight: 10, x: 400, y: 0, width: 10)] })
                == [.overlayInvalid])
        #expect(blockingCodes(try plan(media) { $0.edits.captions = [Caption(text: "  ")] }) == [.overlayInvalid])
        #expect(blockingCodes(try plan(media) { $0.edits.captions = [Caption(text: "Late", interval: TimeRange(start: .seconds(1), end: .seconds(9)))] })
                == [.overlayInvalid])
    }

    @Test func verificationExpectsExactlyThePlannedSubtitleTrack() throws {
        let media = try subtitled()
        var expected = try planned(try plan(media) { _ in }).expected
        #expect(OutputVerifier.mismatches(expected, actual: media).contains { if case .unexpectedStreams = $0 { true } else { false } })
        expected.subtitle = CodecID(rawValue: "subrip")
        var oneTrack = media
        oneTrack.streams.removeLast(2)
        #expect(!OutputVerifier.mismatches(expected, actual: oneTrack).contains { if case .subtitle = $0 { true } else { false } })
        #expect(OutputVerifier.mismatches(expected, actual: media).contains { if case .subtitle = $0 { true } else { false } }, "three tracks, not one")
    }

    @Test func accessoryRecipesRoundTrip() throws {
        var recipe = EditRecipe()
        recipe.captions = [Caption(text: "日本語のキャプション ✨ «quoted»")]
        recipe.subtitles = SubtitleChoice(source: .embedded(streamIndex: 2, codecName: "subrip"), mode: .burnIn)
        #expect(try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(recipe)) == recipe)
    }
}
