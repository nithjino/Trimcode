import ConversionCore
import Foundation

/// Runs `SizeEstimate`'s sample encodes (D37): the plan's own arguments on short windows, at low
/// priority, into a private temporary folder that is removed afterward.
public enum SizeEstimator {
    /// Estimated output bytes, or `nil` when the plan can't be sampled or a sample fails.
    /// Cancelling the calling task stops FFmpeg.
    public static func estimate(_ plan: ConversionPlan, sourceDuration: MediaTime?, ffmpegPath: String,
                                runner: ProcessRunner) async -> Int64? {
        if let exact = SizeEstimate.exact(for: plan, sourceDuration: sourceDuration) { return exact }
        let windows = SizeEstimate.windows(for: plan)
        guard !windows.isEmpty, let total = plan.expected.duration else { return nil }
        let folder = FileManager.default.temporaryDirectory.appending(path: "SizeEstimate-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: folder) }
        var bytes: Int64 = 0
        for (index, window) in windows.enumerated() {
            let path = folder.appending(path: "sample-\(index)").path(percentEncoded: false)
            guard let arguments = FFmpegArguments.encode(plan, inputPath: plan.source.path, outputPath: path, sample: window),
                  let result = try? await runner.run(ProcessRequest(
                      executable: URL(filePath: ffmpegPath), arguments: arguments, timeout: .seconds(120),
                      standardOutputRetention: .discard, standardErrorRetention: .tail(4 << 10), lowPriority: true)),
                  result.succeeded, !Task.isCancelled, let written = FileStatus(path: path) else { return nil }
            bytes += written.size
        }
        return SizeEstimate.extrapolate(sampledBytes: bytes, windows: windows, total: total)
    }
}
