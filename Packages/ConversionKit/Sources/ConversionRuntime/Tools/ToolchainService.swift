import ConversionCore
import Foundation

/// The tools a plan may be validated against: discovery, identity, and listed capabilities.
public struct ToolchainSnapshot: Sendable, Hashable, Codable {
    public var discovery: ToolDiscoveryReport
    public var fingerprint: ToolchainFingerprint?
    /// `nil` when the tools are not ready.
    public var capabilities: CapabilityInventoryStatus?
    public var checkedAt: Date

    public var isReady: Bool { discovery.isReady }
    public var ffmpeg: ResolvedTool? { discovery.ffmpeg.resolved }
    public var ffprobe: ResolvedTool? { discovery.ffprobe.resolved }
    /// The components this FFmpeg lists, when they could be read.
    public var capabilitySet: CapabilitySet? { capabilities?.capabilities }
}

/// Owns tool resolution, identity checks, and capability caching (specification section 8.1–8.2).
///
/// - `refresh()` is "Check Again": full rediscovery. Capabilities are reused only when both
///   tools still have the same file identity and version.
/// - `validatedSnapshot()` is the cheap pre-attempt check: re-stat the resolved files and
///   rediscover if anything changed (for example a Homebrew symlink now points at a new Cellar).
/// - Freshness (code review R12): every refresh belongs to a configuration generation. A result
///   that finishes after the configuration changed is discarded (never installed) and the
///   caller gets the current configuration's result. Concurrent refreshes of one generation
///   share a single discovery and inventory; changing the configuration cancels the old one.
public actor ToolchainService {
    public let runner: ProcessRunner
    private let discovery: ToolDiscovery
    private let inventory: CapabilityInventory
    private let store: ToolConfigurationStore?

    public private(set) var configuration: ToolConfiguration
    public private(set) var configurationIssue: ToolConfigurationStore.LoadIssue?
    public private(set) var snapshot: ToolchainSnapshot?
    /// Number of capability collections performed; lets tests observe cache invalidation.
    public private(set) var capabilityCollections = 0
    /// Number of discoveries started; lets tests observe sharing of concurrent refreshes.
    public private(set) var discoveries = 0
    private var configurationGeneration = 0
    private var inFlight: (generation: Int, task: Task<ToolchainSnapshot?, Never>)?

    /// - Parameter configurationOverride: an in-memory configuration used instead of `store`
    ///   (verification launches); changes made through this service are then not persisted.
    public init(runner: ProcessRunner, discovery: ToolDiscovery, store: ToolConfigurationStore?,
                configurationOverride: ToolConfiguration? = nil, inventoryTimeout: Duration = .seconds(30)) {
        self.runner = runner
        self.discovery = discovery
        self.inventory = CapabilityInventory(runner: runner, timeout: inventoryTimeout)
        self.store = configurationOverride == nil ? store : nil
        if let configurationOverride {
            configuration = configurationOverride
        } else if let store {
            let loaded = store.load()
            configuration = loaded.configuration
            configurationIssue = loaded.issue
        } else {
            configuration = ToolConfiguration()
        }
    }

    /// Full rediscovery for the current configuration (joined if one is already running).
    @discardableResult
    public func refresh() async -> ToolchainSnapshot {
        while true {
            let generation = configurationGeneration
            let task: Task<ToolchainSnapshot?, Never>
            if let inFlight, inFlight.generation == generation {
                task = inFlight.task
            } else {
                task = Task { await self.collect(generation: generation) }
                inFlight = (generation, task)
            }
            let result = await task.value
            if inFlight?.task == task { inFlight = nil }
            if let result, generation == configurationGeneration { return result }
            // Superseded by a configuration change: answer for the current configuration instead.
        }
    }

    /// One discovery and (when needed) inventory; `nil` when the configuration changed meanwhile.
    private func collect(generation: Int) async -> ToolchainSnapshot? {
        discoveries += 1
        let report = await discovery.discover(explicit: configuration.explicitSelection)
        guard generation == configurationGeneration, !Task.isCancelled else { return nil }
        let fingerprint = report.fingerprint
        var capabilities: CapabilityInventoryStatus?
        if let fingerprint, let ffmpeg = report.ffmpeg.resolved {
            if let previous = snapshot, previous.fingerprint == fingerprint, let cached = previous.capabilities {
                capabilities = cached
            } else {
                capabilityCollections += 1
                let collected = await inventory.collect(ffmpegPath: ffmpeg.path)
                guard generation == configurationGeneration, !Task.isCancelled else { return nil }
                capabilities = collected
            }
        }
        let next = ToolchainSnapshot(discovery: report, fingerprint: fingerprint, capabilities: capabilities, checkedAt: Date())
        snapshot = next
        return next
    }

    /// Returns the current snapshot if both tools are unchanged on disk; otherwise rediscovers.
    public func validatedSnapshot() async -> ToolchainSnapshot {
        guard let snapshot, let fingerprint = snapshot.fingerprint,
              let ffmpeg = snapshot.ffmpeg, let ffprobe = snapshot.ffprobe else {
            return await refresh()
        }
        let current = (
            ToolDiscovery.fingerprint(kind: .ffmpeg, path: ffmpeg.path, versionText: fingerprint.ffmpeg.versionText),
            ToolDiscovery.fingerprint(kind: .ffprobe, path: ffprobe.path, versionText: fingerprint.ffprobe.versionText)
        )
        guard let currentFFmpeg = current.0, let currentFFprobe = current.1,
              ToolchainFingerprint(ffmpeg: currentFFmpeg, ffprobe: currentFFprobe).sameFiles(as: fingerprint) else {
            return await refresh()
        }
        return snapshot
    }

    /// Persists an explicit pair (or `nil` for automatic discovery) and rediscovers. A refresh
    /// still running for the previous configuration is canceled and never installed.
    @discardableResult
    public func setExplicitSelection(_ selection: ToolSelection?) async -> ToolchainSnapshot {
        configuration.explicitSelection = selection
        configurationIssue = nil
        configurationGeneration += 1
        inFlight?.task.cancel()
        inFlight = nil
        store?.save(configuration)
        return await refresh()
    }
}
