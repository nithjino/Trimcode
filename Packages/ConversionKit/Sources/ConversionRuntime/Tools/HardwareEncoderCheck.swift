import ConversionCore
import Foundation

/// Runtime smoke tests for hardware encoders (specification section 8.2): a listed VideoToolbox
/// or VAAPI encoder is offered only after a tiny generated encode succeeds with the same profile
/// arguments a real export uses. Results are cached per tool identity and encoder; a new
/// FFmpeg, or Check Again, tests again.
public actor HardwareEncoderCheck {
    private let runner: ProcessRunner
    private var cache: [Key: HardwareStatus] = [:]
    private var running: [Key: Task<HardwareStatus, Never>] = [:]
    public let timeout: Duration

    struct Key: Hashable {
        var toolchain: ToolchainFingerprint
        var encoder: EncoderID
    }

    public init(runner: ProcessRunner, timeout: Duration = .seconds(20)) {
        self.runner = runner
        self.timeout = timeout
    }

    /// Statuses for every hardware encoder this FFmpeg lists (others are omitted).
    public func check(ffmpegPath: String, toolchain: ToolchainFingerprint, capabilities: CapabilitySet?) async -> [EncoderID: HardwareStatus] {
        let profiles = ProfileRegistry.videoEncoders.values.filter { $0.isHardware && (capabilities?.listsEncoder($0.encoder.rawValue) ?? false) }
        // Started together: each smoke test is its own short FFmpeg launch, cached per encoder.
        let pending = profiles.map { profile in (profile.encoder, Task { await status(of: profile, ffmpegPath: ffmpegPath, toolchain: toolchain) }) }
        var result: [EncoderID: HardwareStatus] = [:]
        for (encoder, task) in pending { result[encoder] = await task.value }
        return result
    }

    public func forget() {
        cache = [:]
    }

    func status(of profile: VideoEncoderProfile, ffmpegPath: String, toolchain: ToolchainFingerprint) async -> HardwareStatus {
        let key = Key(toolchain: toolchain, encoder: profile.encoder)
        if let cached = cache[key] { return cached }
        if let task = running[key] { return await task.value }
        let task = Task { [runner, timeout] in await Self.smokeTest(profile, ffmpegPath: ffmpegPath, runner: runner, timeout: timeout) }
        running[key] = task
        let status = await task.value
        running[key] = nil
        cache[key] = status
        return status
    }

    #if os(Linux)
    private static let testSize = "640x360" // Some graphics cards refuse very small pictures.
    #else
    private static let testSize = "256x144"
    #endif

    /// Half a second of generated video through the encoder into the null muxer.
    static func smokeTest(_ profile: VideoEncoderProfile, ffmpegPath: String, runner: ProcessRunner, timeout: Duration) async -> HardwareStatus {
        guard let encoder = profile.arguments(rateControl: .averageBitrate(bitsPerSecond: profile.defaultBitrate),
                                              speed: profile.defaultSpeed, container: .mp4) else {
            return .unusable(reason: "its settings could not be prepared.")
        }
        let source = "testsrc2=size=\(testSize):rate=30:duration=0.5"
        let arguments = FFmpegArguments.quietHeader + profile.deviceArguments
            + ["-protocol_whitelist", "file,pipe", "-f", "lavfi", "-i", source]
            + (profile.uploadFilter(hdr: false).map { ["-filter:v", VideoFilter.chain([$0])] } ?? []) + encoder + ["-an", "-f", "null", "-"]
        let request = ProcessRequest(executable: URL(filePath: ffmpegPath), arguments: arguments, timeout: timeout,
                                     standardOutputRetention: .discard, standardErrorRetention: .tail(8 << 10))
        let result: ProcessResult
        do {
            result = try await runner.run(request)
        } catch {
            return .unusable(reason: "the test encode could not start (\(error)).")
        }
        if result.succeeded { return .usable }
        let message = result.lastErrorLine.trimmingCharacters(in: .whitespaces)
        if result.stopReason == .timedOut { return .unusable(reason: "the test encode did not finish.") }
        return .unusable(reason: message.isEmpty ? "the test encode failed (\(result.termination))." : "the test encode failed: \(message)")
    }
}
