import Testing
@testable import ConversionCore

/// M6 relinking rules: a moved identical file keeps its plan; a different or changed file
/// needs reinspection and a new plan (specification section 9.3).
@Suite("Relinking (M6)")
struct RelinkTests {
    @Test func sameMediaIgnoresWhereTheFileLivesButNothingElse() throws {
        let original = try asset("av-basic")
        var moved = original
        moved.id = "other-id"
        moved.source.path = "/Volumes/Elsewhere/renamed.mp4"
        moved.source.inode += 1
        #expect(original.hasSameMedia(as: moved))

        var shorter = original
        shorter.container.duration = .seconds(1)
        #expect(!original.hasSameMedia(as: shorter))

        var otherStreams = original
        otherStreams.streams.removeLast()
        #expect(!original.hasSameMedia(as: otherStreams))

        var otherGeometry = original
        otherGeometry.streams[0].video?.width = 640
        #expect(!original.hasSameMedia(as: otherGeometry))
    }

    @Test func relocationKeepsThePlanOnlyForTheIdenticalFile() throws {
        let plan = try planned(try plan("av-basic").0)
        var moved = plan.source
        moved.path = "/Users/test/Elsewhere/renamed.mp4"
        moved.resolvedPath = moved.path
        let relocated = try #require(plan.relocated(to: moved))
        #expect(relocated.source.path == moved.path)
        #expect(relocated.id == plan.id && relocated.video == plan.video && relocated.expected == plan.expected
                && relocated.outputFileName == plan.outputFileName && relocated.trim == plan.trim)

        var modified = moved
        modified.modificationTimeNanoseconds += 1
        #expect(plan.relocated(to: modified) == nil, "a modified file needs reinspection")
        var copied = moved
        copied.inode += 1
        #expect(plan.relocated(to: copied) == nil, "a copy is a different file: reinspect it")
    }

    @Test func customPresetsCaptureFormatAndEncodingOnly() throws {
        let (_, draft, _) = try plan("av-basic") { $0.edits.rotation = .clockwise90; $0.title = "Title" }
        let preset = Preset.custom(id: PresetID(rawValue: "custom-x"), name: "Mine", from: draft.settings)
        #expect(!preset.isBuiltIn && preset.container == draft.settings.container)
        #expect(preset.summary == "MP4 · H.264 · AAC")
        #expect(draft.settings.matches(preset))
        var changed = draft.settings
        changed.video.rateControl = .quality(30)
        #expect(!changed.matches(preset))
        #expect(!draft.settings.matchesPreset || draft.settings.matches(PresetRegistry.generalMP4))
    }
}
