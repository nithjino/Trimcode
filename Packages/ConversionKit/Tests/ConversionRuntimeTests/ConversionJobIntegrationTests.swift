import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import ConversionRuntime

/// M3 acceptance: one job through staging, progress, cancel, verification, and no-replace
/// publication, against real FFmpeg (specification section 12, M3).
@Suite(
    "Conversion job integration",
    .integrationFixtures,
    .timeLimit(.minutes(5))
)
struct ConversionJobIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()

    struct Setup {
        var job: ConversionJob
        var plan: ConversionPlan
        var destination: String
    }

    func setup(source path: String, destination: String, area: OutputArea = OutputArea(minimumFreeBytes: 1), service: ToolchainService? = nil,
               edit: (inout ConversionDraft.Settings) -> Void = { _ in }, transform: (ConversionPlan) throws -> ConversionPlan = { $0 },
               stallThreshold: Duration = .seconds(30), beforePublication: (@Sendable () async -> Void)? = nil) async throws -> Setup {
        let resolved: ToolchainService
        if let service { resolved = service } else { resolved = await toolchain() }
        let snapshot = await resolved.validatedSnapshot()
        let source = try await MediaInspector(runner: runner).inspect(path: path, ffprobePath: tools.ffprobePath, assetID: "src")
        var draft = ConversionDraft.make(for: source, outputDirectory: destination)
        draft.edit(edit)
        guard case .planned(let planned) = Planner.plan(draft, in: Planner.Context(asset: source, toolchain: snapshot.fingerprint,
                                                                                   capabilities: snapshot.capabilities?.capabilities), planID: "p") else {
            throw PlanningFixtures.Failure("not planned")
        }
        let plan = try transform(planned)
        let job = ConversionJob(plan: plan, attemptID: UUID().uuidString, runner: runner, toolchain: resolved, outputArea: area,
                                stallThreshold: stallThreshold, beforePublication: beforePublication)
        return Setup(job: job, plan: plan, destination: destination)
    }

    func stagingDirectories(in directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).filter { $0.hasPrefix(".VideoConverter-") }
    }

    func copyFixture(_ name: String, to scratch: Scratch) throws -> String {
        let copy = scratch.path("source-\(name).\(URL(filePath: PlanningFixtures.path(name)).pathExtension)")
        try FileManager.default.copyItem(atPath: PlanningFixtures.path(name), toPath: copy)
        return copy
    }

    // MARK: Success

    @Test func convertsVerifiesAndPublishesWithoutTouchingOtherFiles() async throws {
        let scratch = try Scratch()
        let destination = scratch.path("Out")
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
        let unrelated = destination + "/unrelated.mp4"
        try FileManager.default.copyItem(atPath: PlanningFixtures.path("video-only"), toPath: unrelated)
        let source = try copyFixture("av-basic", to: scratch)
        let (sourceHash, unrelatedHash) = (try sha256(source), try sha256(unrelated))

        let setup = try await setup(source: source, destination: destination)
        let (outcome, events) = await run(setup.job)
        guard case .completed(let output) = outcome else { Issue.record("\(outcome)"); return }
        #expect(output.path == destination + "/source-av-basic-converted.mp4")
        #expect(!output.renamedForCollision && output.size > 0)
        let stages = events.compactMap { if case .stage(let stage) = $0 { stage } else { nil } }
        #expect(stages == [.preparing, .encoding, .verifying, .publishing])
        let fractions = events.compactMap { if case .progress(let status) = $0 { status.estimate.fraction } else { nil } }
        #expect(fractions.allSatisfy { $0 < 1 }, "encoding progress never shows completion")

        let published = try await MediaInspector(runner: runner).inspect(path: output.path, ffprobePath: tools.ffprobePath, assetID: "o")
        #expect(OutputVerifier.mismatches(setup.plan.expected, actual: published).isEmpty)
        #expect(published.videoStreams.first?.codecName == "h264" && published.audioStreams.first?.codecName == "aac")
        // D32: the recording date is written, and the file keeps the source's dates.
        let recorded = try #require(setup.plan.creationTime)
        #expect(published.container.creationTime?.prefix(19) == recorded.prefix(19))
        let modified = { (path: String) in try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date }
        #expect(try modified(output.path) == modified(source))
        #expect(try sha256(source) == sourceHash, "source unchanged")
        #expect(try sha256(unrelated) == unrelatedHash, "existing output unchanged")
        #expect(stagingDirectories(in: destination).isEmpty)
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func audioLessSourceProducesAudioLessOutput() async throws {
        let scratch = try Scratch()
        let setup = try await setup(source: PlanningFixtures.path("video-only"), destination: scratch.directory)
        guard case .completed(let output) = await run(setup.job).0 else { Issue.record("not completed"); return }
        let published = try await MediaInspector(runner: runner).inspect(path: output.path, ffprobePath: tools.ffprobePath, assetID: "o")
        #expect(published.audioStreams.isEmpty)
    }

    // MARK: Names and collisions

    @Test func existingAndLateCollisionsGetNewNamesAndAreNeverReplaced() async throws {
        let scratch = try Scratch()
        let destination = scratch.directory
        try "first".write(toFile: destination + "/av-basic-converted.mp4", atomically: true, encoding: .utf8)
        let intruder = destination + "/av-basic-converted-2.mp4"
        let setup = try await setup(source: PlanningFixtures.path("av-basic"), destination: destination, beforePublication: {
            // Another app creates the reserved name while this job is about to publish.
            try? "intruder".write(toFile: intruder, atomically: true, encoding: .utf8)
        })
        guard case .completed(let output) = await run(setup.job).0 else { Issue.record("not completed"); return }
        #expect(output.path == destination + "/av-basic-converted-3.mp4")
        #expect(output.renamedForCollision)
        #expect(try String(contentsOfFile: destination + "/av-basic-converted.mp4", encoding: .utf8) == "first")
        #expect(try String(contentsOfFile: intruder, encoding: .utf8) == "intruder")
    }

    // MARK: Failures

    @Test func unwritableAndFullDestinationsFailBeforeEncoding() async throws {
        let scratch = try Scratch()
        let locked = scratch.path("locked")
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o555])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        let unwritable = try await setup(source: PlanningFixtures.path("av-basic"), destination: locked)
        guard case .failed(let failure) = await run(unwritable.job).0 else { Issue.record("expected failure"); return }
        #expect(failure.kind == .destinationNotWritable)
        #expect(try FileManager.default.contentsOfDirectory(atPath: locked).isEmpty)

        let tight = try await setup(source: PlanningFixtures.path("av-basic"), destination: scratch.directory,
                                    area: OutputArea(minimumFreeBytes: .max))
        guard case .failed(let space) = await run(tight.job).0 else { Issue.record("expected failure"); return }
        #expect(space.kind == .insufficientSpace)
    }

    /// Linux can't mount an image without root: `scripts/test-integration.sh` runs this test in its own
    /// namespace with a 24 MB disk and passes its path.
    static let smallDisk = ProcessInfo.processInfo.environment["VC_SMALL_DISK"]

    @Test(.enabled(if: !isLinux || smallDisk != nil, "Set VC_SMALL_DISK to an empty 24 MB disk (scripts/test-integration.sh)"))
    func diskFullDuringEncodingNeverPublishes() async throws {
        let scratch = try Scratch()
        let image = scratch.path("full.dmg")
        let mount = Self.smallDisk ?? scratch.path("Full Volume")
        let hdiutil = URL(filePath: "/usr/bin/hdiutil")
        if Self.smallDisk == nil {
            try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: false)
            let create = try await runner.run(ProcessRequest(executable: hdiutil, arguments: ["create", "-size", "24m", "-fs", "APFS",
                                                                                              "-volname", "VCDiskFull", "-layout", "NONE", image], timeout: .seconds(60)))
            try #require(create.succeeded, "hdiutil create: \(text(create.standardError))")
            let attach = try await runner.run(ProcessRequest(executable: hdiutil, arguments: ["attach", "-nobrowse", "-noautoopen", "-mountpoint", mount, image],
                                                             timeout: .seconds(60)))
            try #require(attach.succeeded, "hdiutil attach: \(text(attach.standardError))")
        }
        defer {
            if Self.smallDisk == nil { _ = try? Process.run(hdiutil, arguments: ["detach", "-force", mount]).waitUntilExit() }
        }

        // Incompressible noise makes the H.264 output far larger than the volume.
        let source = scratch.path("noise.mp4")
        let generate = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffmpegPath), arguments: [
            "-hide_banner", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=8,noise=alls=80:allf=t",
            "-c:v", "libx264", "-preset", "ultrafast", "-crf", "30", "file:" + source,
        ], timeout: .seconds(120)))
        try #require(generate.succeeded, "\(text(generate.standardError))")
        let setup = try await setup(source: source, destination: mount, area: OutputArea(minimumFreeBytes: 0))
        guard case .failed(let failure) = await run(setup.job).0 else { Issue.record("expected failure"); return }
        #expect(failure.kind == .diskFull, "\(failure.kind): \(failure.diagnostics.standardErrorTail.suffix(300))")
        let remaining = try FileManager.default.contentsOfDirectory(atPath: mount).filter { !$0.hasPrefix(".") || $0.hasPrefix(".VideoConverter") }
        #expect(remaining.isEmpty, "no published or staged file left: \(remaining)")
    }

    @Test func changedSourceOrToolsStopTheAttempt() async throws {
        let scratch = try Scratch()
        let source = try copyFixture("av-basic", to: scratch)
        let changed = try await setup(source: source, destination: scratch.directory)
        try Data("replaced".utf8).write(to: URL(filePath: source), options: .atomic)
        guard case .failed(let sourceFailure) = await run(changed.job).0 else { Issue.record("expected failure"); return }
        #expect(sourceFailure.kind == .sourceChanged)

        let staleTools = try await setup(source: PlanningFixtures.path("av-basic"), destination: scratch.directory,
                                         transform: { try PlanEditing.edit($0) { plan in
                                             var json = plan
                                             var toolchain = json["toolchain"] as! [String: Any]
                                             var ffmpeg = toolchain["ffmpeg"] as! [String: Any]
                                             ffmpeg["inode"] = 1
                                             toolchain["ffmpeg"] = ffmpeg
                                             json["toolchain"] = toolchain
                                             return json
                                         } })
        guard case .failed(let toolFailure) = await run(staleTools.job).0 else { Issue.record("expected failure"); return }
        #expect(toolFailure.kind == .toolsChanged)
    }

    @Test func verificationFailureDiscardsTheOutput() async throws {
        let scratch = try Scratch()
        let destination = scratch.directory
        let setup = try await setup(source: PlanningFixtures.path("av-basic"), destination: destination,
                                    transform: { try PlanEditing.edit($0) { plan in
                                        var json = plan
                                        var expected = json["expected"] as! [String: Any]
                                        var video = expected["video"] as! [String: Any]
                                        video["width"] = 999
                                        expected["video"] = video
                                        json["expected"] = expected
                                        return json
                                    } })
        guard case .failed(let failure) = await run(setup.job).0 else { Issue.record("expected failure"); return }
        #expect(failure.kind == .verificationFailed)
        #expect(failure.diagnostics.mismatches.contains { $0.contains("999") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination).filter { $0.hasSuffix(".mp4") }.isEmpty)
        #expect(stagingDirectories(in: destination).isEmpty)
    }

    @Test func silentFailingEncoderReportsStallAndFailure() async throws {
        let scratch = try Scratch()
        // Test-only fake FFmpeg: answers discovery, then a silent failing "encode".
        let fake = try scratch.script("Fake Tools/ffmpeg", """
            case "$2" in
            -version) echo "ffmpeg version 9.0.2 fake" ;;
            -encoders|-decoders|-muxers|-demuxers|-filters) echo "unreadable listing" ;;
            *) echo "Error opening output: Invalid argument" >&2; sleep 3; exit 1 ;;
            esac
            """)
        let setup = try await setup(source: PlanningFixtures.path("av-basic"), destination: scratch.directory,
                                    service: await toolchain(ffmpeg: fake), stallThreshold: .seconds(1))
        let (outcome, events) = await run(setup.job)
        #expect(events.contains { if case .stalled = $0 { true } else { false } })
        guard case .failed(let failure) = outcome else { Issue.record("expected failure"); return }
        #expect(failure.kind == .encodeFailed)
        #expect(failure.diagnostics.standardErrorTail.contains("Invalid argument"))
        #expect(failure.diagnostics.arguments.first == fake)
        #expect(failure.diagnostics.displayCommand.hasPrefix("'" + fake + "' "), "paths with spaces are quoted for display")
    }

    // MARK: Cancellation

    @Test func cancelMidEncodeRemovesOnlyOwnedFilesAndLeavesNoChild() async throws {
        let scratch = try Scratch()
        let destination = scratch.path("Out")
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
        try "keep".write(toFile: destination + "/mine.txt", atomically: true, encoding: .utf8)
        let source = try await longSource(scratch)
        let setup = try await setup(source: source, destination: destination)
        let job = setup.job
        let watcher = Task {
            for await event in job.events {
                if case .progress(let status) = event, (status.position?.seconds ?? 0) > 0.5 { job.cancel(); break }
            }
        }
        let started = ContinuousClock.now
        let outcome = await job.run()
        _ = await watcher.value
        guard case .canceled(let report) = outcome else { Issue.record("\(outcome)"); return }
        #expect(report.stage == .encoding && report.cleanedUp)
        #expect(ContinuousClock.now - started < .seconds(30))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination) == ["mine.txt"])
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func cancelBeforeRunCreatesNothing() async throws {
        let scratch = try Scratch()
        let setup = try await setup(source: PlanningFixtures.path("av-basic"), destination: scratch.directory)
        setup.job.cancel()
        guard case .canceled(let report) = await setup.job.run() else { Issue.record("expected cancel"); return }
        #expect(report.stage == .preparing)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.directory).isEmpty)
    }

    @Test func cancelRacingCompletionIsAlwaysOneCoherentOutcome() async throws {
        let scratch = try Scratch()
        let destination = scratch.directory
        var completed = 0, canceled = 0
        for iteration in 0..<12 {
            let setup = try await setup(source: PlanningFixtures.path("av-basic"), destination: destination)
            let job = setup.job
            let delay = Duration.milliseconds(iteration * 40)
            let canceler = Task { try? await Task.sleep(for: delay); job.cancel() }
            let outcome = await job.run()
            _ = await canceler.value
            switch outcome {
            case .completed(let output):
                completed += 1
                #expect(FileManager.default.fileExists(atPath: output.path))
            case .canceled(let report):
                canceled += 1
                #expect(report.cleanedUp)
            case .failed(let failure):
                Issue.record("race produced a failure: \(failure.kind) \(failure.diagnostics.mismatches)")
            }
            #expect(stagingDirectories(in: destination).isEmpty)
        }
        let published = try FileManager.default.contentsOfDirectory(atPath: destination).filter { $0.hasSuffix(".mp4") }
        #expect(published.count == completed, "every completed outcome has exactly one file; canceled ones have none")
        #expect(runner.liveProcessIDs.isEmpty)
        print("evidence cancel race: \(completed) completed, \(canceled) canceled of 12")
    }

    @Test func cancelDuringPublicationKeepsTheFinishedFile() async throws {
        let scratch = try Scratch()
        let box = JobBox()
        let setup = try await setup(source: PlanningFixtures.path("av-basic"), destination: scratch.directory,
                                    beforePublication: { box.job?.cancel() })
        box.job = setup.job
        guard case .completed(let output) = await run(setup.job).0 else { Issue.record("publication must not be interrupted"); return }
        #expect(output.cancelArrivedDuringPublication)
        #expect(FileManager.default.fileExists(atPath: output.path))
    }
}

/// Lets a test hook reach the job it was created for.
final class JobBox: @unchecked Sendable {
    // Written once before the job runs, read from the hook during the run. Test-only.
    var job: ConversionJob?
}

/// Edits a frozen plan through its Codable form (tests only), producing plans the planner would refuse.
enum PlanEditing {
    static func edit(_ plan: ConversionPlan, _ change: ([String: Any]) -> [String: Any]) throws -> ConversionPlan {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as! [String: Any]
        return try JSONDecoder().decode(ConversionPlan.self, from: JSONSerialization.data(withJSONObject: change(object)))
    }
}
