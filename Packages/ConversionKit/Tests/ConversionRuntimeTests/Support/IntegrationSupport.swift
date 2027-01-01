import ConversionCore
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing
@testable import ConversionRuntime

extension Trait where Self == ConditionTrait {
    /// Integration suites need the explicit tool pair and the generated fixtures.
    static var integrationFixtures: Self {
        .enabled(if: PlanningFixtures.available, "Set VC_FFMPEG, VC_FFPROBE and VC_FIXTURES (scripts/test-integration.sh)")
    }
}

/// Helpers shared by the suites that run the real FFmpeg pair from `scripts/test-integration.sh`.
protocol IntegrationSuite {
    var runner: ProcessRunner { get }
}

extension IntegrationSuite {
    var tools: ToolSelection { ExternalTools.selection! }

    /// A service with the explicit pair selected (optionally a different FFmpeg, same FFprobe).
    func toolchain(ffmpeg: String? = nil) async -> ToolchainService {
        let service = ToolchainService(runner: runner, discovery: ToolDiscovery(runner: runner, policy: .none, environmentPATH: nil), store: nil)
        await service.setExplicitSelection(ToolSelection(ffmpegPath: ffmpeg ?? tools.ffmpegPath, ffprobePath: tools.ffprobePath))
        return service
    }

    func ffmpeg(_ arguments: [String], timeout: Duration = .seconds(120)) async throws -> ProcessResult {
        try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffmpegPath), arguments: arguments, timeout: timeout,
                                            standardOutputRetention: .head(4 << 20), standardErrorRetention: .tail(4 << 20)))
    }

    /// Mean PSNR (dB) between two same-size pictures; `.infinity` for identical ones.
    /// Without `autorotate`, inputs are read with `-noautorotate`: a PNG extracted without
    /// neutralizing the source's display matrix keeps it in a form FFmpeg 9 applies again when
    /// reading the PNG (macOS sees no orientation tag), which would turn the reference picture
    /// before comparing (M5 finding). The app's stills neutralize the matrix, so they are upright
    /// and untagged.
    func psnr(_ a: String, _ b: String, autorotate: Bool = false) async throws -> Double {
        let read = autorotate ? [] : ["-noautorotate"]
        let result = try await ffmpeg(["-hide_banner", "-nostdin", "-nostats"] + read + ["-i", "file:" + a] + read + ["-i", "file:" + b,
                                       "-lavfi", "[0:v][1:v]psnr", "-f", "null", "-"])
        let log = text(result.standardError)
        guard let range = log.range(of: "average:") else { throw PlanningFixtures.Failure("no PSNR in: \(log.suffix(400))") }
        let value = log[range.upperBound...].prefix { !$0.isWhitespace }
        if value == "inf" { return .infinity }
        guard let decibels = Double(value) else { throw PlanningFixtures.Failure("unreadable PSNR \(value)") }
        return decibels
    }

    func sha256(_ path: String) throws -> String {
        SHA256.hash(data: try Data(contentsOf: URL(filePath: path))).map { String(format: "%02x", $0) }.joined()
    }

    func files(_ directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
    }

    /// A longer 720p source so cancellation and races land mid-encode.
    func longSource(_ scratch: Scratch, seconds: Int = 20) async throws -> String {
        let path = scratch.path("long.mp4")
        let result = try await ffmpeg([
            "-hide_banner", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=\(seconds)",
            "-f", "lavfi", "-i", "sine=duration=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-shortest", "file:" + path,
        ])
        guard result.succeeded else { throw PlanningFixtures.Failure(text(result.standardError)) }
        return path
    }

    /// Runs the job while collecting events; expects exactly one terminal event.
    func run(_ job: ConversionJob) async -> (JobOutcome, [JobEvent]) {
        async let collected: [JobEvent] = { var events: [JobEvent] = []; for await event in job.events { events.append(event) }; return events }()
        let outcome = await job.run()
        let events = await collected
        #expect(events.filter { if case .finished = $0 { true } else { false } }.count == 1)
        return (outcome, events)
    }
}

/// Exact media times for test literals ("1.5", "0:01.250").
func time(_ text: String) -> MediaTime { Timecode.parse(text)! }
func range(_ start: String, _ end: String) -> TimeRange { TimeRange(start: time(start), end: time(end))! }
