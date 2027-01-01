import ConversionCore
import ConversionRuntime
import Foundation
import Observation

/// Preview state for the selected source (specification section 10). "Source" and "Edited" are
/// explicit modes: source playback never stands in for the edited result.
///
/// - Edited stills are generated from the same compiled timeline and filters as the export,
///   debounced while scrubbing, and applied only if the request still matches the current
///   source, draft revision, time, and tools (stale completions are dropped).
/// - Motion samples are made only on request (never while dragging), start at the current
///   edited time, and report their origin so times read on the edited timeline.
/// - When AVPlayer cannot play the source, Source mode shows FFmpeg stills instead.
@MainActor @Observable
final class PreviewModel {
    enum Mode: String, CaseIterable, Identifiable {
        case source = "Source"
        case edited = "Edited"
        var id: String { rawValue }
    }

    enum Playability: Equatable {
        case checking, playable, unplayable
    }

    enum StillState: Equatable {
        case idle, preparing, ready, failed(String)
    }

    /// What a still shows; a completion is applied only if its key is still current. It names
    /// exactly what the still depends on (code review R13): a source still depends on the time,
    /// the selected video track, and the tools, not on unrelated draft edits (revision 0); an
    /// edited still depends on the whole draft revision.
    struct StillKey: Hashable {
        enum Content: Hashable {
            case edited(MediaTime)
            case source(MediaTime)

            var isEdited: Bool {
                if case .edited = self { true } else { false }
            }
        }
        var content: Content
        var draftRevision: Int
        /// Switching tracks at the same time must show the other track's frame.
        var videoStreamIndex: Int?
        var toolchain: ToolchainFingerprint?
    }

    struct Sample {
        var url: URL
        /// Edited time of the sample's first frame.
        var window: TimeRange
        var player: PreviewPlayer
    }

    let sourceID: String
    let sourceURL: URL
    var mode: Mode = .source
    private var jumpingToEdited = false
    var cropEditing = false
    private(set) var playability: Playability = .checking
    private(set) var player: PreviewPlayer?
    /// Scrub position for FFmpeg source stills (when AVPlayer can't play) and crop editing.
    var sourceTime: MediaTime = .zero
    /// Position on the edited (output) timeline.
    var editedTime: MediaTime = .zero
    private var sourceStill: (key: StillKey, image: StillImage)?
    private var editedStill: (key: StillKey, image: StillImage)?
    private var stillState: StillState = .idle
    private var stillStateKey: StillKey?
    private(set) var sample: Sample?
    private(set) var sampleState: StillState = .idle
    @ObservationIgnored private var sampleTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSourceSeek: (id: UUID, time: MediaTime)?

    init(sourceID: String, sourceURL: URL) {
        self.sourceID = sourceID
        self.sourceURL = sourceURL
    }

    // MARK: Source playback

    var canEditTrim: Bool { mode == .source }
    var trimPlayhead: MediaTime? { canEditTrim ? currentSourceTime : nil }

    func loadPlayer() async {
        if let playable = await PreviewPlayer.source(sourceURL) {
            player = playable
            if sourceTime != .zero { seekSource(to: sourceTime) }
            playability = .playable
        } else {
            playability = .unplayable
        }
    }

    /// The source time under the playhead in the current mode, for "Set Start/End".
    func playheadSourceTime(edits: CompiledEdits?) -> MediaTime? {
        if cropEditing || mode == .source { return currentSourceTime }
        return edits.flatMap { PreviewArguments.sourceTime(forEdited: currentEditedTime, edits: $0) }
    }

    func playheadEditedTime(edits: CompiledEdits?, observingPlayback: Bool = false) -> MediaTime? {
        guard let edits else { return nil }
        let playbackTime = if observingPlayback, let observedPlayback, observedPlayback.player === playheadPlayer {
            Optional(observedPlayback.time)
        } else {
            nil as MediaTime?
        }
        let time = if mode == .source || cropEditing {
            (playbackTime ?? currentSourceTime).map { PreviewArguments.editedTime(forSource: $0, edits: edits) }
        } else if let sample, let playbackTime, let time = sample.window.start.adding(playbackTime) {
            Optional(min(time, sample.window.end))
        } else {
            Optional(currentEditedTime)
        }
        return time.flatMap { PreviewArguments.isWithinOutput($0, edits: edits) ? $0 : nil }
    }

    func carryPlayhead(from old: Mode, edits: CompiledEdits?, video: VideoProperties?) {
        if old == .source, jumpingToEdited {
            jumpingToEdited = false
            return
        }
        guard let edits else { return }
        switch old {
        case .source:
            guard let time = currentSourceTime else { return }
            let mapped = PreviewArguments.editedTime(forSource: time, edits: edits)
            if playability != .playable, mapped != edits.duration {
                editedTime = mapped
            } else {
                let step = Self.editedFrameStep(edits: edits, video: video)
                editedTime = PreviewArguments.editedTime(forSource: time, edits: edits, snappingTo: step)
            }
        case .edited:
            if let time = PreviewArguments.sourceTime(forEdited: currentEditedTime, edits: edits) {
                seekSource(to: time)
            }
        }
    }

    func showEdited(at time: MediaTime) {
        closeSample()
        cropEditing = false
        editedTime = time
        if mode != .edited {
            jumpingToEdited = true
            mode = .edited
        }
    }

    static func editedFrameStep(edits: CompiledEdits?, video: VideoProperties?) -> MediaTime {
        if case .frameRate(let rate) = edits?.frameRateFilter,
           let frame = MediaTime(value: rate.denominator, timescale: rate.numerator) { return frame }
        let sourceStep = MediaTime.stepFor(video).step
        guard let speed = edits?.timeline?.speed, let inverse = Rational(speed.denominator, speed.numerator) else { return sourceStep }
        return sourceStep.multiplied(by: inverse) ?? sourceStep
    }

    private var currentSourceTime: MediaTime? {
        if cropEditing || playability != .playable { return sourceTime }
        return pendingSourceSeek?.time ?? player?.playbackTime
    }

    var playheadPlayer: PreviewPlayer? {
        if cropEditing { return nil }
        return mode == .source ? player : sample?.player
    }

    private var observedPlayback: (player: PreviewPlayer, time: MediaTime)?

    /// Keep inspector actions in step with a moving playhead without requesting preview frames.
    func observePlayback() async {
        guard let player = playheadPlayer else { return }
        await player.observePlaybackTime { time in
            if player === playheadPlayer { observedPlayback = (player, time) }
        }
        if observedPlayback?.player === player, player !== playheadPlayer { observedPlayback = nil }
    }

    var currentEditedTime: MediaTime {
        if let sample, let time = sample.player.playbackTime, let position = sample.window.start.adding(time) {
            return min(position, sample.window.end)
        }
        return editedTime
    }

    /// The source time to mark on the timeline strip; follows playback.
    func stripPlayhead(edits: CompiledEdits?) -> MediaTime? {
        if mode == .source, let observedPlayback, observedPlayback.player === playheadPlayer { return observedPlayback.time }
        return playheadSourceTime(edits: edits)
    }

    /// Moves the playhead to a source time in whichever mode is shown.
    func seek(toSource time: MediaTime, edits: CompiledEdits?) {
        if mode == .source || cropEditing {
            seekSource(to: time)
            if let player = playheadPlayer { observedPlayback = (player, time) }
        } else if let edits {
            closeSample()
            let edited = PreviewArguments.editedTime(forSource: time, edits: edits)
            editedTime = PreviewArguments.isWithinOutput(edited, edits: edits) ? edited : .zero
        }
    }

    private func seekSource(to time: MediaTime) {
        sourceTime = time
        let id = UUID()
        let seeks = player?.seek(exactlyTo: time, pending: pendingSourceSeek?.time) { [weak self] in
            Task { @MainActor in
                if self?.pendingSourceSeek?.id == id { self?.pendingSourceSeek = nil }
            }
        }
        if seeks == true { pendingSourceSeek = (id, time) }
    }

    func pause() {
        player?.pause()
        sample?.player.pause()
    }

    /// The view went away (another source, or the window closed): a pending sample is canceled
    /// so it can't start playing offscreen, and nothing keeps playing.
    func disappear() {
        closeSample()
        pause()
    }

    // MARK: Stills

    /// The still the view should show now, or `nil` when none applies (AVPlayer source playback).
    func currentStillKey(model: AppModel) -> StillKey? {
        guard let draft = model.workspace.draft(for: sourceID) else { return nil }
        let compiled = mode == .edited && !cropEditing && sample == nil ? model.analysis(for: sourceID)?.compiledEdits : nil
        let video = model.workspace.source(sourceID)?.asset.flatMap { draft.settings.selectedVideo(in: $0)?.video }
        return Self.stillKey(draft: draft, mode: mode, cropEditing: cropEditing, playability: playability, showingSample: sample != nil,
                             sourceTime: sourceTime, editedTime: editedTime, toolchain: model.toolState.snapshot?.fingerprint,
                             compiled: compiled, video: video)
    }

    /// What the still depends on in this state (pure, so the rules are testable).
    static func stillKey(draft: ConversionDraft, mode: Mode, cropEditing: Bool, playability: Playability, showingSample: Bool,
                         sourceTime: MediaTime, editedTime: MediaTime, toolchain: ToolchainFingerprint?,
                         compiled: CompiledEdits? = nil, video: VideoProperties? = nil) -> StillKey? {
        let track = draft.settings.videoStreamIndex
        if cropEditing { return StillKey(content: .source(sourceTime), draftRevision: 0, videoStreamIndex: track, toolchain: toolchain) }
        switch mode {
        case .source:
            guard playability == .unplayable else { return nil }
            return StillKey(content: .source(sourceTime), draftRevision: 0, videoStreamIndex: track, toolchain: toolchain)
        case .edited:
            guard !showingSample else { return nil }
            if let compiled, let video, let time = PreviewArguments.unchangedSourceTime(forEdited: editedTime, edits: compiled, video: video) {
                return StillKey(content: .source(time), draftRevision: 0, videoStreamIndex: track, toolchain: toolchain)
            }
            return StillKey(content: .edited(editedTime), draftRevision: draft.revision, videoStreamIndex: track, toolchain: toolchain)
        }
    }

    func still(for key: StillKey?) -> StillImage? {
        guard let key, let cached = key.content.isEdited ? editedStill : sourceStill,
              cached.key.videoStreamIndex == key.videoStreamIndex, cached.key.toolchain == key.toolchain else { return nil }
        return cached.image
    }

    func stillStatus(for key: StillKey?) -> StillState {
        guard let key else { return .idle }
        if key == (key.content.isEdited ? editedStill : sourceStill)?.key { return .ready }
        return key == stillStateKey ? stillState : .idle
    }

    /// Debounced generation for `key`; the calling `.task(id:)` cancels it when the key changes.
    /// Letting go of a slider passes no `delay`: the position is final.
    func refreshStill(_ key: StillKey?, model: AppModel, delay: Duration = .milliseconds(200)) async {
        guard let key else { return }
        if stillStatus(for: key) == .ready { return }
        try? await Task.sleep(for: delay) // Debounce: no work while scrubbing continuously.
        guard !Task.isCancelled else { return }
        // Compiled once for both the arguments and the accessory files they read.
        let edits = key.content.isEdited ? model.analysis(for: sourceID)?.compiledEdits : nil
        stillStateKey = key
        guard let arguments = stillArguments(key, edits: edits, model: model) else {
            stillState = .failed(editedUnavailableReason(model: model) ?? "There is no frame at this position.")
            return
        }
        stillState = .preparing
        let result = await model.preview(sourceID, kind: .still, edits: edits, arguments: arguments)
        // Reject stale completions: only the request matching the current state may apply.
        guard !Task.isCancelled, key == currentStillKey(model: model) else { return }
        switch result {
        case .success(let url):
            // The file is read off the main actor; only the small decoded image is made here.
            let data = await Self.read(url)
            guard !Task.isCancelled, key == currentStillKey(model: model) else { return }
            let video = stillVideo(key.videoStreamIndex, edited: key.content.isEdited, model: model)
            if let image = data.flatMap({ Self.still($0, video: video) }) {
                if key.content.isEdited { editedStill = (key, image) } else { sourceStill = (key, image) }
                stillState = .ready
            } else {
                stillState = .failed("The preview image could not be read.")
            }
            if layerDrag?.released == true { layerDrag = nil }
        case .failure(.canceled):
            break
        case .failure(let error):
            stillState = .failed(error.description)
            layerDrag = nil
        }
    }

    /// Arguments for a source (or crop) still: always the key's track and geometry.
    static func sourceStillArguments(_ key: StillKey, asset: MediaAsset, maximumSide: Int? = PreviewArguments.maximumStillSide)
        -> (@Sendable (String, AuxiliaryAssets) -> [String]?)? {
        guard case .source(let time) = key.content, let index = key.videoStreamIndex,
              let video = asset.stream(at: index)?.video else { return nil }
        let path = asset.source.path
        return { output, _ in
            PreviewArguments.sourceStill(sourcePath: path, videoStreamIndex: index, video: video, at: time, outputPath: output,
                                         maximumSide: maximumSide)
        }
    }

    /// The stream's properties as the still's pixels carry them: an edited HDR still with Tone
    /// Map on is BT.709 SDR (D41); every other HDR still keeps its HDR tags (D42).
    private func stillVideo(_ index: Int?, edited: Bool, model: AppModel) -> VideoProperties? {
        guard let index, var video = model.workspace.source(sourceID)?.asset?.stream(at: index)?.video else { return nil }
        if video.isHDR, edited, model.workspace.draft(for: sourceID)?.settings.edits.toneMapHDR == true {
            (video.colorPrimaries, video.colorTransfer, video.colorSpace) = ("bt709", "bt709", "bt709")
            video.dynamicRange = .sdr
        }
        return video
    }

    /// Reads a preview file off the main actor (code review R06).
    nonisolated private static func read(_ url: URL) async -> Data? {
        try? Data(contentsOf: url)
    }

    private func stillArguments(_ key: StillKey, edits: CompiledEdits?, model: AppModel,
                                maximumSide: Int? = PreviewArguments.maximumStillSide) -> (@Sendable (String, AuxiliaryAssets) -> [String]?)? {
        // The key's track, never a different one selected since: the still must match its key.
        guard let asset = model.workspace.source(sourceID)?.asset, let index = key.videoStreamIndex else { return nil }
        let path = asset.source.path
        switch key.content {
        case .source:
            return Self.sourceStillArguments(key, asset: asset, maximumSide: maximumSide)
        case .edited(let time):
            guard let edits, PreviewArguments.isWithinOutput(time, edits: edits) else { return nil }
            return { output, assets in
                PreviewArguments.still(sourcePath: path, videoStreamIndex: index, edits: edits, at: time, outputPath: output, assets: assets,
                                       maximumSide: maximumSide)
            }
        }
    }

    /// Why the edited preview can't be shown (an invalid edit), or `nil`.
    func editedUnavailableReason(model: AppModel) -> String? {
        switch model.analysis(for: sourceID)?.compiled {
        case .blocked(let issues)?: issues.first.map { "Edited preview unavailable: \($0.message)" }
        case nil: "Choose a video track to preview."
        case .compiled?: nil
        }
    }

    // MARK: Dragging layers

    /// The edits that change the picture: trims, segments, and audio-only choices left out.
    static func pictureEdits(_ edits: EditRecipe) -> EditRecipe {
        var picture = edits
        picture.trim = nil
        picture.segments = []
        picture.normalizeLoudness = false
        picture.replacementAudio = nil
        picture.fadeAudio = true
        picture.speedAudio = .preservePitch
        picture.reverseAudio = true
        if picture.subtitles?.mode == .softTrack { picture.subtitles = nil }
        return picture
    }

    /// A layer being dragged on the edited still (decision D31). `base` is the same still
    /// without that layer, so the view draws the layer itself where the pointer is. After the
    /// drag ends (`released`) the composite stays until the new edited still is ready.
    struct LayerDrag {
        var layer: EditRecipe.Layer
        var base: StillImage?
        /// The overlay's own picture, for an image layer.
        var image: StillImage?
        var released = false
    }

    private(set) var layerDrag: LayerDrag?
    var selectedLayer: EditRecipe.Layer?
    var layerMessage: String?
    /// The last Save Frame (D33).
    private(set) var savedFrame: SavedFrame?
    @ObservationIgnored private var layerDragTask: Task<Void, Never>?

    func beginLayerDrag(_ layer: EditRecipe.Layer, model: AppModel) {
        selectedLayer = layer
        layerMessage = nil
        layerDragTask?.cancel()
        layerDrag = LayerDrag(layer: layer)
        guard let key = currentStillKey(model: model), case .edited(let time) = key.content,
              var edits = model.analysis(for: sourceID)?.compiledEdits, var timeline = edits.timeline,
              let draft = model.workspace.draft(for: sourceID),
              let path = model.workspace.source(sourceID)?.asset?.source.path, let index = key.videoStreamIndex else { return }
        var imagePath: String?
        switch layer {
        case .blur(let blur):
            guard timeline.blurs.indices.contains(blur) else { return }
            timeline.blurs.remove(at: blur)
        case .image(let image):
            // Captions come first among the layers (EditCompiler.compileLayers).
            let position = draft.settings.edits.captions.count + image
            guard timeline.overlays.indices.contains(position), draft.settings.edits.overlays.indices.contains(image) else { return }
            timeline.overlays.remove(at: position)
            imagePath = draft.settings.edits.overlays[image].source.path
        case .caption:
            return
        }
        edits.timeline = timeline
        let base = edits
        layerDragTask = Task {
            let result = await model.preview(sourceID, kind: .still, edits: base) { output, assets in
                PreviewArguments.still(sourcePath: path, videoStreamIndex: index, edits: base, at: time, outputPath: output, assets: assets)
            }
            guard !Task.isCancelled, case .success(let url) = result else { return }
            let video = stillVideo(index, edited: true, model: model)
            let still = await Self.read(url).flatMap { Self.still($0, video: video) }
            var image: StillImage?
            if let imagePath { image = await Self.read(URL(filePath: imagePath)).flatMap { StillImage(data: $0) } }
            guard !Task.isCancelled, layerDrag?.layer == layer else { return }
            layerDrag?.base = still
            layerDrag?.image = image
        }
    }

    /// `changed`: the drag moved the layer, so a new edited still is coming.
    func endLayerDrag(changed: Bool) {
        if changed, layerDrag?.base != nil {
            layerDrag?.released = true
        } else {
            layerDragTask?.cancel()
            layerDrag = nil
        }
    }

    // MARK: Samples

    func sampleBlockedReason(model: AppModel) -> String? {
        if model.jobs.hasActiveJob { return PreviewService.samplesBlockedMessage }
        guard let draft = model.workspace.draft(for: sourceID), let asset = model.workspace.source(sourceID)?.asset,
              let edits = model.analysis(for: sourceID)?.compiledEdits else { return nil }
        let encoding = PreviewArguments.sampleEncoding(hdr: Self.samplesHDR(draft.settings, asset: asset), edits: edits,
                                                       audioStreamIndex: draft.settings.selectedAudio(in: asset)?.index)
        let listed = model.capabilities?.listsEncoder(encoding.video.rawValue)
        if encoding.video == .hevcVideoToolbox {
            // No list while tools are being checked: that is "checking", not "couldn't verify".
            let checking = model.toolState.snapshot == nil
            if let reason = Self.hdrSampleBlockedReason(listed: checking ? true : listed, status: checking ? nil : model.hardware[encoding.video]) {
                return reason
            }
        } else if listed == false {
            return Self.missingSampleEncoder(encoding.video)
        }
        return encoding.hasAudio && model.capabilities?.listsEncoder(EncoderID.aac.rawValue) == false
            ? Self.missingSampleEncoder(.aac) : nil
    }

    private static func missingSampleEncoder(_ encoder: EncoderID) -> String {
        "Motion samples need the \(encoder.rawValue) encoder, which this FFmpeg lacks. Still frames are still available."
    }

    static func samplesHDR(_ settings: ConversionDraft.Settings, asset: MediaAsset) -> Bool {
        settings.selectedVideo(in: asset)?.video.isHDR == true && !settings.edits.toneMapHDR
    }

    static func hdrSampleBlockedReason(listed: Bool?, status: HardwareStatus?) -> String? {
        guard let listed else {
            return "Trimcode couldn't verify Apple's HEVC encoder. Check FFmpeg in Settings or choose Convert to SDR."
        }
        return switch listed ? status : .unusable(reason: "") {
        case .usable?: nil
        case .unchecked?, nil: "Checking Apple's HEVC encoder, which HDR samples need…"
        case .unusable?: "HDR samples need Apple's HEVC hardware encoder, which isn't available. Choose Convert to SDR to play a sample."
        }
    }

    /// Makes a motion sample of the edited timeline from the current edited time.
    func playSample(model: AppModel) {
        sampleTask?.cancel()
        guard sampleBlockedReason(model: model) == nil, let asset = model.workspace.source(sourceID)?.asset,
              let draft = model.workspace.draft(for: sourceID), let index = draft.settings.videoStreamIndex,
              let edits = model.analysis(for: sourceID)?.compiledEdits,
              let window = PreviewArguments.sampleWindow(startingAt: editedTime, edits: edits) else { return }
        // The export's planned channel count (Original / Stereo / Mono, replacement audio).
        let channels = Planner.plannedChannels(draft.settings, asset: asset) ?? 2
        let audioIndex = draft.settings.selectedAudio(in: asset)?.index
        let path = asset.source.path
        let revision = draft.revision
        let hdr = Self.samplesHDR(draft.settings, asset: asset)
        sampleState = .preparing
        sampleTask = Task {
            let result = await model.preview(sourceID, kind: .sample, edits: edits) { output, assets in
                PreviewArguments.sample(sourcePath: path, videoStreamIndex: index, audioStreamIndex: audioIndex,
                                        audioChannels: channels, edits: edits, window: window, outputPath: output, assets: assets, hdr: hdr)
            }
            // A sample made for an older draft is never shown as the current edit.
            guard !Task.isCancelled, model.workspace.draft(for: sourceID)?.revision == revision else { return }
            switch result {
            case .success(let url):
                let player = PreviewPlayer(url: url)
                sample = Sample(url: url, window: window, player: player)
                sampleState = .ready
                player.play()
            case .failure(.canceled):
                sampleState = .idle
            case .failure(let error):
                sampleState = .failed(error.description)
            }
        }
    }

    func closeSample() {
        sampleTask?.cancel()
        sample?.player.pause()
        sample = nil
        sampleState = .idle
    }

    /// Edits invalidate a sample: it showed the previous edit.
    func draftChanged() {
        if sample != nil || sampleState == .preparing {
            editedTime = currentEditedTime
            closeSample()
        }
    }
    // MARK: Save Frame (D33)

    enum SavedFrame: Equatable {
        case saving
        case saved(path: String)
        case failed(String)
    }

    /// The frame under the playhead in the current mode: what Save Frame writes.
    func frameKey(model: AppModel) -> StillKey? {
        guard let draft = model.workspace.draft(for: sourceID) else { return nil }
        let track = draft.settings.videoStreamIndex, toolchain = model.toolState.snapshot?.fingerprint
        if cropEditing || mode == .source {
            guard let time = playheadSourceTime(edits: nil) else { return nil }
            return StillKey(content: .source(time), draftRevision: 0, videoStreamIndex: track, toolchain: toolchain)
        }
        return StillKey(content: .edited(currentEditedTime), draftRevision: draft.revision, videoStreamIndex: track, toolchain: toolchain)
    }

    /// Why Save Frame is unavailable now, or `nil`.
    func saveFrameBlockedReason(model: AppModel) -> String? {
        if let reason = model.toolsBlockedReason { return reason }
        if savedFrame == .saving { return "A frame is being saved." }
        if layerDrag != nil { return "Finish dragging first." }
        if mode == .edited, !cropEditing, let reason = editedUnavailableReason(model: model) { return reason }
        return frameKey(model: model) == nil ? "There is no frame at this position." : nil
    }

    /// Renders the frame under the playhead at full output size and saves it as a new PNG in the
    /// draft's destination, never replacing a file.
    func saveFrame(model: AppModel) async {
        guard saveFrameBlockedReason(model: model) == nil, let key = frameKey(model: model),
              let draft = model.workspace.draft(for: sourceID), let asset = model.workspace.source(sourceID)?.asset else { return }
        pause()
        let edits = key.content.isEdited ? model.analysis(for: sourceID)?.compiledEdits : nil
        guard let arguments = stillArguments(key, edits: edits, model: model, maximumSide: nil) else {
            savedFrame = .failed(editedUnavailableReason(model: model) ?? "There is no frame at this position.")
            return
        }
        let time: MediaTime = switch key.content { case .source(let time), .edited(let time): time }
        savedFrame = .saving
        let result = await model.preview(sourceID, kind: .still, edits: edits, arguments: arguments)
        switch result {
        case .success(let url):
            let fileName = OutputNaming.frameFileName(sourceFileName: asset.source.fileName, time: time)
            let directory = draft.settings.outputDirectory, area = model.outputArea
            let video = stillVideo(key.videoStreamIndex, edited: key.content.isEdited, model: model)
            do {
                let path = try await Self.publishFrame(url, video: video, directory: directory, fileName: fileName, area: area)
                savedFrame = .saved(path: path)
                model.logger.record(.workspace, "Saved frame \(path)")
            } catch {
                savedFrame = .failed((error as? OutputAreaError)?.errorDescription ?? "The frame could not be saved to “\(OutputNaming.fileName(ofPath: directory))”.")
            }
        case .failure(.canceled):
            savedFrame = .failed("Saving the frame was interrupted. Try again.")
        case .failure(let error):
            savedFrame = .failed(error.description)
        }
        // The shared preview service retires older work, so a still this interrupted is made again.
        let keyAfterSave = currentStillKey(model: model)
        if stillStatus(for: keyAfterSave) == .preparing { await refreshStill(keyAfterSave, model: model) }
    }

    /// Copies a rendered frame into `directory` through the output area's staging and
    /// exclusive rename (section 9.1): an existing file is never replaced.
    nonisolated private static func publishFrame(_ url: URL, video: VideoProperties?, directory: String, fileName: String,
                                                 area: OutputArea) async throws -> String {
        let reservation = try area.reserve(directory: directory, fileName: fileName, attemptID: UUID().uuidString)
        defer { area.release(reservation) } // Releasing a published name only forgets the reservation.
        let staging = try area.createStaging(for: reservation)
        let staged = staging + "/" + fileName
        do {
            try writeFrame(url, video: video, to: URL(filePath: staged))
            return try area.publishStaged(staged, stagingDirectory: staging, reservation: reservation, requestedFileName: fileName,
                                          journal: nil).path
        } catch {
            OutputArea.removeStaging(staging, ownedFiles: [staged])
            throw error
        }
    }
}
