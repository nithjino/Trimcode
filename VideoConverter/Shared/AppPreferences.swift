import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Observation
import Synchronization

/// Settings › General (specification section 4.5): default preset, where new conversions are
/// saved, and the completion sound (off by default). Simple values in UserDefaults; launches
/// with `-VCSupportDirectory` (verification) keep them in memory so the person's settings are
/// never read or changed.
@MainActor @Observable
final class AppPreferences {
    enum Destination: Hashable {
        /// Next to each source video.
        case besideSource
        case folder(String)
    }

    private let defaults: UserDefaults?

    var defaultPresetID: PresetID {
        didSet { defaults?.set(defaultPresetID.rawValue, forKey: "DefaultPresetID") }
    }

    var destination: Destination {
        didSet {
            if case .folder(let path) = destination { defaults?.set(path, forKey: "DestinationFolder") }
            else { defaults?.removeObject(forKey: "DestinationFolder") }
        }
    }

    var playsCompletionSound: Bool {
        didSet { defaults?.set(playsCompletionSound, forKey: "PlayCompletionSound") }
    }

    /// Encodes run at utility QoS so the computer stays responsive during long encodes (decision D29). On by default.
    var lowPriorityConversions: Bool {
        didSet {
            defaults?.set(lowPriorityConversions, forKey: "LowPriorityConversions")
            lowPriorityFlag.value = lowPriorityConversions
        }
    }

    /// Posts a notification when a conversion ends while the app is in the background. On by default.
    var notifiesInBackground: Bool {
        didSet { defaults?.set(notifiesInBackground, forKey: "NotifyInBackground") }
    }

    /// Estimates each video's output file size from sample encodes (decision D37). Off by
    /// default: the samples use CPU, and the result is only a guess.
    var estimatesOutputSize: Bool {
        didSet { defaults?.set(estimatesOutputSize, forKey: "EstimateOutputSize") }
    }

    /// "Create Subtitles from Speech" in the inspector (decision D56). Off by default: it needs a
    /// large model download, which the person agrees to in Settings.
    var automaticSubtitles: Bool {
        didSet { defaults?.set(automaticSubtitles, forKey: "AutomaticSubtitles") }
    }

    /// The low-priority setting, readable from the queue's job factory off the main actor.
    nonisolated let lowPriorityFlag = SendableFlag(true)

    /// Most FFmpeg inputs one timeline may open (decision D22), clamped to the accepted range.
    /// Applies to planning and previews from now on; queued conversions keep their frozen plans.
    var maximumTimelineInputs: Int {
        didSet {
            let clamped = Self.clampedInputs(maximumTimelineInputs)
            if clamped != maximumTimelineInputs { maximumTimelineInputs = clamped }
            defaults?.set(clamped, forKey: "MaximumTimelineInputs")
        }
    }

    /// How many conversions run at once (decision D38): one by default, at most
    /// `maximumConcurrentConversions`. Lowering it never stops a running conversion.
    var concurrentConversions: Int {
        didSet {
            let clamped = Self.clampedConcurrency(concurrentConversions)
            if clamped != concurrentConversions { concurrentConversions = clamped }
            defaults?.set(clamped, forKey: "ConcurrentConversions")
        }
    }

    static func clampedConcurrency(_ value: Int) -> Int { min(max(value, 1), maximumConcurrentConversions) }

    /// The most conversions this Mac may run at once (D38).
    nonisolated static let maximumConcurrentConversions = concurrencyCap(
        performanceCores: performanceCoreCount, memoryBytes: ProcessInfo.processInfo.physicalMemory)

    /// Half the performance cores (one software encode already keeps several cores busy, so more
    /// jobs mostly split the same cores) and one per 4 GiB of memory (a 4K timeline may buffer
    /// 1 GiB, D18, plus decoders), between 1 and 4.
    nonisolated static func concurrencyCap(performanceCores: Int, memoryBytes: UInt64) -> Int {
        min(4, max(1, min(performanceCores / 2, Int(memoryBytes >> 30) / 4)))
    }

    /// Apple silicon's performance cores; on an Intel Mac or Linux, half the logical cores (hyper-threading).
    nonisolated static var performanceCoreCount: Int {
        #if canImport(Darwin)
        var cores: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) == 0, cores > 0 { return Int(cores) }
        #endif
        return ProcessInfo.processInfo.activeProcessorCount / 2
    }

    static func clampedInputs(_ value: Int) -> Int {
        min(max(value, EditCompiler.timelineInputRange.lowerBound), EditCompiler.timelineInputRange.upperBound)
    }

    convenience init(persistent: Bool) {
        self.init(defaults: persistent ? AppIdentity.defaults : nil)
    }

    /// `nil` keeps everything in memory (verification launches); tests pass their own suite.
    init(defaults: UserDefaults?) {
        self.defaults = defaults
        defaultPresetID = defaults?.string(forKey: "DefaultPresetID").map(PresetID.init(rawValue:)) ?? .generalMP4
        destination = defaults?.string(forKey: "DestinationFolder").flatMap { $0.hasPrefix("/") ? Destination.folder($0) : nil } ?? .besideSource
        playsCompletionSound = defaults?.bool(forKey: "PlayCompletionSound") ?? false
        let lowPriority = defaults?.object(forKey: "LowPriorityConversions") as? Bool ?? true
        lowPriorityConversions = lowPriority
        lowPriorityFlag.value = lowPriority
        notifiesInBackground = defaults?.object(forKey: "NotifyInBackground") as? Bool ?? true
        estimatesOutputSize = defaults?.bool(forKey: "EstimateOutputSize") ?? false
        automaticSubtitles = defaults?.bool(forKey: "AutomaticSubtitles") ?? false
        let savedInputs = defaults?.object(forKey: "MaximumTimelineInputs") as? Int
        maximumTimelineInputs = Self.clampedInputs(savedInputs ?? EditCompiler.defaultMaximumTimelineInputs)
        concurrentConversions = Self.clampedConcurrency(defaults?.object(forKey: "ConcurrentConversions") as? Int ?? 1)
    }

    var destinationFolder: String? {
        if case .folder(let path) = destination { path } else { nil }
    }
}

/// A Bool shared with nonisolated code.
final class SendableFlag: Sendable {
    private let state: Mutex<Bool>
    init(_ value: Bool) { state = Mutex(value) }
    var value: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}
