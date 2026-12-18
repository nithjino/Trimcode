import ConversionCore
import Foundation

/// Result of collecting the listings. Unavailability affects only capability-dependent
/// features; it never makes ready tools unusable for ordinary conversion.
public enum CapabilityInventoryStatus: Sendable, Hashable, Codable {
    case available(CapabilitySet)
    case unavailable(reason: String)

    public var capabilities: CapabilitySet? {
        if case .available(let set) = self { set } else { nil }
    }
}

/// Bounded FFmpeg listings (specification section 8.2; only what the app reads, D23).
public struct CapabilityInventory: Sendable {
    public var runner: ProcessRunner
    public var timeout: Duration

    public init(runner: ProcessRunner, timeout: Duration = .seconds(30)) {
        self.runner = runner
        self.timeout = timeout
    }

    public func collect(ffmpegPath: String) async -> CapabilityInventoryStatus {
        // The three listings are independent: run them side by side (each is a separate FFmpeg launch).
        async let encoderListing = listing("-encoders", ffmpegPath)
        async let muxerListing = listing("-muxers", ffmpegPath)
        async let filterListing = listing("-filters", ffmpegPath)
        do {
            let encoders = try CapabilityListParser.parseCodecs(try await encoderListing, header: "Encoders:")
            let muxers = try CapabilityListParser.parseFormats(try await muxerListing, muxing: true)
            let filters = try CapabilityListParser.parseFilters(try await filterListing)
            return .available(CapabilitySet(encoders: encoders, muxers: muxers, filters: filters))
        } catch {
            return .unavailable(reason: String(describing: error))
        }
    }

    struct ListingFailed: Error, CustomStringConvertible {
        var listing: String
        var detail: String
        var description: String { "\(listing): \(detail)" }
    }

    private func listing(_ flag: String, _ ffmpegPath: String) async throws -> String {
        let label = flag
        let result = try await runner.run(ProcessRequest(
            executable: URL(filePath: ffmpegPath),
            arguments: ["-hide_banner", flag],
            timeout: timeout,
            standardOutputRetention: .head(2 << 20),
            standardErrorRetention: .tail(16 << 10),
            escalationInterval: .milliseconds(500),
            outputDrainGrace: .seconds(1)
        ))
        if result.stopReason == .timedOut { throw ListingFailed(listing: label, detail: "timed out") }
        guard result.succeeded else { throw ListingFailed(listing: label, detail: "terminated with \(result.termination)") }
        guard !result.standardOutputTruncated else { throw ListingFailed(listing: label, detail: "output exceeded the size limit") }
        return String(decoding: result.standardOutput, as: UTF8.self)
    }
}
