import ConversionCore
import ConversionRuntime
import Foundation
import Testing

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

    func adjacent(_ arguments: [String], _ first: String, _ second: String) -> Bool {
        zip(arguments, arguments.dropFirst()).contains { $0 == first && $1 == second }
    }
}
