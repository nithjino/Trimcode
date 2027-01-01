#if canImport(AVFoundation)
import AVFoundation
#endif
import ConversionCore
import ConversionRuntime
import Foundation
import Testing
#if os(Linux)
@testable import Trimcode
#endif

/// Code review R13: a source (or crop) still depends on the time, the selected video track,
/// and the tools — so switching tracks at the same time asks for the other track's frame, and an
/// unrelated draft edit (the output name) does not regenerate it.
@Suite("Preview still keys")
@MainActor
struct StillKeyTests {
    let asset = AppTestSupport.asset(path: "/Users/test/Movies/two-tracks.mkv", id: "two")
    let time = MediaTime.seconds(3)

    func draft(track: Int) -> ConversionDraft {
        var draft = ConversionDraft.make(for: asset, outputDirectory: "/Users/test/Movies")
        draft.edit { $0.videoStreamIndex = track }
        return draft
    }

    func key(_ draft: ConversionDraft, mode: PreviewModel.Mode = .source, crop: Bool = true,
             playability: PreviewModel.Playability = .playable) -> PreviewModel.StillKey? {
        PreviewModel.stillKey(draft: draft, mode: mode, cropEditing: crop, playability: playability, showingSample: false,
                              sourceTime: time, editedTime: time, toolchain: nil)
    }

    @Test func switchingTracksAtTheSameTimeChangesTheCropStill() throws {
        let first = try #require(key(draft(track: 0)))
        let second = try #require(key(draft(track: 1)))
        #expect(first != second, "the .task(id:) key changes, so the still is regenerated")
        #expect(first.videoStreamIndex == 0 && second.videoStreamIndex == 1)
        #expect(first.content == second.content, "same time")
    }

    @Test func switchingTracksChangesTheUnplayableSourceStill() throws {
        let first = try #require(key(draft(track: 0), crop: false, playability: .unplayable))
        let second = try #require(key(draft(track: 1), crop: false, playability: .unplayable))
        #expect(first != second)
        #expect(key(draft(track: 0), crop: false, playability: .playable) == nil, "AVPlayer shows playable sources")
    }

    @Test func unchangedStillUsesOneRequestAcrossModesWithoutRoundingItsTime() throws {
        let draft = draft(track: 0)
        var video = try #require(asset.stream(at: 0)?.video)
        video.dynamicRange = .hdrPQ
        let sourceTime = try #require(MediaTime.parse("3.724"))
        let recipe = EditRecipe(trim: TimeRange(start: .seconds(2), end: .seconds(8)))
        let compiled = try #require(EditCompiler.compile(recipe, video: video, sourceDuration: asset.duration, alignment: .none).edits)
        let preview = PreviewModel(sourceID: asset.id, sourceURL: URL(filePath: asset.source.path))
        preview.sourceTime = sourceTime
        preview.mode = .edited
        preview.carryPlayhead(from: .source, edits: compiled, video: video)
        #expect(preview.editedTime == MediaTime.parse("1.724"))
        func key(in mode: PreviewModel.Mode) -> PreviewModel.StillKey? {
            PreviewModel.stillKey(draft: draft, mode: mode, cropEditing: false, playability: .unplayable, showingSample: false,
                                  sourceTime: sourceTime, editedTime: preview.editedTime, toolchain: nil, compiled: compiled, video: video)
        }
        #expect(key(in: .source)?.content == .source(sourceTime))
        #expect(key(in: .source) == key(in: .edited))
        let sourceArguments = PreviewArguments.sourceStill(sourcePath: asset.source.path, videoStreamIndex: 0, video: video,
                                                           at: sourceTime, outputPath: "/tmp/preview.png")
        let editedArguments = PreviewArguments.still(sourcePath: asset.source.path, videoStreamIndex: 0, edits: compiled,
                                                     at: preview.editedTime, outputPath: "/tmp/preview.png")
        #expect(sourceArguments == editedArguments && sourceArguments != nil)
    }

    @Test(arguments: [false, true]) func sameTimeWithDifferentPictureUsesAnEditedStill(toneMap: Bool) throws {
        let draft = draft(track: 0)
        var video = try #require(asset.stream(at: 0)?.video)
        var recipe = EditRecipe()
        if toneMap {
            video.dynamicRange = .hdrPQ
            recipe.toneMapHDR = true
        } else {
            recipe.resize = .width(320)
        }
        let compiled = try #require(EditCompiler.compile(recipe, video: video, sourceDuration: asset.duration, alignment: .none).edits)
        let edited = PreviewModel.stillKey(draft: draft, mode: .edited, cropEditing: false, playability: .unplayable, showingSample: false,
                                           sourceTime: time, editedTime: time, toolchain: nil, compiled: compiled, video: video)
        #expect(edited?.content == .edited(time))
    }

    @Test func switchingPreviewModesCarriesPlayheadThroughABlurAndTrim() throws {
        let video = try #require(asset.stream(at: 0)?.video)
        var recipe = EditRecipe(trim: TimeRange(start: .seconds(2), end: .seconds(8)))
        recipe.blurs = [BlurRegion(x: 0, y: 0, width: 40, height: 40)]
        let compiled = try #require(EditCompiler.compile(recipe, video: video, sourceDuration: asset.duration, alignment: .none).edits)
        let preview = PreviewModel(sourceID: asset.id, sourceURL: URL(filePath: asset.source.path))
        preview.sourceTime = .seconds(4)
        preview.mode = .edited
        preview.carryPlayhead(from: .source, edits: compiled, video: video)
        #expect(preview.editedTime == .seconds(2))
        preview.editedTime = .seconds(3)
        preview.mode = .source
        preview.carryPlayhead(from: .edited, edits: compiled, video: video)
        #expect(preview.sourceTime == .seconds(5))
        #expect(preview.playheadEditedTime(edits: compiled) == .seconds(3))
        preview.sourceTime = .seconds(9)
        #expect(preview.playheadEditedTime(edits: compiled) == nil)
        preview.mode = .edited
        preview.carryPlayhead(from: .source, edits: compiled, video: video)
        #expect(preview.editedTime == MediaTime(value: 179, timescale: 30))
    }

    #if canImport(AVFoundation)
    @Test func sourceSeekSkipsTheCurrentOrPendingPosition() {
        let current = CMTime(value: 90, timescale: 30)
        let later = MediaTime.seconds(4)
        #expect(PreviewModel.sourceSeekTarget(time, current: current, pending: nil) == nil)
        #expect(PreviewModel.sourceSeekTarget(later, current: current, pending: later) == nil)
        #expect(PreviewModel.sourceSeekTarget(later, current: current, pending: nil) == CMTime(value: 4, timescale: 1))
        #expect(PreviewModel.sourceSeekTarget(time, current: current, pending: later) == CMTime(value: 3, timescale: 1))
    }
    #endif

    @Test func trimEditingRequiresSourceMode() {
        let preview = PreviewModel(sourceID: asset.id, sourceURL: URL(filePath: asset.source.path))
        preview.sourceTime = time
        #expect(preview.canEditTrim && preview.trimPlayhead == time)
        preview.mode = .edited
        #expect(!preview.canEditTrim && preview.trimPlayhead == nil)
        preview.mode = .source
        #expect(preview.canEditTrim && preview.trimPlayhead == time)
    }

    @Test func aCutGapDoesNotSnapBackIntoThePreviousSegment() throws {
        let video = try #require(asset.stream(at: 0)?.video)
        let boundary = try #require(MediaTime.parse("0.515"))
        var recipe = EditRecipe()
        recipe.segments = [try #require(TimeRange(start: .zero, end: boundary)),
                           try #require(TimeRange(start: .seconds(1), end: .seconds(2)))]
        let edits = try #require(EditCompiler.compile(recipe, video: video, sourceDuration: asset.duration, alignment: .none).edits)
        let preview = PreviewModel(sourceID: asset.id, sourceURL: URL(filePath: asset.source.path))
        preview.sourceTime = try #require(MediaTime.parse("0.75"))
        preview.mode = .edited
        preview.carryPlayhead(from: .source, edits: edits, video: video)
        #expect(preview.editedTime == boundary)
        #expect(preview.playheadSourceTime(edits: edits) == .seconds(1))
    }

    @Test func theStillIsBuiltFromTheKeysOwnTrackAndGeometry() throws {
        let small = try #require(key(draft(track: 0)))
        let large = try #require(key(draft(track: 1)))
        let smallArguments = try #require(PreviewModel.sourceStillArguments(small, asset: asset)?("/tmp/out.png", .none))
        let largeArguments = try #require(PreviewModel.sourceStillArguments(large, asset: asset)?("/tmp/out.png", .none))
        #expect(adjacent(smallArguments, "-map", "0:0") && adjacent(largeArguments, "-map", "0:1"))
        // 2560 × 1440 is scaled to the preview's 1920 limit; 640 × 480 is not scaled.
        #expect(largeArguments.contains { $0.contains("scale=1920:1080") })
        #expect(!smallArguments.contains { $0.contains("scale=") })
    }

    @Test func renamingTheOutputDoesNotRegenerateASourceStill() throws {
        var renamed = draft(track: 1)
        let before = try #require(key(renamed))
        let editedBefore = try #require(key(renamed, mode: .edited, crop: false))
        renamed.edit { $0.outputFileName = "renamed.mp4" }
        #expect(key(renamed) == before, "source stills ignore unrelated edits")
        #expect(key(renamed, mode: .edited, crop: false) != editedBefore, "edited stills follow the draft revision")
    }

    /// Through the store's real track switch (which also clears crop and resize).
    @Test func theWorkspacesTrackSwitchProducesTheNewKey() async throws {
        let scratch = try AppTestSupport.Scratch()
        let runner = ProcessRunner()
        let probe = ScriptedProbe()
        let workspace = WorkspaceStore(runner: runner, toolchain: try await AppTestSupport.toolchain(scratch, runner: runner), probe: probe.probe)
        let url = try scratch.video("two-tracks.mkv")
        workspace.add([url])
        probe.release(url.path(percentEncoded: false))
        await AppTestSupport.eventually { workspace.drafts.count == 1 }
        let id = try #require(workspace.sources.first?.id)
        workspace.selectVideoStream(id, 0)
        let firstDraft = try #require(workspace.draft(for: id))
        let before = try #require(key(firstDraft))
        workspace.selectVideoStream(id, 1)
        let secondDraft = try #require(workspace.draft(for: id))
        let after = try #require(key(secondDraft))
        #expect(before.videoStreamIndex == 0 && after.videoStreamIndex == 1 && before != after)
    }

    /// D43: an HDR sample needs Apple's HEVC encoder, listed by FFmpeg and found usable here.
    @Test func hdrSamplesNeedAUsableHEVCEncoder() {
        #expect(PreviewModel.hdrSampleBlockedReason(listed: true, status: .usable) == nil)
        #expect(PreviewModel.hdrSampleBlockedReason(listed: true, status: nil)?.hasPrefix("Checking") == true)
        #expect(PreviewModel.hdrSampleBlockedReason(listed: true, status: .unusable(reason: "x"))?.contains("Convert to SDR") == true)
        #expect(PreviewModel.hdrSampleBlockedReason(listed: false, status: .usable)?.contains("Convert to SDR") == true)
        #expect(PreviewModel.hdrSampleBlockedReason(listed: nil, status: nil)?.contains("couldn't verify") == true)
    }

    func adjacent(_ arguments: [String], _ first: String, _ second: String) -> Bool {
        zip(arguments, arguments.dropFirst()).contains { $0 == first && $1 == second }
    }
}
