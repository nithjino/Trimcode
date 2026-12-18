import ConversionCore
import Foundation

/// Launch-context evidence: discovery, capability summary, and one bounded FFprobe JSON probe
/// of a generated `lavfi` source, run from whatever context the host process has (e.g. Finder).
public struct FeasibilityReport: Sendable, Codable {
    public struct ProbeCheck: Sendable, Codable {
        public var executable: String
        public var arguments: [String]
        public var exitStatus: Int32?
        public var stopReason: ProcessResult.StopReason?
        public var elapsedMilliseconds: Int
        public var outputBytes: Int
        public var streamCodecs: [String]
        public var problem: String?

        public var succeeded: Bool { problem == nil && exitStatus == 0 && !streamCodecs.isEmpty }
    }

    public struct CapabilitySummary: Sendable, Codable {
        public var available: Bool
        public var unavailableReason: String?
        public var encoderCount: Int
        public var muxerCount: Int
        public var filterCount: Int
        public var curatedEncodersListed: [String]
        public var curatedEncodersMissing: [String]
    }

    public var generatedAt: Date
    /// PATH the host process inherited. For a Finder/LaunchServices launch this is launchd's sparse PATH.
    public var inheritedPATH: String?
    public var hostExecutable: String?
    public var parentProcessID: Int32
    public var discovery: ToolDiscoveryReport
    public var capabilities: CapabilitySummary?
    public var probe: ProbeCheck?

    public var succeeded: Bool { discovery.isReady && (probe?.succeeded ?? false) }
}

public enum FeasibilityCheck {
    /// Generated input: one second of a 64×48 test pattern. No file, network, or user media.
    public static let probeArguments: [String] = [
        "-hide_banner", "-v", "error",
        "-f", "lavfi", "-i", "testsrc2=size=64x48:rate=5:duration=1",
        "-show_streams", "-show_format", "-of", "json",
    ]

    public static func run(service: ToolchainService) async -> FeasibilityReport {
        let snapshot = await service.refresh()
        var probe: FeasibilityReport.ProbeCheck?
        if let ffprobe = snapshot.ffprobe {
            probe = await runProbe(runner: service.runner, ffprobePath: ffprobe.path)
        }
        return FeasibilityReport(
            generatedAt: Date(),
            inheritedPATH: ProcessInfo.processInfo.environment["PATH"],
            hostExecutable: Bundle.main.executablePath,
            parentProcessID: getppid(),
            discovery: snapshot.discovery,
            capabilities: snapshot.capabilities.map(summary),
            probe: probe
        )
    }

    static func summary(_ status: CapabilityInventoryStatus) -> FeasibilityReport.CapabilitySummary {
        switch status {
        case .available(let set):
            FeasibilityReport.CapabilitySummary(
                available: true, unavailableReason: nil,
                encoderCount: set.encoders.count, muxerCount: set.muxers.count, filterCount: set.filters.count,
                curatedEncodersListed: CuratedCapabilities.encoders.filter(set.listsEncoder),
                curatedEncodersMissing: CuratedCapabilities.encoders.filter { !set.listsEncoder($0) }
            )
        case .unavailable(let reason):
            FeasibilityReport.CapabilitySummary(
                available: false, unavailableReason: reason, encoderCount: 0, muxerCount: 0, filterCount: 0,
                curatedEncodersListed: [], curatedEncodersMissing: []
            )
        }
    }

    static func runProbe(runner: ProcessRunner, ffprobePath: String) async -> FeasibilityReport.ProbeCheck {
        var check = FeasibilityReport.ProbeCheck(
            executable: ffprobePath, arguments: probeArguments, exitStatus: nil, stopReason: nil,
            elapsedMilliseconds: 0, outputBytes: 0, streamCodecs: [], problem: nil
        )
        do {
            let result = try await runner.run(ProcessRequest(
                executable: URL(filePath: ffprobePath),
                arguments: probeArguments,
                timeout: .seconds(10),
                standardOutputRetention: .head(1 << 20)
            ))
            if case .exited(let code) = result.termination { check.exitStatus = code }
            check.stopReason = result.stopReason
            check.elapsedMilliseconds = Int(result.elapsed.components.seconds * 1000)
                + Int(result.elapsed.components.attoseconds / 1_000_000_000_000_000)
            check.outputBytes = result.standardOutput.count
            if result.standardOutputTruncated {
                check.problem = "Probe output exceeded the retention limit."
            } else if result.succeeded {
                struct Probe: Decodable {
                    struct Stream: Decodable { var codec_name: String? }
                    var streams: [Stream]?
                }
                do {
                    let decoded = try JSONDecoder().decode(Probe.self, from: result.standardOutput)
                    check.streamCodecs = (decoded.streams ?? []).map { $0.codec_name ?? "unknown" }
                    if check.streamCodecs.isEmpty { check.problem = "Probe returned no streams." }
                } catch {
                    check.problem = "Probe JSON could not be decoded: \(error)"
                }
            } else {
                check.problem = "Probe failed: " + String(result.standardErrorText.prefix(1000))
            }
        } catch {
            check.problem = "Probe could not start: \(error)"
        }
        return check
    }
}
