import ConversionCore
import Foundation
import Testing
@testable import ConversionRuntime

/// Runs only when `scripts/test-integration.sh` supplies an explicit absolute tool pair through
/// `VC_FFMPEG` / `VC_FFPROBE`. Absent tools mean these checks are skipped, never passed.
@Suite(
    "External FFmpeg integration",
    .enabled(if: ExternalTools.selection != nil, "Set VC_FFMPEG and VC_FFPROBE (scripts/test-integration.sh)"),
    .timeLimit(.minutes(2))
)
struct ExternalToolIntegrationTests {
    let runner = ProcessRunner()

    func service(explicit selection: ToolSelection) async -> ToolchainService {
        let service = ToolchainService(
            runner: runner,
            discovery: ToolDiscovery(runner: runner, policy: .none, environmentPATH: nil),
            store: nil
        )
        await service.setExplicitSelection(selection)
        return service
    }

    @Test func explicitPairValidatesWithFingerprintAndCapabilities() async throws {
        let selection = try #require(ExternalTools.selection)
        let snapshot = await service(explicit: selection).validatedSnapshot()
        #expect(snapshot.isReady, "discovery report: \(snapshot.discovery)")
        #expect(snapshot.discovery.pairing == .explicit)
        let ffmpeg = try #require(snapshot.discovery.ffmpeg.resolved)
        print("tested FFmpeg: \(ffmpeg.version.versionText) at \(ffmpeg.resolvedPath) support=\(ffmpeg.versionSupport)")
        let capabilities = try #require(snapshot.capabilities?.capabilities, "capabilities: \(String(describing: snapshot.capabilities))")
        #expect(capabilities.listsEncoder("libx264"))
        #expect(capabilities.listsMuxer("mp4") && capabilities.listsMuxer("matroska"))
        #expect(capabilities.listsFilter("scale"))
    }

    /// The help parser the profile tests rely on (D23) reads this FFmpeg's real output.
    @Test func encoderHelpParsesRealOutput() async throws {
        let selection = try #require(ExternalTools.selection)
        func help(_ encoder: String) async throws -> EncoderHelp? {
            let result = try await runner.run(ProcessRequest(executable: URL(filePath: selection.ffmpegPath),
                                                             arguments: ["-hide_banner", "-h", "encoder=" + encoder], timeout: .seconds(30)))
            return EncoderHelp.parse(text(result.standardOutput), encoder: encoder)
        }
        let x264 = try #require(try await help("libx264"))
        #expect(x264.pixelFormats.contains("yuv420p"))
        #expect(x264.optionNames.isSuperset(of: ["crf", "preset", "passlogfile"]))
        #expect(try await help("no_such_encoder") == nil)
    }

    @Test func boundedLavfiProbeReturnsJSONStreams() async throws {
        let selection = try #require(ExternalTools.selection)
        let service = await service(explicit: selection)
        let snapshot = await service.validatedSnapshot()
        let report = await FeasibilityCheck.run(snapshot: snapshot, runner: runner)
        #expect(await service.discoveries == 1)
        let probe = try #require(report.probe)
        #expect(probe.succeeded, "probe: \(probe)")
        #expect(probe.streamCodecs.count == 1)
        #expect(report.capabilities?.available == true)
    }

    @Test func symlinkedToolsInCustomLocationWithSpaces() async throws {
        let selection = try #require(ExternalTools.selection)
        let scratch = try Scratch()
        try scratch.symlink("My Tools ü/ffmpeg", to: selection.ffmpegPath)
        try scratch.symlink("My Tools ü/ffprobe", to: selection.ffprobePath)
        let report = await ToolDiscovery(runner: runner, policy: .none,
                                         environmentPATH: "/nonexistent/bin:" + scratch.path("My Tools ü")).discover()
        #expect(report.isReady && report.pairing == .sibling)
    }

    @Test func cancellingARealEncodeLeavesNoChild() async throws {
        let selection = try #require(ExternalTools.selection)
        let scratch = try Scratch()
        let handle = try runner.launch(ProcessRequest(
            executable: URL(filePath: selection.ffmpegPath),
            arguments: ["-hide_banner", "-nostdin", "-nostats", "-progress", "pipe:1", "-v", "error", "-n",
                        "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=600",
                        "-c:v", "libx264", "-preset", "veryslow", "-f", "mp4", "file:" + scratch.path("long.mp4")],
            escalationInterval: .seconds(2)
        ))
        var sawProgress = false
        for await event in handle.events {
            if case .standardOutput(let data) = event, text(data).contains("progress=") { sawProgress = true; break }
        }
        let started = ContinuousClock.now
        handle.cancel()
        let result = await handle.result()
        #expect(sawProgress)
        #expect(result.stopReason == .canceled)
        #expect(ContinuousClock.now - started < .seconds(6), "graceful budget is 4 s plus scheduling")
        #expect(await processIsGone(result.processID))
        #expect(runner.liveProcessIDs.isEmpty)
    }

    #if os(Linux)
    /// Linux sets priority per thread: every thread FFmpeg starts must have inherited it.
    @Test func lowPriorityReachesEveryFFmpegThread() async throws {
        let selection = try #require(ExternalTools.selection)
        let handle = try runner.launch(ProcessRequest(
            executable: URL(filePath: selection.ffmpegPath),
            arguments: ["-hide_banner", "-nostdin", "-nostats", "-progress", "pipe:1", "-v", "error",
                        "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=600", "-c:v", "libx264", "-f", "null", "-"],
            lowPriority: true
        ))
        defer { handle.cancel() }
        for await event in handle.events {
            if case .standardOutput(let data) = event, text(data).contains("progress=") { break }
        }
        let tasks = "/proc/\(handle.processID)/task"
        let priorities = try FileManager.default.contentsOfDirectory(atPath: tasks).compactMap { thread -> String? in
            guard let stat = try? String(contentsOfFile: "\(tasks)/\(thread)/stat", encoding: .utf8), let end = stat.lastIndex(of: ")") else { return nil }
            return String(stat[stat.index(after: end)...].split(separator: " ")[16]) // Field 19: nice.
        }
        #expect(priorities.count > 3 && Set(priorities) == ["10"], "\(priorities)")
    }
    #endif

    @Test func probesGeneratedFixtureWithHostileFilename() async throws {
        let selection = try #require(ExternalTools.selection)
        let scratch = try Scratch()
        let output = scratch.path("-leading dash 'quote' [x]; $(id).mp4")
        let encode = try await runner.run(ProcessRequest(
            executable: URL(filePath: selection.ffmpegPath),
            arguments: ["-hide_banner", "-nostdin", "-v", "error", "-n",
                        "-f", "lavfi", "-i", "testsrc2=size=128x72:rate=10:duration=1",
                        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-f", "mp4", "file:" + output],
            timeout: .seconds(30)
        ))
        #expect(encode.succeeded, "stderr: \(text(encode.standardError))")
        let probe = try await runner.run(ProcessRequest(
            executable: URL(filePath: selection.ffprobePath),
            arguments: ["-v", "error", "-show_format", "-show_streams", "-of", "json", "file:" + output],
            timeout: .seconds(30) // The suites run in parallel with encodes; 10 s was too short under that load.
        ))
        #expect(probe.succeeded, "stopped: \(String(describing: probe.stopReason)), stderr: \(text(probe.standardError))")
        #expect(text(probe.standardOutput).contains("\"codec_name\": \"h264\""))
    }
}

enum ExternalTools {
    static let selection: ToolSelection? = {
        let env = ProcessInfo.processInfo.environment
        guard let ffmpeg = env["VC_FFMPEG"], let ffprobe = env["VC_FFPROBE"],
              ffmpeg.hasPrefix("/"), ffprobe.hasPrefix("/") else { return nil }
        return ToolSelection(ffmpegPath: ffmpeg, ffprobePath: ffprobe)
    }()
}
