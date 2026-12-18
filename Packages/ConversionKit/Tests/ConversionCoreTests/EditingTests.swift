import Foundation
import Testing
@testable import ConversionCore


private func plan(_ name: String, edits: EditRecipe, caps: CapabilitySet? = capabilities(),
                  settings: (inout ConversionDraft.Settings) -> Void = { _ in }) throws -> Planner.Outcome {
    try plan(name, edit: { $0.edits = edits; settings(&$0) }, capabilities: caps).0
}

private func compiled(_ name: String, _ edits: EditRecipe, alignment: EditCompiler.Alignment = .init(width: 2, height: 2, codecName: "H.264")) throws -> CompiledEdits {
    let media = try asset(name)
    let video = try #require(StreamSelection.defaultVideo(in: media)?.video)
    guard case .compiled(let result, _) = EditCompiler.compile(edits, video: video, sourceDuration: media.duration, alignment: alignment) else {
        Issue.record("expected \(name) to compile")
        throw CancellationError()
    }
    return result
}

@Suite("Timecode (M5)")
struct TimecodeTests {
    @Test func formatsWithMillisecondsTruncated() {
        #expect(Timecode.format(.zero) == "0:00.000")
        #expect(Timecode.format(MediaTime(value: 1001, timescale: 30000)!) == "0:00.033", "33.366… ms truncates, never rounds up")
        #expect(Timecode.format(MediaTime(value: 754_5, timescale: 100)!) == "1:15.450")
        #expect(Timecode.format(.seconds(3723)) == "1:02:03.000")
    }

    @Test func parsesExactDecimals() {
        #expect(Timecode.parse("2") == .seconds(2))
        #expect(Timecode.parse("1.5") == MediaTime(value: 3, timescale: 2))
        #expect(Timecode.parse("1:02.250") == MediaTime(value: 62_250, timescale: 1000))
        #expect(Timecode.parse("1:00:00") == .seconds(3600))
        #expect(Timecode.parse(" 0:01.000001 ") == MediaTime(value: 1_000_001, timescale: 1_000_000))
        #expect(Timecode.parse("75") == .seconds(75), "a lone seconds field may exceed 59")
    }

    @Test func rejectsMalformedText() {
        for text in ["", "-1", "1:60", "1:60:00", "a", "1.", ".5", "1:2:3:4", "1.1234567", "1e3", "1::2", "1:-2"] {
            #expect(Timecode.parse(text) == nil, "\(text)")
        }
    }

    @Test func formattedTimesParseBack() {
        for value in [Int64(0), 1, 999, 61_005, 3_599_999, 3_600_000, 86_399_999] {
            let time = MediaTime(value: value, timescale: 1000)!
            #expect(Timecode.parse(Timecode.format(time)) == time)
        }
    }

    @Test func ffmpegTextIsWholeMicrosecondsRoundedDown() {
        #expect(Timecode.ffmpegSeconds(MediaTime(value: 1001, timescale: 30000)!) == "0.033366")
        #expect(Timecode.ffmpegSeconds(.seconds(12)) == "12.000000")
        // The duration is floor(end) − floor(start), so start + duration == floor(end).
        let start = MediaTime(value: 1001, timescale: 30000)!, end = MediaTime(value: 2002, timescale: 30000)!
        #expect(Timecode.ffmpegSeconds(end, minus: start) == "0.033367")
    }
}

@Suite("Trim (M5)")
struct TrimTests {
    @Test func trimReadsTheSameWindowForEveryStream() throws {
        let plan = try planned(try plan("av-basic", edits: EditRecipe(trim: range("0.5", "1.5"))))
        #expect(plan.trim == range("0.5", "1.5"))
        #expect(plan.expected.duration == .seconds(1))
        #expect(plan.audio != nil)
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        let input = try #require(arguments.firstIndex(of: "-i"))
        let seek = try #require(arguments.firstIndex(of: "-ss"))
        let length = try #require(arguments.firstIndex(of: "-t"))
        // Input options, before -i: one window for all mapped streams (no per-stream trim filters).
        #expect(seek < input && length < input)
        #expect(arguments[seek + 1] == "0.500000" && arguments[length + 1] == "1.000000")
        #expect(arguments.filter { $0 == "-ss" }.count == 1)
        #expect(!arguments.contains { $0.contains("trim") })
        #expect(arguments.adjacent("-fps_mode", "passthrough"))
    }

    @Test func trimFromZeroOmitsSeek() throws {
        let plan = try planned(try plan("av-basic", edits: EditRecipe(trim: range("0", "1"))))
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(!arguments.contains("-ss") && arguments.adjacent("-t", "1.000000"))
    }

    @Test func wholeSourceRangeIsNoTrim() throws {
        let plan = try planned(try plan("av-basic", edits: EditRecipe(trim: range("0", "2"))))
        #expect(plan.trim == nil)
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(!arguments.contains("-t") && !arguments.contains("-ss"))
    }

    @Test func invalidRangesBlock() throws {
        #expect(blockingCodes(try plan("av-basic", edits: EditRecipe(trim: range("1", "2.5")))) == [.trimInvalid], "past the end")
        #expect(blockingCodes(try plan("av-basic", edits: EditRecipe(trim: range("1", "1.1")))) == [.trimInvalid], "too short")
        let negative = TimeRange(start: MediaTime(value: -1, timescale: 10)!, end: .seconds(1))!
        #expect(blockingCodes(try plan("av-basic", edits: EditRecipe(trim: negative))) == [.trimInvalid])
        #expect(EditCompiler.minimumTrimDuration(frameRate: Rational(30, 1)) == MediaTime(value: 2, timescale: 10))
    }

    @Test func unknownDurationTrimIsStructuralOnly() throws {
        let plan = try planned(try plan("raw-h264", edits: EditRecipe(trim: range("0.2", "0.8"))))
        #expect(plan.trim == range("0.2", "0.8"))
        #expect(plan.expected.duration == nil, "the source may be shorter than the range")
        #expect(plan.notes.contains(.trimUnverified))
    }

    @Test func vfrTrimKeepsPassthroughTiming() throws {
        let plan = try planned(try plan("vfr", edits: EditRecipe(trim: range("0.4", "1.3"))))
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-fps_mode", "passthrough") && arguments.adjacent("-ss", "0.400000"))
        #expect(plan.expected.duration == MediaTime(value: 9, timescale: 10))
    }
}

@Suite("Geometry edits (M5)")
struct GeometryEditTests {
    @Test func noEditsKeepTheM2Filters() throws {
        #expect(try compiled("av-basic", .none).filters.isEmpty)
        #expect(try compiled("portrait-rotation", .none).filters == [.transposeCounterClockwise])
        #expect(try compiled("anamorphic-sar", .none).filters == [.scale(width: 426, height: 240), .setSampleAspectRatioToSquare])
    }

    @Test func cropIsInUprightSquarePixelCoordinates() throws {
        // Portrait: the stored 320×240 picture displays as 240×320; the crop refers to that.
        let crop = CropRect(x: 20, y: 40, width: 200, height: 160)
        let edits = try compiled("portrait-rotation", EditRecipe(crop: crop))
        #expect(edits.referenceWidth == 240 && edits.referenceHeight == 320)
        #expect(edits.filters == [.transposeCounterClockwise, .crop(x: 20, y: 40, width: 200, height: 160)])
        #expect(edits.width == 200 && edits.height == 160)
        #expect(VideoFilter.chain(edits.filters) == "transpose=cclock,crop=200:160:20:40:exact=1")
    }

    @Test func nonSquarePixelsAreSquaredBeforeCropping() throws {
        let edits = try compiled("anamorphic-sar", EditRecipe(crop: CropRect(x: 13, y: 0, width: 400, height: 240)))
        #expect(edits.referenceWidth == 427 && edits.referenceHeight == 240)
        #expect(edits.filters == [.scale(width: 427, height: 240), .setSampleAspectRatioToSquare,
                                  .crop(x: 13, y: 0, width: 400, height: 240)])
        #expect(edits.width == 400 && edits.height == 240, "already even: no second scale")
    }

    @Test func rotationIsAppliedOnceAfterTheSourceMatrix() throws {
        // Source matrix (counterclockwise) then the person's quarter turn back: upright stored picture.
        let edits = try compiled("portrait-rotation", EditRecipe(rotation: .clockwise90))
        #expect(edits.filters == [.transposeCounterClockwise, .transposeClockwise])
        #expect(edits.width == 320 && edits.height == 240)
        #expect(edits.clearsDisplayMatrix, "the input matrix is neutralized so it is not applied a second time")
        let plan = try planned(try plan("portrait-rotation", edits: EditRecipe(rotation: .clockwise90)))
        let arguments = try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-display_rotation:0", "0") && arguments.contains("-noautorotate"))
        #expect(arguments.adjacent("-filter:v", "transpose=cclock,transpose=clock"))
    }

    @Test func flipsFollowRotation() throws {
        let edits = try compiled("av-basic", EditRecipe(rotation: .upsideDown, flipHorizontal: true, flipVertical: true))
        #expect(edits.filters == [.rotate180, .flipHorizontal, .flipVertical])
        #expect(UserRotation.none.turnedRight == .clockwise90 && UserRotation.none.turnedLeft == .counterClockwise90)
        #expect(UserRotation.counterClockwise90.turnedRight == .none)
    }

    @Test func aspectLockedResizeFollowsCropAndRotation() throws {
        let locked = try compiled("av-basic", EditRecipe(resize: .width(160)))
        #expect((locked.width, locked.height) == (160, 120))
        let cropped = try compiled("av-basic", EditRecipe(crop: CropRect(x: 0, y: 0, width: 320, height: 160), resize: .width(160)))
        #expect((cropped.width, cropped.height) == (160, 80), "the lock keeps the cropped shape")
        let rotated = try compiled("av-basic", EditRecipe(rotation: .clockwise90, resize: .height(160)))
        #expect((rotated.width, rotated.height) == (120, 160))
        let stretched = try compiled("av-basic", EditRecipe(resize: .exact(width: 320, height: 120)))
        #expect((stretched.width, stretched.height) == (320, 120))
        #expect(stretched.filters == [.scale(width: 320, height: 120), .setSampleAspectRatioToSquare])
    }

    @Test func smallerPresetsLockTheShortSide() throws {
        #expect(ResizeChoice.smallerPresets(forWidth: 3840, height: 2160) == [1440, 1080, 720, 540, 480, 360, 240, 144])
        #expect(ResizeChoice.smallerPresets(forWidth: 256, height: 144).isEmpty)
        #expect(ResizeChoice.shortSide(720).size(forWidth: 3840, height: 2160) == (1280, 720))
        #expect(ResizeChoice.shortSide(720).size(forWidth: 1440, height: 1080) == (960, 720), "4:3")
        #expect(ResizeChoice.shortSide(720).size(forWidth: 2160, height: 3840) == (720, 1280), "portrait")
        let rotated = try compiled("av-basic", EditRecipe(rotation: .clockwise90, resize: .shortSide(120)))
        #expect((rotated.width, rotated.height) == (120, 160), "a preset follows rotation")
    }

    @Test func sizeEstimateSamplesSpreadWindowsOfTheRealEncode() throws {
        let minute = SizeEstimate.windows(duration: .seconds(60), fromStart: false)
        #expect(minute.map { [$0.start.seconds, $0.end.seconds] } == [[8.5, 11.5], [28.5, 31.5], [48.5, 51.5]])
        #expect(SizeEstimate.windows(duration: .seconds(60), fromStart: true).map(\.end.seconds) == [9])
        #expect(SizeEstimate.windows(duration: .seconds(5), fromStart: false).map(\.end.seconds) == [5], "a short video is encoded whole")
        #expect(SizeEstimate.extrapolate(sampledBytes: 900, windows: minute, total: .seconds(60)) == 6000)

        // A sample is the export's own command, cut to the window inside the trim.
        let trimmed = try planned(try plan("av-basic", edits: EditRecipe(trim: TimeRange(start: MediaTime(value: 1, timescale: 4)!, end: .seconds(1)))))
        let window = try #require(TimeRange(start: MediaTime(value: 1, timescale: 10)!, end: MediaTime(value: 3, timescale: 10)!))
        let sample = try #require(FFmpegArguments.encode(trimmed, inputPath: "/in.mp4", outputPath: "/out", sample: window))
        let full = try #require(FFmpegArguments.encode(trimmed, inputPath: "/in.mp4", outputPath: "/out"))
        #expect(sample.contains("0.350000") && sample.contains("0.200000"), "the window inside the trim")
        #expect(Array(sample.drop { $0 != "-c:v" }) == Array(full.drop { $0 != "-c:v" }), "same encoder settings")
    }

    @Test func oddSizesAlignToTheEncoder() throws {
        let outcome = try plan("av-basic", edits: EditRecipe(resize: .exact(width: 161, height: 121)))
        let x264 = try planned(outcome)
        #expect((x264.video!.width, x264.video!.height) == (160, 120))
        #expect(x264.notes.contains(.dimensionsRounded))
        // ProRes needs only an even width: the odd height is kept.
        let prores = try planned(try plan("av-basic", edits: EditRecipe(resize: .exact(width: 161, height: 121)),
                                          caps: capabilities(encoders: ["prores_ks", "pcm_s16le"], muxers: ["mov"])) {
            $0 = FormatChanges.apply(PresetRegistry.editingMOV, to: $0)
        })
        #expect((prores.video!.width, prores.video!.height) == (160, 121))
        #expect(prores.expected.video!.height == 121)
    }

    @Test func invalidGeometryBlocks() throws {
        #expect(blockingCodes(try plan("av-basic", edits: EditRecipe(crop: CropRect(x: 300, y: 0, width: 40, height: 40)))) == [.cropInvalid])
        #expect(blockingCodes(try plan("av-basic", edits: EditRecipe(crop: CropRect(x: 0, y: 0, width: 8, height: 8)))) == [.cropInvalid])
        #expect(blockingCodes(try plan("av-basic", edits: EditRecipe(resize: .exact(width: 9000, height: 100)))) == [.sizeInvalid])
        #expect(blockingCodes(try plan("av-basic", edits: EditRecipe(resize: .width(1)))) == [.sizeInvalid])
    }

    @Test func fullFrameCropIsNoCrop() throws {
        #expect(try compiled("av-basic", EditRecipe(crop: .full(width: 320, height: 240))).filters.isEmpty)
    }

    @Test func constantFrameRateIsExplicitAndLast() throws {
        let rate = Rational(24000, 1001)!
        let cfr = try planned(try plan("vfr", edits: EditRecipe(crop: CropRect(x: 0, y: 0, width: 160, height: 120), frameRate: .constant(rate))))
        #expect(cfr.video!.filters.last == .frameRate(rate))
        #expect(cfr.notes.contains(.frameRateConverted))
        #expect(cfr.expected.durationTolerance == MediaTime(value: 1, timescale: 10))
        let arguments = try #require(FFmpegArguments.encode(cfr, inputPath: "/in", outputPath: "/out"))
        #expect(arguments.adjacent("-filter:v", "crop=160:120:0:0:exact=1,fps=24000/1001"))
        #expect(blockingCodes(try plan("vfr", edits: EditRecipe(frameRate: .constant(Rational(7, 1)!)))) == [.frameRateInvalid])
        #expect(FrameRateChoice.label(rate) == "23.98 fps" && FrameRateChoice.label(Rational(30, 1)!) == "30 fps"
            && FrameRateChoice.label(Rational(30000, 1001)!) == "29.97 fps" && FrameRateChoice.label(Rational(25, 2)!) == "12.5 fps")
    }

    @Test func recipesRoundTripThroughJSON() throws {
        let recipe = EditRecipe(trim: range("1", "2"), crop: CropRect(x: 1, y: 2, width: 30, height: 40), rotation: .counterClockwise90,
                                flipHorizontal: true, resize: .height(240), frameRate: .constant(Rational(25, 1)!))
        let data = try JSONEncoder().encode(recipe)
        #expect(try JSONDecoder().decode(EditRecipe.self, from: data) == recipe)
    }
}

@Suite("Preview planning (M5)")
struct PreviewPlanningTests {
    @Test func stillsAndSamplesUseTheExportFilters() throws {
        let edits = EditRecipe(trim: range("0.5", "1.75"), crop: CropRect(x: 10, y: 10, width: 200, height: 150), rotation: .clockwise90)
        let plan = try planned(try plan("av-basic", edits: edits))
        let compiledEdits = try compiled("av-basic", edits)
        #expect(compiledEdits.filters == plan.video!.filters && compiledEdits.trim == plan.trim)

        let still = try #require(PreviewArguments.still(sourcePath: "/in", videoStreamIndex: 0, edits: compiledEdits,
                                                        at: time("0.25"), outputPath: "/still.png"))
        #expect(still.adjacent("-filter:v", VideoFilter.chain(plan.video!.filters)))
        #expect(still.adjacent("-ss", "0.750000"), "edited 0.25 s is source 0.5 + 0.25")
        #expect(still.adjacent("-frames:v", "1") && still.last == "file:/still.png")

        let window = try #require(PreviewArguments.sampleWindow(startingAt: time("0.25"), edits: compiledEdits))
        #expect(window == range("0.25", "1.25"), "clamped to the 1.25 s output")
        let sample = try #require(PreviewArguments.sample(sourcePath: "/in", videoStreamIndex: 0, audioStreamIndex: 1, audioChannels: 6,
                                                          edits: compiledEdits, window: window, outputPath: "/sample.mp4"))
        #expect(sample.adjacent("-ss", "0.750000") && sample.adjacent("-t", "1.000000"))
        #expect(sample.adjacent("-filter:v", VideoFilter.chain(plan.video!.filters)))
        #expect(sample.adjacent("-map", "0:1") && sample.adjacent("-ac", "2"))
        let input = try #require(sample.firstIndex(of: "-i"))
        #expect(sample.firstIndex(of: "-ss")! < input)
    }

    @Test func editedTimeMapsToSourceTime() throws {
        let edits = try compiled("av-basic", EditRecipe(trim: range("0.5", "1.5")))
        #expect(PreviewArguments.sourceTime(forEdited: .zero, edits: edits) == time("0.5"))
        #expect(PreviewArguments.sourceTime(forEdited: time("0.999"), edits: edits) == time("1.499"))
        #expect(PreviewArguments.sourceTime(forEdited: .seconds(1), edits: edits) == nil, "half-open: the end is outside")
        #expect(PreviewArguments.sourceTime(forEdited: MediaTime(value: -1, timescale: 1000)!, edits: edits) == nil)
    }

    @Test func largePicturesAreScaledDownForPreviewOnly() {
        #expect(PreviewArguments.fit(width: 3840, height: 2160, maximum: 1280, even: true) == [.scale(width: 1280, height: 720), .setSampleAspectRatioToSquare])
        #expect(PreviewArguments.fit(width: 320, height: 121, maximum: 1280, even: true) == [.scale(width: 320, height: 120), .setSampleAspectRatioToSquare])
        #expect(PreviewArguments.fit(width: 320, height: 121, maximum: 1920, even: false).isEmpty)
        #expect(PreviewArguments.fit(width: 3840, height: 2160, maximum: nil, even: false).isEmpty, "Save Frame keeps the output size")
    }

    @Test func savedFramesAreFullSizeAndNamedByTime() throws {
        let media = try asset("portrait-rotation")
        let video = try #require(media.videoStreams.first?.video)
        let still = try #require(PreviewArguments.sourceStill(sourcePath: "/in", videoStreamIndex: 0, video: video, at: .seconds(1),
                                                             outputPath: "/s.png", maximumSide: nil))
        #expect(still.adjacent("-filter:v", "transpose=cclock"), "orientation applied, no scaling")
        #expect(!still.contains("-compression_level"), "a saved frame keeps full PNG compression")
        #expect(OutputNaming.frameFileName(sourceFileName: "clip.mov", time: .seconds(65)) == "clip-frame-1-05.000.png")
        #expect(OutputNaming.frameFileName(sourceFileName: "trip", time: .seconds(3725)) == "trip-frame-1-02-05.000.png")
    }

    @Test func sourceStillsShowTheUprightReferencePicture() throws {
        let media = try asset("portrait-rotation")
        let video = try #require(media.videoStreams.first?.video)
        let still = try #require(PreviewArguments.sourceStill(sourcePath: "/in", videoStreamIndex: 0, video: video, at: .seconds(1), outputPath: "/s.png"))
        #expect(still.adjacent("-filter:v", "transpose=cclock") && still.adjacent("-ss", "1.000000"))
    }
}

@Suite("Preview geometry (M5)")
struct PreviewGeometryTests {
    @Test func letterboxingIsExcludedFromTheContentRect() {
        // 4:3 picture in a 16:9 view: pillarboxed.
        let content = PreviewGeometry.contentRect(pictureWidth: 320, pictureHeight: 240, viewWidth: 640, viewHeight: 360)
        #expect(content == ViewRect(x: 80, y: 0, width: 480, height: 360))
        // Portrait in a wide view; then a wide picture in a tall view (letterboxed).
        #expect(PreviewGeometry.contentRect(pictureWidth: 240, pictureHeight: 320, viewWidth: 600, viewHeight: 400)
            == ViewRect(x: 150, y: 0, width: 300, height: 400))
        #expect(PreviewGeometry.contentRect(pictureWidth: 320, pictureHeight: 160, viewWidth: 320, viewHeight: 320)
            == ViewRect(x: 0, y: 80, width: 320, height: 160))
    }

    @Test func cropRectsMapIntoTheView() {
        let content = PreviewGeometry.contentRect(pictureWidth: 320, pictureHeight: 240, viewWidth: 640, viewHeight: 360)
        let crop = CropRect(x: 40, y: 30, width: 160, height: 120)
        let rect = PreviewGeometry.viewRect(for: crop, content: content, pictureWidth: 320, pictureHeight: 240)
        #expect(rect == ViewRect(x: 140, y: 45, width: 240, height: 180))
    }

    @Test func draggingKeepsTheCropInsideThePicture() {
        let crop = CropRect(x: 100, y: 100, width: 100, height: 100)
        #expect(CropEditing.dragged(crop, handle: .body, dx: 500, dy: -500, pictureWidth: 320, pictureHeight: 240)
            == CropRect(x: 220, y: 0, width: 100, height: 100))
        #expect(CropEditing.dragged(crop, handle: .bottomRight, dx: 500, dy: 500, pictureWidth: 320, pictureHeight: 240)
            == CropRect(x: 100, y: 100, width: 220, height: 140))
        #expect(CropEditing.dragged(crop, handle: .topLeft, dx: 200, dy: 200, pictureWidth: 320, pictureHeight: 240)
            == CropRect(x: 184, y: 184, width: 16, height: 16), "never smaller than the minimum")
        #expect(CropEditing.clamped(CropRect(x: -5, y: 300, width: 1000, height: 2), pictureWidth: 320, pictureHeight: 240)
            == CropRect(x: 0, y: 224, width: 320, height: 16))
    }
}
