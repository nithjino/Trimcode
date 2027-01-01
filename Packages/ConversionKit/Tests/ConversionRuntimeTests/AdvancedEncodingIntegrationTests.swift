import ConversionCore
import Foundation
import Synchronization
import Testing
@testable import ConversionRuntime

/// M7 acceptance against real FFmpeg (specification section 12, M7): two-pass target sizes
/// are complete and honestly reported, cancel between passes never starts pass 2, retries use
/// their own statistics, oversize results are held and only saved on request, VideoToolbox is
/// smoke-tested and its output verified, and stream copy remuxes without re-encoding.
@Suite(
    "Advanced encoding integration",
    .integrationFixtures,
    .timeLimit(.minutes(10))
)
struct AdvancedEncodingIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()

    func plan(_ source: String, destination: String, service: ToolchainService, preset: Preset = PresetRegistry.generalMP4,
              hardware: [EncoderID: HardwareStatus] = [:], edit: (inout ConversionDraft.Settings) -> Void = { _ in }) async throws -> (ConversionPlan, QueueJob) {
        let snapshot = await service.validatedSnapshot()
        let asset = try await MediaInspector(runner: runner).inspect(path: source, ffprobePath: tools.ffprobePath, assetID: UUID().uuidString)
        var draft = ConversionDraft.make(for: asset, preset: preset, outputDirectory: destination)
        draft.edit(edit)
        let outcome = Planner.plan(draft, in: Planner.Context(asset: asset, toolchain: snapshot.fingerprint,
                                                              capabilities: snapshot.capabilities?.capabilities, hardware: hardware),
                                   planID: UUID().uuidString)
        guard case .planned(let plan) = outcome else { throw PlanningFixtures.Failure("not planned: \(outcome)") }
        return (plan, QueueJob(plan: plan, asset: asset, settings: draft.settings))
    }

    func source(_ scratch: Scratch, seconds: Int = 12, size: String = "640x360") async throws -> String {
        let path = scratch.path("source.mp4")
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffmpegPath), arguments: [
            "-hide_banner", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=\(size):rate=30:duration=\(seconds)",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest", "file:" + path,
        ], timeout: .seconds(120)))
        guard result.succeeded else { throw PlanningFixtures.Failure(String(decoding: result.standardError, as: UTF8.self)) }
        return path
    }

    func destination(_ scratch: Scratch) throws -> String {
        let path = scratch.path("Out")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func check(_ path: String, _ expected: ExpectedOutput) async throws(CancellationError) -> [String]? {
        try await OutputCheck.problems(path: path, expected: expected, assetID: "check", ffmpegPath: tools.ffmpegPath,
                                   ffprobePath: tools.ffprobePath, runner: runner)
    }

    // MARK: Two-pass target size

    @Test(arguments: [PresetRegistry.generalMP4, PresetRegistry.webm])
    func twoPassTargetSizeIsCompleteAndWithinTarget(_ preset: Preset) async throws {
        let scratch = try Scratch()
        let out = try destination(scratch)
        let service = await toolchain()
        let target: Int64 = 3 << 19 // 1.5 MiB for 12 s
        let (twoPass, _) = try await plan(try await source(scratch), destination: out, service: service, preset: preset) {
            $0.video.rateControl = .targetSize(bytes: target)
        }
        let plan = twoPass
        #expect(plan.video!.passCount == 2)
        let staging = Mutex<[String]>([])
        let job = ConversionJob(plan: plan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1)) { point in
            guard point == .betweenPasses else { return }
            // Pass 1 statistics live in this attempt's own staging directory.
            let dirs = ((try? FileManager.default.contentsOfDirectory(atPath: out)) ?? []).filter { $0.hasPrefix(".VideoConverter-") }
            staging.withLock { $0 = dirs.flatMap { dir in ((try? FileManager.default.contentsOfDirectory(atPath: out + "/" + dir)) ?? []).map { dir + "/" + $0 } } }
        }
        let (outcome, events) = await run(job)
        guard case .completed(let output) = outcome else {
            Issue.record("\(preset.name): \(outcome)")
            return
        }
        // Complete duration is part of the job's own verification; the size is measured, not assumed.
        #expect(output.size <= target, "\(preset.name): \(output.size) bytes for a \(target)-byte target")
        #expect(Double(output.size) >= Double(target) * 0.6, "\(preset.name): \(output.size) bytes — the budget was used, not wasted")
        let passes = events.compactMap { if case .pass(let number, let count) = $0 { [number, count] } else { nil } }
        #expect(passes == [[1, 2], [2, 2]])
        let lastPass = events.compactMap { if case .progress(let status) = $0 { status.pass } else { nil } }.last
        #expect(lastPass == 2)
        let during = staging.withLock { $0 }
        #expect(during.contains { $0 == ".VideoConverter-\(job.id)/pass-0.log" }, "pass log in the attempt's own folder: \(during)")
        #expect(files(out) == [plan.outputFileName], "pass logs and staging removed")
        #expect(try await check(output.path, plan.expected) == nil)
    }

    @Test func cancelBetweenPassesNeverStartsPassTwo() async throws {
        let scratch = try Scratch()
        let out = try destination(scratch)
        let service = await toolchain()
        let (twoPass, _) = try await plan(try await source(scratch, seconds: 4), destination: out, service: service) {
            $0.video.rateControl = .targetSize(bytes: 1 << 20)
        }
        let plan = twoPass
        let box = JobBox()
        let job = ConversionJob(plan: plan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1)) { point in
            if point == .betweenPasses { box.job?.cancel() }
        }
        box.job = job
        let (outcome, events) = await run(job)
        guard case .canceled(let report) = outcome else { Issue.record("\(outcome)"); return }
        #expect(report.stage == .encoding && report.cleanedUp)
        #expect(!events.contains { if case .pass(2, _) = $0 { true } else { false } }, "pass 2 never starts")
        #expect(files(out).isEmpty, "staging, pass logs, and partial output removed")
        await runner.waitForAll()
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func oversizeResultsAreHeldAndSavedOnlyOnRequest() async throws {
        let scratch = try Scratch()
        let out = try destination(scratch)
        let service = await toolchain()
        let (planned, queued) = try await plan(try await source(scratch, seconds: 4), destination: out, service: service) {
            $0.video.rateControl = .targetSize(bytes: 1 << 20)
        }
        // A limit the encode cannot meet: the budget stays as planned, the check uses 10 kB.
        let tight = try PlanEditing.edit(planned) { plan in
            var plan = plan
            var expected = plan["expected"] as! [String: Any]
            expected["sizeLimitBytes"] = 10_000
            plan["expected"] = expected
            return plan
        }
        let support = scratch.root.appending(path: "Support")
        let area = OutputArea(minimumFreeBytes: 1)
        func makeQueue() -> ConversionQueue {
            ConversionQueue(store: QueueStore(directory: support), journals: JournalStore(directory: support.appending(path: "Attempts")),
                            outputArea: area) { [runner] plan, attemptID, journal in
                ConversionJob(plan: plan, attemptID: attemptID, runner: runner, toolchain: service, outputArea: area, journal: journal)
            }
        }
        let queue = makeQueue()
        await queue.start()
        var job = queued
        job = QueueJob(id: job.id, plan: tight, asset: job.asset, settings: job.settings)
        await queue.enqueue(job)
        await eventually(120, "the encode finishes") { await queue.job(job.id)?.isFinished == true }
        guard case .failed(let failure)? = await queue.state(job.id), failure.kind == .oversize, let held = failure.held else {
            Issue.record("expected a held oversize result, got \(String(describing: await queue.state(job.id)))")
            return
        }
        #expect(held.bytes > 10_000 && held.targetBytes == 10_000)
        #expect(failure.message.contains("larger than"), Comment(rawValue: failure.message))
        #expect(FileManager.default.fileExists(atPath: held.path), "held privately")
        #expect(files(out).filter { !$0.hasPrefix(".") }.isEmpty, "nothing published as if it met the target")
        #expect(files(held.stagingDirectory) == ["output.mp4"], "pass logs removed; only the result is held")

        // A relaunch keeps the held file (it is still offered).
        let relaunched = makeQueue()
        await relaunched.start()
        #expect(FileManager.default.fileExists(atPath: held.path))

        guard case .adopted(let output) = await relaunched.publishHeld(job.id) else { Issue.record("save larger file"); return }
        #expect(output.exceededTargetBytes == 10_000 && output.fileName == tight.outputFileName && output.size == held.bytes)
        #expect(files(out) == [tight.outputFileName], "saved under its name; staging removed")
        #expect(try await check(output.path, tight.expected) == nil)
        #expect(files(support.appending(path: "Attempts").path(percentEncoded: false)).isEmpty)

        // Retry smaller: a new budget below the old one, from the measured overshoot.
        let smaller = try #require(TargetSizeBudget.recalculated(planned.video!.budget!, actualBytes: planned.video!.budget!.targetBytes * 2,
                                                                 videoRange: ProfileRegistry.videoEncoders[.libx264]!.bitrateRange))
        let retarget = try #require(planned.retargeted(smaller, planID: "retry"))
        #expect(retarget.video!.budget!.videoBitsPerSecond < planned.video!.budget!.videoBitsPerSecond && retarget.id != planned.id)
        await runner.waitForAll()
    }

    // MARK: Hardware

    @Test(.disabled(if: isLinux, "VideoToolbox is Apple only"))
    func videoToolboxIsSmokeTestedAndItsOutputsVerified() async throws {
        let scratch = try Scratch()
        let out = try destination(scratch)
        let service = await toolchain()
        let snapshot = await service.validatedSnapshot()
        let ffmpeg = try #require(snapshot.discovery.ffmpeg.resolved?.path)
        let statuses = await HardwareEncoderCheck(runner: runner).check(ffmpegPath: ffmpeg, toolchain: try #require(snapshot.fingerprint),
                                                                         capabilities: snapshot.capabilities?.capabilities)
        // This Apple-silicon Mac has VideoToolbox; a machine without it reports a reason instead.
        #expect(statuses[.h264VideoToolbox] == .usable && statuses[.hevcVideoToolbox] == .usable, "\(statuses)")
        guard statuses[.h264VideoToolbox] == .usable else { return }

        let source = PlanningFixtures.path("av-basic")
        for (preset, edit) in [(PresetRegistry.fastMP4, { (_: inout ConversionDraft.Settings) in }),
                               (PresetRegistry.fastMP4, { (settings: inout ConversionDraft.Settings) in
                                   settings = FormatChanges.changeContainer(settings, to: .mov).settings
                                   settings = FormatChanges.changeVideoEncoder(settings, to: .hevcVideoToolbox).settings
                               })] {
            let (hardwarePlan, _) = try await plan(source, destination: out, service: service, preset: preset, hardware: statuses, edit: edit)
            let job = ConversionJob(plan: hardwarePlan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1))
            let (outcome, _) = await run(job)
            guard case .completed(let output) = outcome else { Issue.record("\(hardwarePlan.video!.encoder): \(outcome)"); continue }
            // Probe and decode, as for any output (the job did this too).
            #expect(try await check(output.path, hardwarePlan.expected) == nil, "\(hardwarePlan.video!.encoder)")
        }
        #expect(files(out) == ["av-basic-converted.mov", "av-basic-converted.mp4"])
    }

    /// L8: each conversion's own final check compares the size, pixel format, length, and tags.
    @Test(.enabled(if: hasGraphicsCard, "needs /dev/dri/renderD128"), arguments: [EncoderID.h264VAAPI, .hevcVAAPI])
    func vaapiConvertsEveryKindOfEdit(encoder: EncoderID) async throws {
        let scratch = try Scratch()
        let out = try destination(scratch)
        let service = await toolchain()
        let snapshot = await service.validatedSnapshot()
        let ffmpeg = try #require(snapshot.discovery.ffmpeg.resolved?.path)
        let statuses = await HardwareEncoderCheck(runner: runner).check(ffmpegPath: ffmpeg, toolchain: try #require(snapshot.fingerprint),
                                                                         capabilities: snapshot.capabilities?.capabilities)
        #expect(statuses[encoder] == .usable, "\(statuses)")
        guard statuses[encoder] == .usable else { return }
        let edits: [(String, (inout EditRecipe) -> Void)] = [
            ("plain", { _ in }),
            ("1080p", { $0.resize = .exact(width: 1920, height: 1080) }),
            ("4K", { $0.resize = .exact(width: 3840, height: 2160) }),
            ("odd", { $0.resize = .exact(width: 854, height: 482); $0.rotation = .clockwise90 }),
            ("timeline", { $0.speed = PlaybackSpeed(Rational(2, 1)!); $0.resize = .exact(width: 1920, height: 1080) }),
        ]
        for (name, edit) in edits {
            let (hardwarePlan, _) = try await plan(PlanningFixtures.path("av-basic"), destination: out, service: service,
                                                   preset: PresetRegistry.generalMP4, hardware: statuses) {
                $0 = FormatChanges.changeVideoEncoder($0, to: encoder).settings
                $0.outputFileName = "\(name).mp4"
                edit(&$0.edits)
            }
            let job = ConversionJob(plan: hardwarePlan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1))
            let (outcome, _) = await run(job)
            guard case .completed = outcome else { Issue.record("\(name): \(outcome)"); continue }
        }
        #expect(files(out).count == edits.count)
    }

    // MARK: Stream copy

    @Test func streamCopyRemuxesWithoutReencoding() async throws {
        let scratch = try Scratch()
        let out = try destination(scratch)
        let service = await toolchain()
        let keep: (inout ConversionDraft.Settings) -> Void = {
            $0 = FormatChanges.changeContainer($0, to: .matroska).settings
            $0 = FormatChanges.changeVideoEncoder($0, to: .copy).settings
            $0 = FormatChanges.changeAudioEncoder($0, to: .copy).settings
        }
        let (copied, _) = try await plan(PlanningFixtures.path("av-basic"), destination: out, service: service, edit: keep)
        let job = ConversionJob(plan: copied, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1))
        let (outcome, _) = await run(job)
        guard case .completed(let output) = outcome else { Issue.record("\(outcome)"); return }
        #expect(output.fileName == "av-basic-converted.mkv")
        // The copied video packets are the source's: same packet count and sizes.
        func packets(_ path: String) async throws -> String {
            let result = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffprobePath), arguments: [
                "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=size", "-of", "csv=p=0", "file:" + path,
            ], timeout: .seconds(30)))
            return String(decoding: result.standardOutput, as: UTF8.self)
        }
        let sourcePackets = try await packets(PlanningFixtures.path("av-basic"))
        let outputPackets = try await packets(output.path)
        #expect(!sourcePackets.isEmpty && outputPackets == sourcePackets, "bit-identical video, not a re-encode")

        // A rotated source keeps its display matrix when copied, and verification expects it.
        let (portrait, _) = try await plan(PlanningFixtures.path("portrait-rotation"), destination: out, service: service) {
            $0 = FormatChanges.changeVideoEncoder($0, to: .copy).settings
            $0.audio = .none
        }
        let (rotated, _) = await run(ConversionJob(plan: portrait, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1)))
        guard case .completed(let kept) = rotated else { Issue.record("\(rotated)"); return }
        let inspected = try await MediaInspector(runner: runner).inspect(path: kept.path, ffprobePath: tools.ffprobePath, assetID: "kept")
        #expect(inspected.videoStreams.first?.video?.orientation == portrait.expected.video!.copiedGeometry?.orientation)
        #expect(inspected.videoStreams.first?.video?.orientation != .upright)
    }
}
