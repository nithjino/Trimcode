import Foundation
import Testing
@testable import ConversionCore

/// Decision D29: blurred rectangles and loudness normalization go through the timeline graph
/// shared by export and preview.
@Suite("Blur and loudness (D29)")
struct BlurLoudnessTests {
    func plan(_ edit: (inout ConversionDraft.Settings) -> Void) throws -> Planner.Outcome {
        let media = try asset("av-basic")
        var draft = ConversionDraft.make(for: media, outputDirectory: "/Users/test/Movies")
        draft.edit(edit)
        return Planner.plan(draft, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: try ffmpeg9Capabilities()), planID: "p")
    }

    func graphText(_ plan: ConversionPlan) throws -> String {
        graph(try #require(FFmpegArguments.encode(plan, inputPath: "/in.mp4", outputPath: "/s/out.mp4")))
    }

    @Test func blurIsACroppedBoxblurOverlaidInPlace() throws {
        let plan = try planned(try plan {
            $0.edits.blurs = [BlurRegion(x: 10, y: 20, width: 100, height: 50, strength: 2,
                                         interval: TimeRange(start: time("0.5"), end: time("1.5")))]
        })
        #expect(try graphText(plan) == "[0:0]null[base];[base]split[bk0][bc0];[bc0]crop=100:50:10:20,boxblur=11:1[bb0];"
                + "[bk0][bb0]overlay=x=10:y=20:enable='between(t,0.500000,1.500000)*lt(t,1.500000)'[bl0];[bl0]null[vout];[0:1]anull[aout]")
        #expect(plan.timeline?.blurs.count == 1)
    }

    @Test func blursComeBeforeImagesSoLayersStaySharp() throws {
        let image = SourceIdentity(path: "/i.png", resolvedPath: "/i.png", device: 1, inode: 1, size: 1, modificationTimeNanoseconds: 1)
        let plan = try planned(try plan {
            $0.edits.blurs = [BlurRegion(x: 0, y: 0, width: 40, height: 40, strength: 3)]
            $0.edits.overlays = [ImageOverlay(source: image, imageWidth: 10, imageHeight: 10, x: 0, y: 0, width: 10)]
        })
        let text = try graphText(plan)
        #expect(text.contains("boxblur=9:1[bb0]") && text.contains("[bl0][ov0]overlay="), "blur first, image on top: \(text)")
    }

    @Test func radiusStaysWithinBoxblursLimit() {
        #expect(BlurRegion(x: 0, y: 0, width: 8, height: 200, strength: 3).radius == 1)
        #expect(BlurRegion(x: 0, y: 0, width: 80, height: 80, strength: 2).radius == 19)
        #expect(BlurRegion(x: 0, y: 0, width: 400, height: 400, strength: 1).radius == 10)
        #expect(BlurRegion(x: 0, y: 0, width: 400, height: 400, strength: 3).radius == 30)
    }

    @Test func blursOutsideThePictureTooSmallOrLateAreRefused() throws {
        #expect(blockingCodes(try plan { $0.edits.blurs = [BlurRegion(x: 300, y: 0, width: 40, height: 40)] }) == [.overlayInvalid])
        #expect(blockingCodes(try plan { $0.edits.blurs = [BlurRegion(x: 0, y: 0, width: 4, height: 40)] }) == [.overlayInvalid])
        #expect(blockingCodes(try plan { $0.edits.blurs = [BlurRegion(x: 0, y: 0, width: 40, height: 40, strength: 9)] }) == [.overlayInvalid])
        #expect(blockingCodes(try plan {
            $0.edits.blurs = [BlurRegion(x: 0, y: 0, width: 40, height: 40, interval: TimeRange(start: .seconds(1), end: .seconds(99)))]
        }) == [.overlayInvalid])
        #expect(BlurRegion.centered(width: 320, height: 240) == BlurRegion(x: 80, y: 60, width: 160, height: 120))
    }

    @Test func loudnessNormalizesTheOutputAudioAt48kHz() throws {
        let plan = try planned(try plan { $0.edits.normalizeLoudness = true })
        #expect(try graphText(plan) == "[0:0]null[vout];[0:1]loudnorm=I=-16:TP=-1.5:LRA=11,aresample=48000[aout]")
        #expect(plan.timeline?.normalizeLoudness == true)
    }

    @Test func loudnessComesBeforeAudioFades() throws {
        let plan = try planned(try plan {
            $0.edits.normalizeLoudness = true
            $0.edits.fadeIn = time("0.5")
        })
        let text = try graphText(plan)
        #expect(text.contains("loudnorm=I=-16:TP=-1.5:LRA=11,aresample=48000,afade=t=in"), "\(text)")
    }

    @Test func loudnessWithoutAudioIsANoOpAndCopiedAudioIsRefused() throws {
        let silent = try planned(try plan {
            $0.audio = .none
            $0.edits.normalizeLoudness = true
        })
        #expect(silent.timeline?.normalizeLoudness == false)
        #expect(blockingCodes(try plan {
            $0 = FormatChanges.changeAudioEncoder($0, to: .copy).settings
            $0.edits.normalizeLoudness = true
        }).contains(.copyUnsupported))
    }

    @Test func draggingLayersStaysInsideThePicture() {
        let blur = CropRect(x: 10, y: 10, width: 40, height: 40)
        // Blurs may shrink to their own minimum (8), below the crop's 16.
        #expect(CropEditing.dragged(blur, handle: .bottomRight, dx: -100, dy: -100, pictureWidth: 320, pictureHeight: 240,
                                    minimumSide: BlurRegion.minimumSide) == CropRect(x: 10, y: 10, width: 8, height: 8))
        #expect(CropEditing.dragged(blur, handle: .body, dx: 500, dy: 0, pictureWidth: 320, pictureHeight: 240,
                                    minimumSide: BlurRegion.minimumSide) == CropRect(x: 280, y: 10, width: 40, height: 40))
        // Images keep their shape and stop at the picture's right edge.
        let image = CropRect(x: 20, y: 0, width: 100, height: 50)
        #expect(CropEditing.resizedKeepingShape(image, dx: 40, minimumSide: 8, pictureWidth: 320) == CropRect(x: 20, y: 0, width: 140, height: 70))
        #expect(CropEditing.resizedKeepingShape(image, dx: 999, minimumSide: 8, pictureWidth: 320).width == 300)
        #expect(CropEditing.resizedKeepingShape(image, dx: -999, minimumSide: 8, pictureWidth: 320) == CropRect(x: 20, y: 0, width: 8, height: 4))
    }

    @Test func newEditsRoundTrip() throws {
        var recipe = EditRecipe()
        recipe.blurs = [BlurRegion(x: 1, y: 2, width: 30, height: 40, strength: 1, interval: TimeRange(start: .zero, end: .seconds(1)))]
        recipe.normalizeLoudness = true
        #expect(try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(recipe)) == recipe)
        #expect(recipe.changesTimeline)
    }
}
