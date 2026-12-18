import ConversionCore
import Foundation
@testable import ConversionRuntime

/// A real `ConversionJob` against fake FFmpeg/FFprobe scripts, for lifecycle edge cases only
/// (journal writes, cancellation, cleanup). No media is produced; codec behavior is covered by
/// the real-FFmpeg integration suites.
struct FakeJobHarness {
    let scratch: Scratch
    let runner = ProcessRunner()
    let toolchain: ToolchainService
    let journals: JournalStore
    let destination: String
    let plan: ConversionPlan
    /// Each line is one fake FFmpeg/FFprobe run after discovery: "encode", "decode", "probe".
    let runLog: String

    /// - Parameter probe: shell body the fake FFprobe runs to inspect the output.
    init(probe: String) async throws {
        let scratch = try Scratch()
        self.scratch = scratch
        runLog = scratch.path("runs.log")
        try scratch.script("bin/ffmpeg", """
            case "$2" in
            -version) echo "ffmpeg version 9.0.2 Copyright (c) fake"; echo "configuration: --fake"; exit 0 ;;
            -encoders|-decoders|-muxers|-demuxers|-filters|-h) exit 0 ;;
            esac
            for last; do :; done
            if [ "$last" = "-" ]; then echo decode >> '\(runLog)'; exit 0; fi
            echo encode >> '\(runLog)'
            printf 'converted' > "${last#file:}"
            """)
        try scratch.script("bin/ffprobe", """
            case "$2" in
            -version) echo "ffprobe version 9.0.2 Copyright (c) fake"; echo "configuration: --fake"; exit 0 ;;
            esac
            echo probe >> '\(runLog)'
            \(probe)
            """)
        toolchain = ToolchainService(
            runner: runner,
            discovery: ToolDiscovery(runner: runner, policy: ToolSearchPolicy(knownDirectories: [scratch.path("bin")]), environmentPATH: nil),
            store: nil)
        guard let fingerprint = await toolchain.refresh().fingerprint else { throw PlanningFixtures.Failure("fake tools not found") }

        let source = scratch.path("source.mp4")
        try Data("video".utf8).write(to: URL(filePath: source))
        destination = scratch.path("Out")
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        let document = try JSONDecoder().decode(ProbeDocument.self, from: Data(contentsOf: QueueFixtures.probeURL))
        let asset = try ProbeNormalizer.normalize(document, id: "asset", source: try MediaInspector.identity(of: source))
        let draft = ConversionDraft.make(for: asset, outputDirectory: destination)
        guard case .planned(let plan) = Planner.plan(draft, in: Planner.Context(asset: asset, toolchain: fingerprint, capabilities: nil),
                                                     planID: UUID().uuidString) else {
            throw PlanningFixtures.Failure("av-basic did not plan")
        }
        self.plan = plan
        journals = JournalStore(directory: scratch.root.appending(path: "Attempts", directoryHint: .isDirectory))
    }

    func job(checkpoint: (@Sendable (JobCheckpoint) -> Void)? = nil) throws -> (ConversionJob, AttemptJournalWriter) {
        let attemptID = UUID().uuidString
        let writer = try AttemptJournalWriter(store: journals, journal: AttemptJournal(attemptID: attemptID, jobID: "job"))
        let job = ConversionJob(plan: plan, attemptID: attemptID, runner: runner, toolchain: toolchain, outputArea: OutputArea(),
                                journal: writer, checkpoint: checkpoint)
        return (job, writer)
    }

    var runs: [String] {
        ((try? String(contentsOfFile: runLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Entries of the destination other than the person's files: leftovers of an attempt.
    var stagingLeftovers: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: destination)) ?? []).filter { $0.hasPrefix(OutputArea.stagingPrefix) }
    }
}
