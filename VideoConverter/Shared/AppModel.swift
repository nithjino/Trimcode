import ConversionCore
import ConversionRuntime
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Observation

/// Composition root: one process runner, toolchain service, output area, workspace, queue,
/// preferences, and custom presets for the app.
@MainActor @Observable
final class AppModel {
    enum ToolState {
        case checking
        case ready(ToolchainSnapshot)
        case unavailable(ToolchainSnapshot)

        var snapshot: ToolchainSnapshot? {
            switch self {
            case .checking: nil
            case .ready(let snapshot), .unavailable(let snapshot): snapshot
            }
        }

        var report: ToolDiscoveryReport? { snapshot?.discovery }
    }

    let options: LaunchOptions
    /// Window › Show Logs, and standard error when started from Terminal.
    let log = AppLog()
    let logger: LogSink
    /// Owns every child process the app launches; each command and its result is logged.
    let runner: ProcessRunner
    let toolchain: ToolchainService
    let outputArea = OutputArea()
    let workspace: WorkspaceStore
    let jobs: JobController
    /// Preview stills and samples (one generation at a time, bounded cache).
    let previews: PreviewService
    let preferences: AppPreferences
    /// Queue, attempt journals, and custom presets (Application Support, or `-VCSupportDirectory`).
    let supportDirectory: URL
    private let presetStore: PresetStore
    private(set) var customPresets: [Preset] = []

    private(set) var toolState: ToolState = .checking
    /// Smoke-test results for listed hardware encoders (M7); empty until checked.
    private(set) var hardware: [EncoderID: HardwareStatus] = [:]
    private let hardwareCheck: HardwareEncoderCheck
    private(set) var feasibility: FeasibilityReport?
    private(set) var explicitSelection: ToolSelection?
    private(set) var configurationIssue: ToolConfigurationStore.LoadIssue?
    /// Long helpers the person starts (cuts, quality, speech), one at a time.
    let helper = HelperTask()
    /// Filmstrips and cut findings of the videos in the list (`AppModel+Analysis`).
    var strips: [String: TimelineStrip] = [:]
    var cutFindings: [String: CutFindings] = [:]
    let speechModels: SpeechModelStore
    var speechModel: SpeechModelState = .missing
    @ObservationIgnored var speechDownload: Task<Void, Never>?
    /// Opens the workspace window, or brings it forward.
    @ObservationIgnored var openWorkspace: (() -> Void)?

    init(options: LaunchOptions) {
        self.options = options
        logger = LogSink(store: log)
        runner = ProcessRunner(observer: logger.processObserver)
        logger.record(.tools, "Trimcode started", details: Bundle.main.bundleURL.path(percentEncoded: false))
        let discovery = options.simulateMissingTools
            ? ToolDiscovery(runner: runner, policy: .none, environmentPATH: nil)
            : ToolDiscovery(runner: runner)
        // Verification launches must not read or overwrite the person's saved preference.
        let override: ToolConfiguration? = if let explicit = options.explicitTools {
            ToolConfiguration(explicitSelection: ToolSelection(ffmpegPath: explicit.ffmpeg, ffprobePath: explicit.ffprobe))
        } else if options.simulateMissingTools {
            ToolConfiguration()
        } else {
            nil
        }
        toolchain = ToolchainService(runner: runner, discovery: discovery, store: ToolConfigurationStore(suiteName: AppIdentity.defaultsSuite),
                                     configurationOverride: override)
        workspace = WorkspaceStore(runner: runner, toolchain: toolchain)
        workspace.logger = logger
        hardwareCheck = HardwareEncoderCheck(runner: runner)
        let cache = options.previewCacheDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? PreviewService.defaultDirectory(bundleIdentifier: AppIdentity.identifier)
        previews = PreviewService(runner: runner, directory: cache)

        supportDirectory = options.supportDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: AppIdentity.identifier, directoryHint: .isDirectory)
        speechModels = SpeechModelStore(directory: supportDirectory.appending(path: "Speech Model", directoryHint: .isDirectory))
        preferences = AppPreferences(persistent: options.supportDirectory == nil)
        presetStore = PresetStore(directory: supportDirectory)
        let presets = presetStore.load()
        customPresets = presets.presets

        let checkpoint = Self.testCheckpoint(options)
        let queue = ConversionQueue(store: QueueStore(directory: supportDirectory),
                                    journals: JournalStore(directory: supportDirectory.appending(path: "Attempts", directoryHint: .isDirectory)),
                                    outputArea: outputArea) {
            [runner, toolchain, outputArea, lowPriority = preferences.lowPriorityFlag] plan, attemptID, journal in
            ConversionJob(plan: plan, attemptID: attemptID, runner: runner, toolchain: toolchain, outputArea: outputArea,
                          journal: journal, checkpoint: checkpoint, lowPriority: lowPriority.value)
        }
        jobs = JobController(queue: queue)
        jobs.logger = logger
        jobs.playsCompletionSound = { [preferences] in preferences.playsCompletionSound }
        jobs.notifiesInBackground = { [preferences] in preferences.notifiesInBackground }
        // Export priority (section 10), enforced by the preview service itself.
        jobs.activeChanged = { [previews] running in Task { await previews.setSamplesAllowed(!running) } }
        workspace.sourceRemoved = { [weak self] id in
            self?.analyses[id] = nil
            self?.sizeEstimates[id] = nil
            self?.strips[id] = nil
            self?.cutFindings[id] = nil
            self?.helper.forget(id)
        }
        if speechModels.isInstalled { speechModel = .installed }
        if let note = presets.note { jobs.addNote(note) }
        applyPreferences()
    }

    /// New drafts follow Settings › General; a verification launch's `-VCOutputDirectory` wins.
    func applyPreferences() {
        workspace.defaultDestination = options.outputDirectory ?? preferences.destinationFolder
        workspace.defaultPreset = preset(preferences.defaultPresetID) ?? PresetRegistry.generalMP4
    }

    /// Quit: the queue stops scheduling and its running attempt is canceled and saved first,
    /// then every other child is stopped and reaped. Launches after this are refused.
    func shutdown() async {
        cancelSpeechDownload()
        helper.cancel()
        await jobs.shutdown()
        await runner.shutdown()
    }

    /// Debug builds only: force-quit at an attempt checkpoint (crash-recovery UI tests).
    private static func testCheckpoint(_ options: LaunchOptions) -> (@Sendable (JobCheckpoint) -> Void)? {
        #if DEBUG
        guard let name = options.terminateAt, let target = JobCheckpoint(rawValue: name) else { return nil }
        return { point in
            guard point == target else { return }
            kill(getpid(), SIGKILL)
            // SIGKILL is not instantaneous for the calling thread: never let it take another step.
            while true { pause() }
        }
        #else
        return nil
        #endif
    }

    // MARK: Presets

    var allPresets: [Preset] { PresetRegistry.builtIn + customPresets }

    func preset(_ id: PresetID) -> Preset? { allPresets.first { $0.id == id } }

    /// Why this FFmpeg or Mac can't use the preset, or `nil`.
    func unavailableReason(_ preset: Preset) -> String? {
        PresetRegistry.unavailableReason(preset, capabilities: capabilities, hardware: hardware)
    }

    /// The preset's name in a menu; an unavailable one is also disabled there.
    func menuTitle(_ preset: Preset) -> String {
        unavailableReason(preset) == nil ? preset.name : "\(preset.name) (unavailable)"
    }

    /// The preset these settings still match exactly, or `nil` for custom settings.
    func matchingPreset(_ settings: ConversionDraft.Settings) -> Preset? {
        guard let id = settings.presetID, let preset = preset(id), settings.matches(preset) else { return nil }
        return preset
    }

    /// Saves the draft's format and encoding as a named preset; an existing custom preset with
    /// the same name is replaced (its ID is kept).
    @discardableResult
    func saveCustomPreset(named name: String, from settings: ConversionDraft.Settings) -> Preset? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let existing = customPresets.first { $0.name.compare(name, options: [.caseInsensitive]) == .orderedSame }
        let preset = Preset.custom(id: existing?.id ?? PresetID(rawValue: "custom-" + UUID().uuidString), name: name, from: settings)
        customPresets.removeAll { $0.id == preset.id }
        customPresets.append(preset)
        persistPresets()
        return preset
    }

    func deleteCustomPreset(_ id: PresetID) {
        customPresets.removeAll { $0.id == id }
        if preferences.defaultPresetID == id { preferences.defaultPresetID = .generalMP4 }
        persistPresets()
        applyPreferences()
    }

    private func persistPresets() {
        do {
            try presetStore.save(customPresets)
        } catch {
            jobs.addNote(RecoveryNote("Your presets could not be saved.", detail: error.localizedDescription))
        }
    }

    /// Why nothing can use FFmpeg yet, or `nil` when the tools are ready.
    var toolsBlockedReason: String? {
        switch toolState {
        case .checking: "Checking for FFmpeg…"
        case .ready: nil
        case .unavailable: Planner.toolsNeededMessage
        }
    }

    var toolsUnavailable: Bool {
        if case .unavailable = toolState { true } else { false }
    }

    // MARK: Tools

    /// "Check Again": full rediscovery, capability refresh when identity changed, and a bounded probe.
    func checkTools() async {
        await check {
            await hardwareCheck.forget()
            return await toolchain.refresh()
        }
    }

    func select(_ selection: ToolSelection?) async {
        await check { await toolchain.setExplicitSelection(selection) }
    }

    private func check(_ resolve: () async -> ToolchainSnapshot) async {
        toolState = .checking
        let snapshot = await resolve()
        let report = await FeasibilityCheck.run(snapshot: snapshot, runner: runner)
        let selection = await toolchain.configuration.explicitSelection
        let issue = await toolchain.configurationIssue
        // Same tools, not the same snapshot: a job's or new file's revalidation may refresh it meanwhile.
        guard await toolchain.snapshot?.fingerprint == snapshot.fingerprint else { return }
        feasibility = report
        explicitSelection = selection
        configurationIssue = issue
        toolState = snapshot.isReady ? .ready(snapshot) : .unavailable(snapshot)
        let tools = [("FFmpeg", snapshot.ffmpeg?.path), ("FFprobe", snapshot.ffprobe?.path)]
            .map { name, path in "\(name): \(path ?? "not found")" }.joined(separator: "\n")
        logger.record(.tools, snapshot.isReady ? "FFmpeg and FFprobe are ready" : "FFmpeg or FFprobe is unavailable",
                      details: tools, isError: !snapshot.isReady)
        await refreshHardware(snapshot)
    }

    /// Runs the hardware smoke tests for the current tools (cached per tool identity).
    private func refreshHardware(_ snapshot: ToolchainSnapshot) async {
        guard snapshot.isReady, let ffmpeg = snapshot.ffmpeg?.path, let fingerprint = snapshot.fingerprint else {
            hardware = [:]
            return
        }
        let listed = ProfileRegistry.videoEncoders.values.filter { $0.isHardware && (snapshot.capabilitySet?.listsEncoder($0.encoder.rawValue) ?? false) }
        hardware = Dictionary(uniqueKeysWithValues: listed.map { ($0.encoder, HardwareStatus.unchecked) })
        let checked = await hardwareCheck.check(ffmpegPath: ffmpeg, toolchain: fingerprint, capabilities: snapshot.capabilitySet)
        // A check for tools that were replaced meanwhile must not describe the current ones (R12).
        guard toolState.snapshot?.fingerprint == fingerprint else { return }
        hardware = checked
    }

    // MARK: Planning

    func context(for asset: MediaAsset) -> Planner.Context {
        Planner.Context(asset: asset, toolchain: toolState.snapshot?.fingerprint, capabilities: capabilities,
                               hardware: hardware, maximumTimelineInputs: preferences.maximumTimelineInputs)
    }

    /// One planning pass over a draft and everything the inspector shows from it (code review
    /// R14): the plan or its blocking issues, every finding, and the compiled edits. Views compute
    /// it once per evaluation and hand the relevant parts to their sections.
    struct DraftAnalysis {
        var outcome: Planner.Outcome
        var compiled: EditCompiler.Outcome?

        var plan: ConversionPlan? {
            if case .planned(let plan) = outcome { plan } else { nil }
        }

        /// The same findings as `Planner.validate`, from the same pass.
        var issues: [ValidationIssue] { outcome.issues }

        var compiledEdits: CompiledEdits? { compiled?.edits }
    }

    /// Display plans share one ID; a job's plan gets its own when it is queued.
    static let displayPlanID = "display"

    /// The only way views and previews ask what a draft plans and compiles to: the edited
    /// preview uses the same compiled edits as the plan (code review H20).
    /// Reuses the last pass while its inputs are unchanged: a scrub redraws the preview many
    /// times a second, and the toolbar, preview, and inspector each ask for the same draft.
    func analysis(for sourceID: String) -> DraftAnalysis? {
        guard let asset = workspace.source(sourceID)?.asset, let draft = workspace.draft(for: sourceID) else { return nil }
        let context = context(for: asset)
        let inputs = AnalysisInputs(draft: draft, asset: asset, toolchain: context.toolchain, capabilities: context.capabilities,
                                    hardware: context.hardware, maximumTimelineInputs: context.maximumTimelineInputs)
        if let cached = analyses[sourceID], cached.inputs == inputs { return cached.analysis }
        let (outcome, compiled) = Planner.analyze(draft, in: context, planID: Self.displayPlanID)
        let analysis = DraftAnalysis(outcome: outcome, compiled: compiled)
        analyses[sourceID] = (inputs, analysis)
        return analysis
    }

    /// Everything `Planner.analyze` reads. Unchanged values share storage, so comparing is cheap.
    private struct AnalysisInputs: Equatable {
        var draft: ConversionDraft
        var asset: MediaAsset
        var toolchain: ToolchainFingerprint?
        var capabilities: CapabilitySet?
        var hardware: [EncoderID: HardwareStatus]
        var maximumTimelineInputs: Int
    }

    /// The last analysis per source; one small entry per source in the list.
    @ObservationIgnored private var analyses: [String: (inputs: AnalysisInputs, analysis: DraftAnalysis)] = [:]

    // MARK: Size estimate (D37)

    private var sizeEstimates: [String: (key: SizeEstimate.Key, bytes: Int64?)] = [:]

    /// `.some(nil)` when sampling finished without an estimate.
    func sizeEstimate(_ key: SizeEstimate.Key, sourceID: String) -> Int64?? {
        guard let cached = sizeEstimates[sourceID], cached.key == key else { return nil }
        return .some(cached.bytes)
    }

    /// Samples `plan` once settings stop changing; cancelled by the view when they change again.
    /// Waits while a conversion runs: it has the CPU first (section 10).
    func estimateSize(_ plan: ConversionPlan, key: SizeEstimate.Key, sourceID: String) async {
        guard preferences.estimatesOutputSize, sizeEstimate(key, sourceID: sourceID) == nil,
              !jobs.hasActiveJob, let ffmpeg = toolState.snapshot?.ffmpeg else { return }
        guard (try? await Task.sleep(for: .milliseconds(700))) != nil else { return }
        let estimate = await SizeEstimator.estimate(plan, sourceDuration: workspace.source(sourceID)?.asset?.duration,
                                                    ffmpegPath: ffmpeg.path, runner: runner)
        if !Task.isCancelled, workspace.draft(for: sourceID) != nil { sizeEstimates[sourceID] = (key, estimate) }
    }

    // MARK: Preview (M5)

    /// Generates (or reuses) a preview file for a source. The preview service owns the whole
    /// request, accessory preparation included (code review R04). Stale results are the
    /// caller's to reject.
    func preview(_ sourceID: String, kind: PreviewService.Kind, edits: CompiledEdits? = nil,
                 arguments: @escaping @Sendable (String, AuxiliaryAssets) -> [String]?) async -> Result<URL, PreviewError> {
        guard let asset = workspace.source(sourceID)?.asset, let snapshot = toolState.snapshot,
              let fingerprint = snapshot.fingerprint, let ffmpeg = snapshot.ffmpeg else {
            return .failure(.failed("FFmpeg is needed for previews."))
        }
        // Captions, overlays, and burned-in subtitles (M9): the same rendered and staged files as
        // the export, prepared by the service in a content-named preview folder.
        var accessories: PreviewService.Accessories?
        if let timeline = edits?.timeline, !timeline.overlays.isEmpty || timeline.burnIn != nil {
            accessories = PreviewService.Accessories(timeline: timeline, captions: workspace.draft(for: sourceID)?.settings.edits.captions ?? [])
        }
        do {
            return .success(try await previews.generate(PreviewService.Request(
                kind: kind, ffmpegPath: ffmpeg.path, toolchain: fingerprint, source: asset.source,
                accessories: accessories, arguments: arguments)))
        } catch {
            return .failure(error)
        }
    }

    /// Why Convert is unavailable for the selection, or `nil` when it can start. With several
    /// videos selected, one that is ready is enough (D52); the others are listed with their reasons.
    var convertBlockedReason: String? {
        if let toolsBlockedReason { return toolsBlockedReason }
        let selected = workspace.selectedSources
        guard !selected.isEmpty else { return "Choose a video to convert." }
        if !jobs.isLoaded { return "Loading the queue…" }
        if selected.count > 1 { return convertibleCount == 0 ? "None of the selected videos can be converted yet." : nil }
        return convertBlockedReason(for: selected[0])
    }

    /// Why one video can't be converted right now, or `nil`.
    func convertBlockedReason(for source: WorkspaceStore.Source) -> String? {
        switch source.state {
        case .inspecting: return "Wait for “\(source.fileName)” to finish being inspected."
        case .failed: return "This file can't be converted."
        case .ready: return analysis(for: source.id)?.issues.first(where: \.blocksExport)?.message
        }
    }

    /// How many of the selected videos are ready to convert.
    var convertibleCount: Int { workspace.selectedSources.count { convertBlockedReason(for: $0) == nil } }

    var canConvert: Bool { convertBlockedReason == nil }

    /// A new job starts right away only when nothing runs or waits and the queue isn't paused.
    var startsImmediately: Bool { jobs.hasFreeSlot && jobs.queued.isEmpty && !jobs.paused }

    /// "Convert" starts right away; "Add to Queue" waits behind other work or a paused queue.
    var primaryActionTitle: String {
        guard workspace.selectedSources.count > 1 else { return startsImmediately ? "Convert" : "Add to Queue" }
        let videos = "\(convertibleCount) \(convertibleCount == 1 ? "Video" : "Videos")"
        return startsImmediately ? "Convert \(videos)" : "Add \(videos) to Queue"
    }

    /// Tooltip for the toolbar and preview Convert buttons.
    var primaryActionHelp: String {
        if let convertBlockedReason { return convertBlockedReason }
        if workspace.selectedSources.count > 1 { return "Convert every selected video that is ready, each with its own settings" }
        return startsImmediately ? "Convert the selected video" : "Add the selected video to the queue with its current settings"
    }

    /// The components the current FFmpeg lists, when known.
    var capabilities: CapabilitySet? { toolState.snapshot?.capabilitySet }

    /// Freezes each selected draft that is ready into an immutable job. Later draft edits never
    /// change it. Returns how many were added.
    @discardableResult
    func convertSelection() -> Int {
        guard canConvert else { return 0 }
        let added = workspace.selectedSources.compactMap { source -> QueueJob? in
            // The frozen plan gets its own ID here, at enqueue (display plans share one).
            guard let asset = source.asset, let draft = workspace.draft(for: source.id),
                  case .planned(let plan) = Planner.plan(draft, in: context(for: asset), planID: UUID().uuidString) else { return nil }
            workspace.markConverted(source.id)
            return QueueJob(plan: plan, asset: asset, settings: draft.settings, sourceBookmark: QueueJob.bookmark(source.url))
        }
        let startsNow = startsImmediately
        jobs.enqueue(added)
        if startsNow, workspace.selection != nil, let job = added.first { workspace.selection = .job(job.id) }
        return added.count
    }

    // MARK: Queue recovery (M6)

    /// Relinks a job to a moved or replaced source. The file is inspected again; only the same
    /// media (tracks, timing, geometry) is accepted, and the job is planned again for it.
    func relink(_ jobID: String, to url: URL) async {
        guard let job = jobs.job(jobID) else { return }
        let inspected: MediaAsset
        do {
            inspected = try await inspectPicked(url, assetID: job.asset.id, needed: "the video", failure: "could not be inspected")
        } catch {
            jobs.setMessage(error.message, for: jobID)
            return
        }
        guard job.asset.hasSameMedia(as: inspected) else {
            jobs.setMessage("“\(url.lastPathComponent)” is not the same video that was queued (its tracks or length differ). Add it as a new video to convert it.", for: jobID)
            return
        }
        replan(job, asset: inspected, relinkedSource: url)
    }

    /// Plans a job again from its saved settings for the current tools (after FFmpeg changed).
    func replanForCurrentTools(_ jobID: String) {
        guard let job = jobs.job(jobID) else { return }
        replan(job, asset: job.asset)
    }

    private func replan(_ job: QueueJob, asset: MediaAsset, relinkedSource: URL? = nil) {
        guard let plan = plan(job.settings, asset: asset, for: job.id, otherwise: "This conversion can't be planned again.") else { return }
        jobs.setMessage(nil, for: job.id)
        Task { await jobs.queue.replace(job.id, plan: plan, asset: asset, relinkedSource: relinkedSource) }
    }

    /// A new frozen plan for a job's settings, or `nil` with the first blocking reason shown on the job.
    private func plan(_ settings: ConversionDraft.Settings, asset: MediaAsset, for jobID: String, otherwise: String) -> ConversionPlan? {
        let draft = ConversionDraft(sourceAssetID: asset.id, settings: settings)
        switch Planner.plan(draft, in: context(for: asset), planID: UUID().uuidString) {
        case .planned(let plan):
            return plan
        case .blocked(let issues):
            jobs.setMessage(issues.first(where: \.blocksExport)?.message ?? otherwise, for: jobID)
            return nil
        }
    }

    /// Shows a rejection on the job, or clears its message.
    private func show(_ adoption: ConversionQueue.Adoption, for jobID: String) {
        if case .rejected(let reason) = adoption { jobs.setMessage(reason, for: jobID) } else { jobs.setMessage(nil, for: jobID) }
    }

    struct PickedFileProblem: Error {
        var message: String
    }

    /// Inspects a file the person picked with FFprobe. The problem is a sentence naming the
    /// file: "FFprobe is needed to inspect `needed`." or "“name” `failure`: why."
    func inspectPicked(_ url: URL, assetID: String = UUID().uuidString, needed: String,
                       failure: String) async throws(PickedFileProblem) -> MediaAsset {
        guard let ffprobe = toolState.snapshot?.ffprobe else { throw PickedFileProblem(message: "FFprobe is needed to inspect \(needed).") }
        do {
            return try await MediaInspector(runner: runner).inspect(path: url.standardizedFileURL.path(percentEncoded: false),
                                                                   ffprobePath: ffprobe.path, assetID: assetID)
        } catch {
            throw PickedFileProblem(message: "“\(url.lastPathComponent)” \(failure): \(error.summary)")
        }
    }

    /// Checks a file that was published before the app stopped, and keeps it if it passes.
    func adopt(_ jobID: String) async {
        guard let ffmpeg = toolState.snapshot?.ffmpeg?.path, let ffprobe = toolState.snapshot?.ffprobe?.path else {
            jobs.setMessage("FFmpeg and FFprobe are needed to check the file.", for: jobID)
            return
        }
        let runner = runner
        let result = await jobs.queue.adopt(jobID) { path, expected throws(CancellationError) in
            try await OutputCheck.problems(path: path, expected: expected, assetID: "adopt", ffmpegPath: ffmpeg, ffprobePath: ffprobe, runner: runner)
        }
        show(result, for: jobID)
    }

    // MARK: Subtitles and overlays (M9)

    /// Fonts an external ASS file asks for that are not installed, per file identity (a changed or
    /// replaced file is inspected again). Filled off the main actor; views only read it.
    private(set) var missingSubtitleFonts: [SourceIdentity: [String]] = [:]

    /// Inspects the file once per identity (bounded read, off the main actor; code review R06).
    func inspectSubtitleFonts(_ source: SourceIdentity) async {
        guard missingSubtitleFonts[source] == nil else { return }
        guard let missing = await SubtitleFonts.missing(inASSFile: source), !Task.isCancelled else { return }
        if missingSubtitleFonts.count >= 32 { missingSubtitleFonts.removeAll() } // Bounded.
        missingSubtitleFonts[source] = missing
    }

    // MARK: Inspector text

    /// "H.264 (Apple hardware)" plus why it can't be chosen right now, if so.
    func videoEncoderLabel(_ encoder: EncoderID) -> (text: String, enabled: Bool) {
        guard let profile = ProfileRegistry.videoEncoders[encoder] else { return (encoder.rawValue, false) }
        if !(capabilities?.listsEncoder(encoder.rawValue) ?? true) { return ("\(profile.displayName) (not in this FFmpeg)", false) }
        guard profile.isHardware else { return (profile.displayName, true) }
        switch hardware[encoder] ?? .unchecked {
        case .usable: return (profile.displayName, true)
        case .unchecked: return ("\(profile.displayName) (checking…)", false)
        case .unusable: return ("\(profile.displayName) (unavailable on this \(PlatformText.computer))", false)
        }
    }

    /// The Output Size row's value (D37).
    func estimateText(_ key: SizeEstimate.Key?, sourceID: String) -> String {
        guard preferences.estimatesOutputSize else { return "Enable in Settings" }
        guard let key else { return "—" }
        switch sizeEstimate(key, sourceID: sourceID) {
        case .some(.some(let bytes)): return "About " + Format.bytes(bytes)
        case .some(.none): return "Unknown"
        case .none: return jobs.hasActiveJob ? "Estimated after conversions finish" : "Estimating…"
        }
    }

    // MARK: Quitting

    struct QuitQuestion {
        var title: String
        var message: String
        var keep: String
        var quit: String
        /// Keeping returns to the workspace, where the unconverted edits are.
        var opensWorkspaceWhenKept: Bool
    }

    /// What to ask before quitting, or `nil` when nothing would be lost.
    var quitQuestion: QuitQuestion? {
        // Verification launches quit without the question about edits.
        let edited = options.supportDirectory == nil ? workspace.unconvertedCount : 0
        let editsNote = "\(edited == 1 ? "One video has" : "\(edited) videos have") edits you haven't converted. Quitting discards them."
        if let active = jobs.active {
            let others = jobs.running.count - 1
            return QuitQuestion(
                title: others > 0 ? "“\(active.plan.outputFileName)” and \(others) more \(others == 1 ? "conversion are" : "conversions are") still running."
                                  : "“\(active.plan.outputFileName)” is still converting.",
                message: "If you quit now, conversions in progress stop and their unfinished files are removed. Your original videos are not affected."
                    + (jobs.queued.isEmpty ? "" : " Waiting conversions are kept for next time.")
                    + (edited == 0 ? "" : " " + editsNote),
                keep: "Keep Converting", quit: others > 0 ? "Cancel Conversions and Quit" : "Cancel Conversion and Quit",
                opensWorkspaceWhenKept: false)
        }
        guard edited > 0 else { return nil }
        return QuitQuestion(title: "Quit without converting your edits?", message: editsNote, keep: "Keep Editing", quit: "Quit",
                            opensWorkspaceWhenKept: true)
    }

    // MARK: Advanced encoding (M7)

    /// "Retry Smaller": a new attempt with a lower bitrate scaled from the measured overshoot.
    func retrySmaller(_ jobID: String) {
        guard let job = jobs.job(jobID), case .failed(let failure) = job.state, let held = failure.held,
              let video = job.plan.video, let budget = video.budget, let profile = ProfileRegistry.videoEncoders[video.encoder] else { return }
        guard let smaller = TargetSizeBudget.recalculated(budget, actualBytes: held.bytes, videoRange: profile.bitrateRange),
              let plan = job.plan.retargeted(smaller, planID: UUID().uuidString) else {
            jobs.setMessage("A smaller bitrate isn't practical for this length. Choose a larger target size or trim the video.", for: jobID)
            return
        }
        jobs.setMessage(nil, for: jobID)
        Task { await jobs.queue.replace(jobID, plan: plan, asset: job.asset) }
    }

    /// "Save Larger File": publishes the held result under the usual no-replace rules.
    func saveHeld(_ jobID: String) async {
        show(await jobs.queue.publishHeld(jobID), for: jobID)
    }

    /// The explicit software retry after a hardware encode failed: a new job with the software
    /// equivalent at the same bitrate. Never automatic (section 8.2).
    func retryWithSoftware(_ jobID: String) {
        guard let job = jobs.job(jobID), let fallback = FormatChanges.softwareFallback(job.settings) else { return }
        guard let plan = plan(fallback.settings, asset: job.asset, for: jobID,
                              otherwise: "The software encoder can't be used for this video.") else { return }
        let retry = QueueJob(plan: plan, asset: job.asset, settings: fallback.settings, sourceBookmark: job.sourceBookmark)
        jobs.enqueue(retry)
        workspace.selection = .job(retry.id)
    }

    /// "Change Settings": the job's source as a draft with the job's settings (a new draft;
    /// the job itself never changes).
    func editAsNewDraft(_ jobID: String) {
        guard let job = jobs.job(jobID) else { return }
        workspace.open(URL(filePath: job.plan.source.path), settings: job.settings)
    }
}
