import ConversionCore
import ConversionRuntime
import Foundation
import Testing
#if os(Linux)
@testable import Trimcode
#endif

/// Code review R05: an import belongs to its source. Removing a source cancels its queued or
/// running inspection, nothing installs a draft for it afterwards, the remaining sources still
/// get probe permits, and repeated cycles leave no bookkeeping behind.
@Suite("Workspace imports", .serialized)
@MainActor
struct WorkspaceImportTests {
    let runner = ProcessRunner()

    func store(_ scratch: AppTestSupport.Scratch, probe: ScriptedProbe) async throws -> WorkspaceStore {
        WorkspaceStore(runner: runner, toolchain: try await AppTestSupport.toolchain(scratch, runner: runner), probe: probe.probe)
    }

    @Test func removingAProbingSourceCancelsItAndInstallsNothing() async throws {
        let scratch = try AppTestSupport.Scratch()
        let probe = ScriptedProbe()
        let workspace = try await store(scratch, probe: probe)
        let url = try scratch.video("probing.mp4")
        workspace.add([url])
        let id = try #require(workspace.sources.first?.id)
        await AppTestSupport.eventually { probe.started.count == 1 }

        workspace.remove(id)
        await AppTestSupport.eventually { probe.canceled.count == 1 && workspace.imports.isEmpty }
        #expect(workspace.sources.isEmpty && workspace.drafts.isEmpty, "no orphan draft")
        #expect(workspace.formatChangeNotes.isEmpty)
    }

    /// D52: copied settings reach every selected video; each keeps its own name. D54: applying cuts.
    @Test func settingsPasteOntoSeveralVideos() async throws {
        let scratch = try AppTestSupport.Scratch()
        let probe = ScriptedProbe()
        let workspace = try await store(scratch, probe: probe)
        let urls = try ["a.mp4", "b.mp4", "c.mp4"].map(scratch.video)
        workspace.add(urls)
        for url in urls { probe.release(url.path(percentEncoded: false)) }
        await AppTestSupport.eventually { workspace.drafts.count == 3 }
        let ids = workspace.sources.map(\.id)
        workspace.changeContainer(ids[0], to: .webm, capabilities: nil)
        workspace.copySettings(ids[0])
        workspace.pasteSettings(onto: Array(ids.dropFirst()))
        #expect(ids.allSatisfy { workspace.draft(for: $0)?.settings.container == .webm })
        #expect(workspace.draft(for: ids[1])?.settings.outputFileName == "b-converted.webm")

        // A GIF can't hold a subtitle track: a preset or a paste that makes one burns the subtitles in, and says so.
        let track = SubtitleChoice(source: .embedded(streamIndex: 3, codecName: "subrip"), mode: .softTrack)
        for id in ids { workspace.setEdits(id, undoName: "Subtitles") { $0.subtitles = track } }
        workspace.applyPreset(ids[0], PresetRegistry.gif)
        workspace.copySettings(ids[0])
        workspace.pasteSettings(onto: [ids[2]])
        for id in [ids[0], ids[2]] {
            #expect(workspace.draft(for: id)?.settings.edits.subtitles?.mode == .burnIn)
            #expect(workspace.formatChangeNotes[id]?.count == 1)
        }

        let parts = [TimeRange(start: .zero, end: .seconds(2))!, TimeRange(start: .seconds(5), end: .seconds(10))!]
        workspace.keepParts(ids[1], parts, duration: .seconds(10))
        #expect(workspace.draft(for: ids[1])?.settings.edits.segments == parts)
        workspace.keepParts(ids[1], [parts[1]], duration: .seconds(10))
        #expect(workspace.draft(for: ids[1])?.settings.edits.segments == [] && workspace.draft(for: ids[1])?.settings.edits.trim == parts[1])
    }

    /// D60: ⌘Z brings a removed video back with its edits, and earlier edits still undo.
    @Test func removalIsUndoneWithItsEdits() async throws {
        let scratch = try AppTestSupport.Scratch()
        let probe = ScriptedProbe()
        let workspace = try await store(scratch, probe: probe)
        let undo = UndoManager()
        undo.groupsByEvent = false
        workspace.undoManager = undo
        func step(_ change: () -> Void) { undo.beginUndoGrouping(); change(); undo.endUndoGrouping() }
        let urls = try ["a.mp4", "b.mp4"].map(scratch.video)
        workspace.add(urls)
        for url in urls { probe.release(url.path(percentEncoded: false)) }
        await AppTestSupport.eventually { workspace.drafts.count == 2 && workspace.imports.isEmpty }
        let ids = workspace.sources.map(\.id)
        #expect(workspace.unconvertedCount == 0)

        step { workspace.rotate(ids[0], clockwise: true) }
        #expect(workspace.unconvertedCount == 1)
        workspace.markConverted(ids[0])
        #expect(workspace.unconvertedCount == 0, "a queued conversion has these edits")
        step { workspace.flip(ids[0], horizontal: true) }
        let edits = workspace.draft(for: ids[0])?.settings.edits

        step { workspace.remove(ids[0]) }
        #expect(workspace.sources.map(\.id) == [ids[1]] && workspace.unconvertedCount == 0)
        undo.undo()
        #expect(workspace.sources.map(\.id) == ids, "back in its place")
        #expect(workspace.draft(for: ids[0])?.settings.edits == edits && workspace.unconvertedCount == 1)
        undo.undo()
        #expect(workspace.draft(for: ids[0])?.settings.edits.flipHorizontal == false)
        undo.redo()
        undo.redo()
        #expect(workspace.sources.map(\.id) == [ids[1]])

        // Undoing a format change takes its note away too.
        let track = SubtitleChoice(source: .embedded(streamIndex: 3, codecName: "subrip"), mode: .softTrack)
        step { workspace.setEdits(ids[1], undoName: "Subtitles") { $0.subtitles = track } }
        step { workspace.applyPreset(ids[1], PresetRegistry.gif) }
        #expect(workspace.formatChangeNotes[ids[1]]?.isEmpty == false)
        undo.undo()
        #expect(workspace.formatChangeNotes[ids[1]] == nil)
    }

    /// "Set up FFmpeg, then add the video again" works, and a duplicate is selected.
    @Test func addingAgainRetriesAFailedVideoAndSelectsADuplicate() async throws {
        let scratch = try AppTestSupport.Scratch()
        let probe = ScriptedProbe()
        let tools = ToolchainService(runner: runner, discovery: ToolDiscovery(runner: runner, policy: .none, environmentPATH: nil), store: nil)
        let workspace = WorkspaceStore(runner: runner, toolchain: tools, probe: probe.probe)
        let urls = try ["a.mp4", "b.mp4"].map(scratch.video)
        workspace.add(urls)
        let ids = workspace.sources.map(\.id)
        func failed(_ id: String) -> Bool { if case .failed? = workspace.source(id)?.state { true } else { false } }
        await AppTestSupport.eventually { ids.allSatisfy(failed) && workspace.imports.isEmpty }

        let ffmpeg = try scratch.script("ffmpeg", "echo 'ffmpeg version 9.0.2 Copyright (c) fake'")
        let ffprobe = try scratch.script("ffprobe", "echo 'ffprobe version 9.0.2 Copyright (c) fake'")
        await tools.setExplicitSelection(ToolSelection(ffmpegPath: ffmpeg, ffprobePath: ffprobe))
        workspace.add([urls[1]])
        #expect(workspace.sources.map(\.id) == ids && workspace.selection == .source(ids[1]))
        probe.release(urls[1].path(percentEncoded: false))
        await AppTestSupport.eventually { workspace.source(ids[1])?.asset != nil }
        #expect(failed(ids[0]), "only the video added again is inspected")
    }

    @Test func aProbeThatFinishesAfterRemovalInstallsNothing() async throws {
        let scratch = try AppTestSupport.Scratch()
        let probe = ScriptedProbe(honorsCancellation: false)
        let workspace = try await store(scratch, probe: probe)
        let url = try scratch.video("late.mp4")
        workspace.add([url])
        let id = try #require(workspace.sources.first?.id)
        await AppTestSupport.eventually { probe.started.count == 1 }
        workspace.remove(id)
        probe.release(url.path(percentEncoded: false)) // It succeeds anyway, after the source is gone.
        await AppTestSupport.eventually { workspace.imports.isEmpty }
        #expect(workspace.drafts.isEmpty, "the review's reproduction: success no longer recreates a draft")
    }

    @Test func queuedRemovalsNeverProbeAndOthersStillGetPermits() async throws {
        let scratch = try AppTestSupport.Scratch()
        let probe = ScriptedProbe()
        let workspace = try await store(scratch, probe: probe)
        let urls = try (1...5).map { try scratch.video("batch-\($0).mp4") }
        let paths = urls.map { $0.path(percentEncoded: false) }
        workspace.add(urls)
        let ids = workspace.sources.map(\.id)
        await AppTestSupport.eventually { probe.started.count == 2 } // Two concurrent probes at most.
        try await Task.sleep(for: .milliseconds(50))
        #expect(probe.started == [paths[0], paths[1]])

        workspace.remove(ids[2]) // Waiting for a permit.
        workspace.remove(ids[3])
        probe.release(paths[0])
        probe.release(paths[1])
        await AppTestSupport.eventually { probe.started.count == 3 }
        probe.release(paths[4])
        await AppTestSupport.eventually { workspace.imports.isEmpty }

        #expect(probe.started == [paths[0], paths[1], paths[4]], "removed waiting imports never probe")
        #expect(Set(workspace.sources.map(\.id)) == [ids[0], ids[1], ids[4]])
        #expect(workspace.sources.allSatisfy { $0.asset != nil }, "the remaining sources were inspected")
        #expect(Set(workspace.drafts.keys) == [ids[0], ids[1], ids[4]], "one draft per remaining source only")
    }

    @Test func repeatedAddRemoveCyclesLeaveNoBookkeeping() async throws {
        let scratch = try AppTestSupport.Scratch()
        let probe = ScriptedProbe()
        let workspace = try await store(scratch, probe: probe)
        for cycle in 0..<30 {
            workspace.add([try scratch.video("cycle-\(cycle).mp4")])
            if let id = workspace.sources.last?.id { workspace.remove(id) }
        }
        await AppTestSupport.eventually { workspace.imports.isEmpty }
        #expect(workspace.sources.isEmpty && workspace.drafts.isEmpty)
        // Permits were all returned: a new import still gets one at once.
        let last = try scratch.video("after.mp4")
        workspace.add([last])
        await AppTestSupport.eventually { probe.started.last == last.path(percentEncoded: false) }
        probe.release(last.path(percentEncoded: false))
        await AppTestSupport.eventually { workspace.drafts.count == 1 }
    }

    @Test func removalForgetsPendingSettingsForThatFile() async throws {
        let scratch = try AppTestSupport.Scratch()
        let probe = ScriptedProbe()
        let workspace = try await store(scratch, probe: probe)
        let url = try scratch.video("again.mp4")
        var custom = ConversionDraft.make(for: AppTestSupport.asset(path: url.path(percentEncoded: false), id: "x"), outputDirectory: "/tmp").settings
        custom.outputFileName = "from-a-job.mp4"
        workspace.open(url, settings: custom) // "Change Settings" on a job.
        let first = try #require(workspace.sources.first?.id)
        workspace.remove(first)
        await AppTestSupport.eventually { workspace.imports.isEmpty }

        workspace.add([url]) // Added again by hand: ordinary defaults, not the old job's settings.
        probe.release(url.path(percentEncoded: false))
        await AppTestSupport.eventually { workspace.drafts.count == 1 }
        #expect(workspace.drafts.values.first?.settings.outputFileName != "from-a-job.mp4")
    }

    /// The real inspector: removing the source stops the running FFprobe process.
    @Test func removingASourceStopsItsFFprobe() async throws {
        let scratch = try AppTestSupport.Scratch()
        let tools = try await AppTestSupport.toolchain(scratch, runner: runner, ffprobeBody: "sleep 30 & wait $!")
        let workspace = WorkspaceStore(runner: runner, toolchain: tools)
        workspace.add([try scratch.video("real.mp4")])
        let id = try #require(workspace.sources.first?.id)
        await AppTestSupport.eventually { !runner.liveProcessIDs.isEmpty }
        let removedAt = ContinuousClock.now
        workspace.remove(id)
        await AppTestSupport.eventually(5, "FFprobe was stopped") { runner.liveProcessIDs.isEmpty }
        #expect(ContinuousClock.now - removedAt < .seconds(5))
        await AppTestSupport.eventually { workspace.imports.isEmpty }
        #expect(workspace.drafts.isEmpty)
    }

    @Test func aCanceledWaiterLeavesTheLimiterWithoutAPermit() async throws {
        let limiter = AsyncLimiter(limit: 1)
        #expect(await limiter.acquire())
        let canceled = Task { await limiter.acquire() }
        await AppTestSupport.eventually { await limiter.waiting == 1 }
        canceled.cancel()
        #expect(await canceled.value == false)
        #expect(await limiter.waiting == 0)

        // FIFO hand-over to live waiters; the permit count stays exact.
        let first = Task { await limiter.acquire() }
        await AppTestSupport.eventually { await limiter.waiting == 1 }
        let second = Task { await limiter.acquire() }
        await AppTestSupport.eventually { await limiter.waiting == 2 }
        await limiter.release()
        #expect(await first.value)
        await limiter.release()
        #expect(await second.value)
        await limiter.release()
        #expect(await limiter.acquire(), "one permit is free again")
    }
}
