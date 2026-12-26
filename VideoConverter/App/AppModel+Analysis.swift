import AppKit
import ConversionCore
import ConversionRuntime
import Observation

/// The one long helper the person can start on a video at a time (finding cuts, testing quality,
/// transcribing speech): its progress, how to cancel it, and what it last reported per video.
@MainActor @Observable
final class HelperTask {
    enum Kind: Hashable {
        case cuts, quality, speech
    }

    struct Key: Hashable {
        var sourceID: String
        var kind: Kind
    }

    private(set) var running: Key?
    /// `nil` while the amount of work is unknown.
    private(set) var fraction: Double?
    private(set) var detail = ""
    private var messages: [Key: String] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runID = UUID()

    func message(_ kind: Kind, _ sourceID: String) -> String? { messages[Key(sourceID: sourceID, kind: kind)] }

    /// Runs `work`, whose result is a sentence for the person (`nil`: nothing to say). `report`
    /// may be called from any thread.
    func start(_ kind: Kind, sourceID: String, detail: String,
               work: @escaping @MainActor (_ report: @escaping @Sendable (Double?, String?) -> Void) async -> String?) {
        guard running == nil else { return }
        let key = Key(sourceID: sourceID, kind: kind), id = UUID()
        runID = id
        running = key
        fraction = nil
        self.detail = detail
        messages[key] = nil
        task = Task {
            let message = await work { fraction, detail in
                Task { @MainActor in self.update(id, fraction, detail) }
            }
            guard runID == id else { return }
            if !Task.isCancelled { messages[key] = message }
            running = nil
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }

    private func update(_ id: UUID, _ fraction: Double?, _ detail: String?) {
        guard runID == id, running != nil else { return }
        self.fraction = fraction
        if let detail { self.detail = detail }
    }

    /// The task ends once FFmpeg has stopped.
    func cancel() { task?.cancel() }

    func forget(_ sourceID: String) {
        if running?.sourceID == sourceID { cancel() }
        messages = messages.filter { $0.key.sourceID != sourceID }
    }
}

/// The filmstrip and waveform behind the trim handles (D53).
struct TimelineStrip {
    struct Key: Hashable {
        var toolchain: ToolchainFingerprint
        var video: Int
        var audio: Int?
    }

    static let frameCount = 14
    var key: Key
    var frames: [NSImage?] = Array(repeating: nil, count: frameCount)
    var waveform: NSImage?
    var isComplete = false
}

/// Speech model download state (D56).
enum SpeechModelState: Equatable {
    case missing, downloading(Double), installed, failed(String)
}

extension AppModel {
    private func analyzer() -> SourceAnalyzer? {
        toolState.snapshot?.ffmpeg.map { SourceAnalyzer(ffmpegPath: $0.path, runner: runner) }
    }

    // MARK: Timeline (D53)

    func stripKey(_ sourceID: String) -> TimelineStrip.Key? {
        guard let asset = workspace.source(sourceID)?.asset, let settings = workspace.draft(for: sourceID)?.settings,
              let video = settings.selectedVideo(in: asset), let toolchain = toolState.snapshot?.fingerprint else { return nil }
        return TimelineStrip.Key(toolchain: toolchain, video: video.stream.index, audio: settings.selectedAudio(in: asset)?.index)
    }

    /// Fills the strip picture by picture; canceled when the video is no longer shown.
    func loadStrip(_ key: TimelineStrip.Key, sourceID: String) async {
        guard let asset = workspace.source(sourceID)?.asset, let duration = asset.duration, duration.isPositive,
              let video = asset.stream(at: key.video)?.video, let analyzer = analyzer() else { return }
        if strips[sourceID]?.key == key, strips[sourceID]?.isComplete == true { return }
        // Another audio track keeps the pictures already made.
        var strip = TimelineStrip(key: key)
        if let old = strips[sourceID], old.key.toolchain == key.toolchain, old.key.video == key.video {
            strip.frames = old.frames
            if old.key.audio == key.audio { strip.waveform = old.waveform }
        }
        strips[sourceID] = strip
        let path = asset.source.path
        for index in strip.frames.indices where strip.frames[index] == nil {
            guard let time = duration.multiplied(by: Rational(Int64(2 * index + 1), Int64(2 * TimelineStrip.frameCount))!) else { continue }
            let data = await analyzer.thumbnail(sourcePath: path, videoStreamIndex: key.video, video: video, at: time, maximumSide: 160)
            guard !Task.isCancelled, strips[sourceID]?.key == key else { return }
            strips[sourceID]?.frames[index] = data.flatMap { PreviewModel.still($0, video: video) }
        }
        if let audio = key.audio, strip.waveform == nil {
            let data = await analyzer.waveform(sourcePath: path, audioStreamIndex: audio, duration: duration, width: 1600, height: 80)
            guard !Task.isCancelled, strips[sourceID]?.key == key else { return }
            let image = data.flatMap(NSImage.init(data:))
            image?.isTemplate = true
            strips[sourceID]?.waveform = image
        }
        strips[sourceID]?.isComplete = true
    }

    // MARK: Suggested cuts (D54)

    func findCuts(_ sourceID: String) {
        guard let asset = workspace.source(sourceID)?.asset, let duration = asset.duration, let analyzer = analyzer(),
              let settings = workspace.draft(for: sourceID)?.settings, let video = settings.selectedVideo(in: asset) else { return }
        let audio = settings.selectedAudio(in: asset)?.index
        helper.start(.cuts, sourceID: sourceID, detail: "Looking for cuts…") { report in
            do {
                self.cutFindings[sourceID] = try await analyzer.findCuts(sourcePath: asset.source.path, videoStreamIndex: video.stream.index,
                                                                         audioStreamIndex: audio, duration: duration) { report($0, nil) }
                return nil
            } catch {
                return (error as? AnalysisError)?.description ?? error.localizedDescription
            }
        }
    }

    // MARK: Smallest size that looks the same (D55)

    func qualitySearchBlockedReason(_ plan: ConversionPlan?) -> String? {
        guard let plan else { return "Fix the settings marked in the inspector first." }
        return QualitySearch.blockedReason(plan, capabilities: capabilities)
    }

    func findQuality(_ sourceID: String, plan: ConversionPlan) {
        guard qualitySearchBlockedReason(plan) == nil, let analyzer = analyzer(),
              let tested = workspace.draft(for: sourceID)?.settings else { return }
        helper.start(.quality, sourceID: sourceID, detail: "Preparing samples…") { report in
            let result: SourceAnalyzer.QualityResult
            do {
                result = try await analyzer.findQuality(plan) { report(nil, "Testing quality CRF \($0)…") }
            } catch {
                return (error as? AnalysisError)?.description ?? error.localizedDescription
            }
            guard self.workspace.draft(for: sourceID)?.settings == tested else {
                return "The settings changed during the test, so its result (CRF \(result.crf)) was not applied. Run it again."
            }
            self.workspace.editDraft(sourceID, undoName: "Quality") { $0.video.rateControl = .quality(Double(result.crf)) }
            return Self.describe(result, sourceBytes: plan.source.size)
        }
    }

    static func describe(_ result: SourceAnalyzer.QualityResult, sourceBytes: Int64) -> String {
        let score = result.score.formatted(.number.precision(.fractionLength(1)))
        var text = result.reachedTarget
            ? "Set to CRF \(result.crf): samples scored \(score) of 100 (VMAF), so most people won't see a difference."
            : "Set to CRF \(result.crf), the best quality tested. Samples scored only \(score) of 100 (VMAF), so a difference may be visible."
        if let bytes = result.estimatedBytes {
            text += " Expected size: about \(Format.bytes(bytes)); the original is \(Format.bytes(sourceBytes))."
            if bytes >= sourceBytes { text += " The original is already compact, so converting won't save space." }
        }
        return text
    }

    // MARK: Automatic subtitles (D56)

    /// Downloads the model. Called only from Settings, after the person agreed.
    func downloadSpeechModel() {
        guard speechDownload == nil else { return }
        speechModel = .downloading(0)
        logger.record(.tools, "Downloading the speech model", details: SpeechModelFile.all.map(\.url.absoluteString).joined(separator: "\n"))
        speechDownload = Task {
            do {
                try await speechModels.download { fraction in
                    Task { @MainActor in if case .downloading = self.speechModel { self.speechModel = .downloading(fraction) } }
                }
                speechModel = .installed
                logger.record(.tools, "The speech model is ready", details: speechModels.directory.path(percentEncoded: false))
            } catch {
                let problem = (error as? SpeechModelError)?.description ?? error.localizedDescription
                speechModel = error as? SpeechModelError == .canceled ? .missing : .failed(problem)
                logger.record(.tools, "The speech model was not installed", details: problem, isError: true)
            }
            speechDownload = nil
        }
    }

    func cancelSpeechDownload() { speechDownload?.cancel() }

    func deleteSpeechModel() {
        guard speechDownload == nil, helper.running?.kind != .speech else { return }
        do {
            try speechModels.delete()
            speechModel = .missing
        } catch {
            speechModel = .failed("The speech model could not be deleted: \(error.localizedDescription)")
        }
    }

    /// Why speech can't be transcribed right now, or `nil`.
    func transcribeBlockedReason(_ sourceID: String) -> String? {
        guard let asset = workspace.source(sourceID)?.asset, let settings = workspace.draft(for: sourceID)?.settings else { return "Wait for the video to be inspected." }
        if settings.selectedAudio(in: asset) == nil { return "Choose an audio track first." }
        if speechModel != .installed { return "The speech model isn't downloaded. See Settings › Subtitles." }
        if capabilities?.listsFilter("whisper") == false { return "This FFmpeg was built without speech recognition (the whisper filter)." }
        return nil
    }

    /// Writes a new SRT in the destination folder, then selects it like any chosen subtitle file.
    func transcribe(_ sourceID: String, language: SpeechLanguage) {
        guard transcribeBlockedReason(sourceID) == nil, let analyzer = analyzer(), let asset = workspace.source(sourceID)?.asset,
              let settings = workspace.draft(for: sourceID)?.settings, let audio = settings.selectedAudio(in: asset) else { return }
        helper.start(.speech, sourceID: sourceID, detail: "Listening for speech on this Mac…") { report in
            let path: String
            do {
                path = try await analyzer.transcribe(source: asset.source, audioStreamIndex: audio.index, language: language, models: self.speechModels,
                                                     duration: asset.duration, directory: settings.outputDirectory, area: self.outputArea) { report($0, nil) }
            } catch {
                return (error as? AnalysisError)?.description ?? error.localizedDescription
            }
            guard self.workspace.source(sourceID) != nil else { return nil }
            if let problem = await self.chooseSubtitleFile(sourceID, url: URL(filePath: path)) { return problem }
            return "Saved “\(OutputNaming.fileName(ofPath: path))” in the destination folder and selected it. Speech recognition makes mistakes: check the text."
        }
    }
}
