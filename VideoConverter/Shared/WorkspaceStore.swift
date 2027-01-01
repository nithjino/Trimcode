import ConversionCore
import ConversionRuntime
import Foundation
import Observation

/// Sources the person added, their inspection state, and one editable draft per inspected
/// source (specification sections 4.1, 7.4). Removing a source never touches its file.
@MainActor @Observable
final class WorkspaceStore {
    struct Source: Identifiable {
        enum State {
            case inspecting
            case ready(MediaAsset)
            case failed(String)
        }

        let id: String
        let url: URL
        var state: State
        /// The edits the draft started with or was last converted with: nothing newer is lost by quitting.
        var convertedEdits: EditRecipe?

        var fileName: String { url.lastPathComponent }
        var asset: MediaAsset? {
            if case .ready(let asset) = state { asset } else { nil }
        }
    }

    enum Selection: Hashable {
        case source(String)
        case job(String)
        /// Findings from startup recovery.
        case recovery
    }

    private(set) var sources: [Source] = []
    private(set) var drafts: [String: ConversionDraft] = [:]
    /// Sidebar selection; ⌘-click and ⇧-click select several rows.
    var selectedItems: Set<Selection> = []
    /// The one selected row the detail and inspector show; `nil` when none or several are selected.
    var selection: Selection? {
        get { selectedItems.count == 1 ? selectedItems.first : nil }
        set { selectedItems = newValue.map { [$0] } ?? [] }
    }
    var isImporting = false
    /// Default destination for new drafts; `nil` means "next to the source".
    var defaultDestination: String?
    /// Preset for new drafts (Settings › General).
    var defaultPreset: Preset = PresetRegistry.generalMP4
    /// Settings to use for a source's first draft instead of the defaults ("Change Settings" on a job).
    @ObservationIgnored private var pendingSettings: [String: ConversionDraft.Settings] = [:]

    /// Inspects one file with the resolved FFprobe. Cancelling the calling task must stop it.
    typealias Probe = @Sendable (_ path: String, _ ffprobePath: String, _ assetID: String) async -> Result<MediaAsset, InspectionError>

    private let toolchain: ToolchainService
    private let probe: Probe
    /// At most two concurrent probes (specification section 10).
    private let probes = AsyncLimiter(limit: 2)
    /// One inspection per source; removing the source cancels it (code review R05).
    @ObservationIgnored private(set) var imports: [String: Task<Void, Never>] = [:]

    /// - Parameter probe: tests substitute a scripted inspection; the app uses `MediaInspector`.
    init(runner: ProcessRunner, toolchain: ToolchainService, probe: Probe? = nil) {
        self.toolchain = toolchain
        self.probe = probe ?? Self.inspector(runner)
    }

    var selectedSource: Source? {
        guard case .source(let id)? = selection else { return nil }
        return sources.first { $0.id == id }
    }

    /// Every selected source, in sidebar order (D52).
    var selectedSources: [Source] { sources.filter { selectedItems.contains(.source($0.id)) } }

    func source(_ id: String) -> Source? { sources.first { $0.id == id } }

    private func source(at url: URL) -> Source? {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return sources.first { $0.url.path(percentEncoded: false) == path }
    }

    // MARK: Import

    /// Adds local files, inspects them, and selects the first. A file already in the list is
    /// selected instead, and inspected again if it failed before. Inspection explains anything
    /// that cannot be used.
    func add(_ urls: [URL]) {
        var first: String?
        for url in urls.lazy.filter(\.isFileURL).map(\.standardizedFileURL) {
            if let existing = source(at: url) {
                first = first ?? existing.id
                if case .failed = existing.state {
                    update(existing.id) { $0.state = .inspecting }
                    startInspection(existing)
                }
                continue
            }
            let source = Source(id: UUID().uuidString, url: url, state: .inspecting)
            sources.append(source)
            logger?.record(.workspace, "Added \(source.fileName)", details: url.path(percentEncoded: false))
            first = first ?? source.id
            startInspection(source)
        }
        if let first { selection = .source(first) }
    }

    private func startInspection(_ source: Source) {
        imports[source.id] = Task {
            await inspect(id: source.id, path: source.url.path(percentEncoded: false))
            // Canceled means removed: a restored source may already have a new inspection here.
            if !Task.isCancelled { imports[source.id] = nil }
        }
    }

    /// Selects the source at `url` (adding it if needed). A newly added source's draft starts
    /// from `settings`; an existing draft is replaced by them as one undoable edit.
    func open(_ url: URL, settings: ConversionDraft.Settings?) {
        if let settings {
            if let existing = source(at: url), drafts[existing.id] != nil {
                editDraft(existing.id, undoName: "Settings from Conversion") { $0 = settings }
            } else {
                pendingSettings[url.standardizedFileURL.path(percentEncoded: false)] = settings
            }
        }
        add([url])
    }

    /// Removes the source and everything kept for it; ⌘Z puts it back with its edits (D60). A
    /// queued or running inspection is canceled (its FFprobe is stopped) and can no longer
    /// install a draft.
    func remove(_ id: String) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        let source = sources.remove(at: index)
        logger?.record(.workspace, "Removed \(source.fileName) from the list")
        imports.removeValue(forKey: id)?.cancel()
        pendingSettings.removeValue(forKey: source.url.path(percentEncoded: false))
        let draft = drafts.removeValue(forKey: id)
        formatChangeNotes.removeValue(forKey: id)
        sourceRemoved?(id)
        if selectedItems.remove(.source(id)) != nil, selectedItems.isEmpty { selection = sources.first.map { .source($0.id) } }
        lastUndo = nil
        undoManager?.registerUndo(withTarget: self) { store in
            MainActor.assumeIsolated { store.putBack(source, draft: draft, at: index) }
        }
        undoManager?.setActionName("Remove from List")
    }

    /// Undoes `remove`. Keeps the ID, so earlier edits can still be undone too.
    private func putBack(_ source: Source, draft: ConversionDraft?, at index: Int) {
        // Added again meanwhile: that row gets the edits back.
        guard self.source(at: source.url) == nil else { return open(source.url, settings: draft?.settings) }
        sources.insert(source, at: min(index, sources.count))
        drafts[source.id] = draft
        selection = .source(source.id)
        if case .inspecting = source.state { startInspection(source) } // Its inspection was canceled.
        undoManager?.registerUndo(withTarget: self) { store in
            MainActor.assumeIsolated { store.remove(source.id) }
        }
        undoManager?.setActionName("Remove from List")
    }

    /// Videos whose current edits are in no conversion; drafts live in memory only, so quitting loses them.
    var unconvertedCount: Int {
        sources.count { source in
            guard let edits = drafts[source.id]?.settings.edits else { return false }
            return !edits.isEmpty && edits != source.convertedEdits
        }
    }

    /// The draft's edits are now saved in a queued conversion.
    func markConverted(_ id: String) {
        update(id) { $0.convertedEdits = drafts[id]?.settings.edits }
    }

    /// The real inspection: FFprobe through the app's runner (stopped when the task is canceled).
    private static func inspector(_ runner: ProcessRunner) -> Probe {
        { path, ffprobePath, assetID in
            do throws(InspectionError) {
                return .success(try await MediaInspector(runner: runner).inspect(path: path, ffprobePath: ffprobePath, assetID: assetID))
            } catch {
                return .failure(error)
            }
        }
    }

    private func inspect(id: String, path: String) async {
        let snapshot = await toolchain.validatedSnapshot()
        guard !Task.isCancelled, source(id) != nil else { return }
        guard let ffprobe = snapshot.ffprobe else {
            pendingSettings.removeValue(forKey: path)
            update(id) { $0.state = .failed("FFprobe is needed to inspect videos. Set up FFmpeg, then add the video again.") }
            return
        }
        // A removed source waiting for a permit leaves the line without ever probing.
        guard await probes.acquire() else { return }
        let result = await probe(path, ffprobe.path, id)
        await probes.release()
        // Only the live request for a source that is still there may install its result.
        guard !Task.isCancelled, source(id) != nil else { return }
        switch result {
        case .success(let asset):
            logger?.record(.workspace, "Inspected \((path as NSString).lastPathComponent)", details: Self.describe(asset))
            update(id) { $0.state = .ready(asset) }
            if drafts[id] == nil {
                if let settings = pendingSettings.removeValue(forKey: path) {
                    drafts[id] = ConversionDraft(sourceAssetID: asset.id, settings: settings)
                } else {
                    drafts[id] = ConversionDraft.make(for: asset, preset: defaultPreset, outputDirectory: defaultDestination)
                }
                markConverted(id)
            }
        case .failure(let error):
            logger?.record(.workspace, "Could not inspect \((path as NSString).lastPathComponent): \(error.summary)", details: path, isError: true)
            pendingSettings.removeValue(forKey: path)
            update(id) { $0.state = .failed(error.summary) }
        }
    }

    /// What inspection found, for the log: the container, then one line per track.
    private static func describe(_ asset: MediaAsset) -> String {
        var lines = ["Container: \(asset.container.formatNames.joined(separator: ", ")), duration \(asset.duration.map { String(describing: $0) } ?? "unknown")"]
        for stream in asset.streams {
            var line = "Track \(stream.index): \(stream.kind) \(stream.codecName ?? "unknown codec")"
            if let video = stream.video {
                line += ", \(video.width)×\(video.height), \(video.pixelFormat ?? "unknown pixels"), frame timing \(video.frameTiming)"
            }
            if let audio = stream.audio { line += ", \(audio.channels.map { "\($0) channels" } ?? "unknown channels")" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private func update(_ id: String, _ change: (inout Source) -> Void) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return } // Removed meanwhile.
        change(&sources[index])
    }

    // MARK: Drafts

    func draft(for sourceID: String) -> ConversionDraft? { drafts[sourceID] }

    /// The activity log (Window › Show Logs); tests leave it unset.
    @ObservationIgnored var logger: LogSink?
    @ObservationIgnored var sourceRemoved: ((String) -> Void)?

    /// The window's undo manager (set by the workspace view). Draft edits register here so
    /// ⌘Z / ⇧⌘Z undo and redo them (specification section 4.4); publication is never undoable.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var lastUndo: (sourceID: String, key: String, time: ContinuousClock.Instant)?

    /// Every edit goes through `ConversionDraft.edit`, which bumps the revision.
    ///
    /// - `undoName`: the Edit menu's "Undo <name>"; `nil` edits are not registered (text
    ///   fields keep their own typing undo).
    /// - `coalescing`: edits with the same key within a second form one undo step, so a slider
    ///   or crop drag undoes in one go.
    func editDraft(_ sourceID: String, undoName: String? = nil, coalescing key: String? = nil,
                   _ change: (inout ConversionDraft.Settings) -> Void) {
        guard let before = drafts[sourceID]?.settings else { return }
        drafts[sourceID]?.edit(change)
        guard let undoName, let after = drafts[sourceID]?.settings, after != before, let undoManager else { return }
        let now = ContinuousClock.now
        if let key, !undoManager.isUndoing, !undoManager.isRedoing, let last = lastUndo,
           last.sourceID == sourceID, last.key == key, now - last.time < .seconds(1) {
            lastUndo?.time = now // Same gesture: the registered step already restores the state before it.
            return
        }
        lastUndo = key.map { (sourceID, $0, now) }
        undoManager.registerUndo(withTarget: self) { store in
            MainActor.assumeIsolated { store.restore(sourceID, before, undoName: undoName) }
        }
        undoManager.setActionName(undoName)
    }

    /// Undo/redo: restoring is itself an edit, so its inverse is registered for redo.
    private func restore(_ sourceID: String, _ settings: ConversionDraft.Settings, undoName: String) {
        lastUndo = nil
        formatChangeNotes[sourceID] = nil // They described the change being undone.
        editDraft(sourceID, undoName: undoName) { $0 = settings }
    }

    /// Automatic adjustments made by the latest format change, shown in the inspector.
    private(set) var formatChangeNotes: [String: [String]] = [:]

    func applyPreset(_ sourceID: String, _ preset: Preset) {
        var notes: [String] = []
        editDraft(sourceID, undoName: "Preset") {
            $0 = FormatChanges.apply(preset, to: $0)
            notes = FormatChanges.burnInUnsupportedSubtitles(&$0)
        }
        formatChangeNotes[sourceID] = notes
    }

    func changeContainer(_ sourceID: String, to container: ContainerID, capabilities: CapabilitySet?) {
        var notes: [String] = []
        editDraft(sourceID, undoName: "Format") { settings in
            let result = FormatChanges.changeContainer(settings, to: container, capabilities: capabilities)
            settings = result.settings
            notes = result.changes
        }
        formatChangeNotes[sourceID] = notes
    }

    func changeVideoEncoder(_ sourceID: String, to encoder: EncoderID) {
        var notes: [String] = []
        editDraft(sourceID, undoName: "Video Codec") { settings in
            let result = FormatChanges.changeVideoEncoder(settings, to: encoder)
            settings = result.settings
            notes = result.changes
        }
        formatChangeNotes[sourceID] = notes
    }

    func changeAudioEncoder(_ sourceID: String, to encoder: EncoderID) {
        editDraft(sourceID, undoName: "Audio Codec") { $0 = FormatChanges.changeAudioEncoder($0, to: encoder).settings }
        formatChangeNotes[sourceID] = []
    }

    /// A different video track has its own geometry, so crop and resize no longer apply.
    func selectVideoStream(_ sourceID: String, _ index: Int?) {
        editDraft(sourceID, undoName: "Video Track") { settings in
            guard settings.videoStreamIndex != index else { return }
            settings.videoStreamIndex = index
            settings.edits.crop = nil
            settings.edits.resize = .original
        }
    }

    // MARK: Edits (M5)

    func setTrim(_ sourceID: String, _ trim: TimeRange?, coalescing: Bool = false) {
        editDraft(sourceID, undoName: "Trim", coalescing: coalescing ? "trim" : nil) { $0.edits.trim = trim }
    }

    func setCrop(_ sourceID: String, _ crop: CropRect?, coalescing: Bool = false) {
        editDraft(sourceID, undoName: "Crop", coalescing: coalescing ? "crop" : nil) { $0.edits.crop = crop }
    }

    func rotate(_ sourceID: String, clockwise: Bool) {
        editDraft(sourceID, undoName: clockwise ? "Rotate Right" : "Rotate Left") {
            $0.edits.rotation = clockwise ? $0.edits.rotation.turnedRight : $0.edits.rotation.turnedLeft
        }
    }

    func flip(_ sourceID: String, horizontal: Bool) {
        editDraft(sourceID, undoName: horizontal ? "Flip Horizontal" : "Flip Vertical") {
            if horizontal { $0.edits.flipHorizontal.toggle() } else { $0.edits.flipVertical.toggle() }
        }
    }

    func setResize(_ sourceID: String, _ resize: ResizeChoice) {
        editDraft(sourceID, undoName: "Resize") { $0.edits.resize = resize }
    }

    func setFrameRate(_ sourceID: String, _ frameRate: FrameRateChoice) {
        editDraft(sourceID, undoName: "Frame Rate") { $0.edits.frameRate = frameRate }
    }

    // MARK: Timeline and effects (M8)

    /// Any edit with an Edit-menu name (one undo step; `coalescing` merges a gesture).
    func setEdits(_ sourceID: String, undoName: String, coalescing: String? = nil, _ change: (inout EditRecipe) -> Void) {
        editDraft(sourceID, undoName: undoName, coalescing: coalescing) { change(&$0.edits) }
    }

    /// Adds a segment after the existing ones (a copy of the last, to be adjusted). The first
    /// addition turns the trim (or the whole video) into segment 1.
    func addSegment(_ sourceID: String, duration: MediaTime) {
        setEdits(sourceID, undoName: "Add Segment") { edits in
            var list = edits.segments
            if list.isEmpty { list = [edits.trim ?? TimeRange(start: .zero, end: duration)].compactMap { $0 } }
            if let last = list.last { list.append(last) }
            edits.segments = list
            edits.trim = nil
        }
    }

    func updateSegment(_ sourceID: String, at index: Int, _ range: TimeRange) {
        setEdits(sourceID, undoName: "Segment \(index + 1)") { edits in
            guard edits.segments.indices.contains(index) else { return }
            edits.segments[index] = range
        }
    }

    func moveSegment(_ sourceID: String, at index: Int, by offset: Int) {
        setEdits(sourceID, undoName: "Move Segment") { edits in
            let target = index + offset
            guard edits.segments.indices.contains(index), edits.segments.indices.contains(target) else { return }
            edits.segments.swapAt(index, target)
        }
    }

    /// Removing down to one segment makes it the trim again (or nothing, if it is the whole video).
    func removeSegment(_ sourceID: String, at index: Int, duration: MediaTime?) {
        setEdits(sourceID, undoName: "Remove Segment") { edits in
            guard edits.segments.indices.contains(index) else { return }
            edits.segments.remove(at: index)
            if edits.segments.count == 1 {
                let only = edits.segments[0]
                edits.segments = []
                edits.trim = only.start == .zero && duration == only.end ? nil : only
            }
        }
    }

    /// Keeps only these ranges of the source (suggested cuts, D54): one is a trim, several are segments.
    func keepParts(_ sourceID: String, _ ranges: [TimeRange], duration: MediaTime) {
        guard let first = ranges.first else { return }
        setEdits(sourceID, undoName: "Apply Suggested Cuts") { edits in
            edits.segments = ranges.count > 1 ? ranges : []
            edits.trim = ranges.count > 1 || (first.start == .zero && first.end == duration) ? nil : first
        }
    }

    /// The selected sources to join (D34): the first in file-name order (dashcam names are
    /// timestamps) and the others as its joined videos, or `nil` unless every selected source is
    /// an inspected video with a known length.
    var selectedJoin: (first: String, clips: [JoinedClip])? {
        let sources = selectedItems.compactMap { item in if case .source(let id) = item { source(id) } else { nil } }
            .sorted { ($0.fileName as NSString).localizedStandardCompare($1.fileName) == .orderedAscending }
        guard sources.count >= 2, let first = sources.first, first.asset != nil else { return nil }
        let clips = sources.dropFirst().compactMap { $0.asset.flatMap(JoinedClip.init) }
        return clips.count == sources.count - 1 ? (first.id, clips) : nil
    }

    /// Joins the selected videos into the first one's draft and selects it (one undo step).
    func joinSelected() {
        guard let join = selectedJoin else { return }
        setEdits(join.first, undoName: "Join Videos") { $0.joinedClips += join.clips }
        selection = .source(join.first)
    }

    // MARK: Copy and paste settings (D52)

    private(set) var copiedSettings: FormatChanges.CopiedSettings?

    func copySettings(_ sourceID: String) {
        guard let asset = source(sourceID)?.asset, let draft = drafts[sourceID] else { return }
        copiedSettings = FormatChanges.CopiedSettings(settings: draft.settings, asset: asset)
    }

    /// Pastes onto every given source; made in one event, so ⌘Z undoes them together.
    func pasteSettings(onto sourceIDs: [String]) {
        guard let copiedSettings else { return }
        for id in sourceIDs {
            guard let asset = source(id)?.asset else { continue }
            var notes: [String] = []
            editDraft(id, undoName: "Paste Settings") {
                $0 = FormatChanges.paste(copiedSettings, onto: $0, asset: asset)
                notes = FormatChanges.burnInUnsupportedSubtitles(&$0)
            }
            formatChangeNotes[id] = notes
        }
    }

    func resetEdits(_ sourceID: String) {
        editDraft(sourceID, undoName: "Reset Edits") { $0.edits = .none }
    }
}

/// Minimal async semaphore for bounding concurrent work. Waiting is cancellation-aware: a
/// canceled waiter leaves the line without a permit (code review R05). Each successful
/// `acquire()` must be matched by exactly one `release()`.
actor AsyncLimiter {
    private let limit: Int
    private var running = 0
    private var waiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    /// Waiter IDs in arrival order; `head` skips served or canceled ones without shifting.
    private var order: [UInt64] = []
    private var head = 0
    private var nextID: UInt64 = 0

    init(limit: Int) { self.limit = limit }

    /// `true` when a permit was acquired; `false` when the task was canceled first.
    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if running < limit {
            running += 1
            return true
        }
        let id = nextID
        nextID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters[id] = continuation
                order.append(id)
            }
        } onCancel: {
            Task { await self.leave(id) }
        }
    }

    /// Hands the permit to the longest-waiting live waiter, or returns it.
    func release() {
        while head < order.count {
            let id = order[head]
            head += 1
            if let waiter = waiters.removeValue(forKey: id) {
                compact()
                waiter.resume(returning: true)
                return
            }
        }
        compact()
        running -= 1
    }

    var waiting: Int { waiters.count }

    private func leave(_ id: UInt64) {
        waiters.removeValue(forKey: id)?.resume(returning: false)
    }

    private func compact() {
        if head == order.count {
            order.removeAll(keepingCapacity: true)
            head = 0
        } else if head > 64, head * 2 > order.count {
            order.removeFirst(head)
            head = 0
        }
    }
}
