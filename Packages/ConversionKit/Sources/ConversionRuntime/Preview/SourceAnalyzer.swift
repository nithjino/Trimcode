import ConversionCore
import Foundation

public enum AnalysisError: Error, Sendable, Hashable, CustomStringConvertible {
    case canceled
    /// The last line FFmpeg printed, or a sentence.
    case failed(String)

    public var description: String {
        switch self {
        case .canceled: "Canceled."
        case .failed(let message): message.isEmpty ? "FFmpeg could not read this video." : message
        }
    }
}

/// Runs `SourceAnalysis` and `QualitySearch` at low priority. Temporary files stay in a private
/// folder that is removed afterward; canceling the calling task stops FFmpeg.
public struct SourceAnalyzer: Sendable {
    public typealias Progress = @Sendable (Double?) -> Void

    private let ffmpeg: URL
    private let runner: ProcessRunner

    public init(ffmpegPath: String, runner: ProcessRunner) {
        ffmpeg = URL(filePath: ffmpegPath)
        self.runner = runner
    }

    // MARK: Timeline (D53)

    /// A small PNG of the source frame at `time`.
    public func thumbnail(sourcePath: String, videoStreamIndex: Int, video: VideoProperties, at time: MediaTime, maximumSide: Int) async -> Data? {
        try? await Self.withFolder { folder in
            let output = folder.appending(path: "frame.png")
            guard let arguments = PreviewArguments.sourceStill(sourcePath: sourcePath, videoStreamIndex: videoStreamIndex, video: video, at: time,
                                                               outputPath: output.path(percentEncoded: false), maximumSide: maximumSide) else { return nil }
            _ = try await run(arguments, timeout: .seconds(60))
            return try? Data(contentsOf: output)
        }
    }

    public func waveform(sourcePath: String, audioStreamIndex: Int, duration: MediaTime, width: Int, height: Int) async -> Data? {
        try? await Self.withFolder { folder in
            let output = folder.appending(path: "wave.png")
            _ = try await run(SourceAnalysis.waveform(sourcePath: sourcePath, audioStreamIndex: audioStreamIndex, duration: duration,
                                                      width: width, height: height, outputPath: output.path(percentEncoded: false)))
            return try? Data(contentsOf: output)
        }
    }

    // MARK: Suggested cuts (D54)

    public func findCuts(sourcePath: String, videoStreamIndex: Int, audioStreamIndex: Int?, duration: MediaTime,
                         progress: @escaping Progress) async throws(AnalysisError) -> CutFindings {
        let log = try await run(SourceAnalysis.detectCuts(sourcePath: sourcePath, videoStreamIndex: videoStreamIndex, audioStreamIndex: audioStreamIndex),
                                duration: duration, logBytes: 8 << 20, progress: progress)
        return CutFindings(log: log, duration: duration)
    }

    // MARK: Quality (D55)

    public struct QualityResult: Sendable, Hashable {
        public var crf: Int
        public var score: Double
        /// `false`: even the best quality tried scored below the target.
        public var reachedTarget: Bool
        public var estimatedBytes: Int64?
    }

    /// `step` receives each CRF as its test starts.
    public func findQuality(_ plan: ConversionPlan, step: @escaping @Sendable (Int) -> Void) async throws(AnalysisError) -> QualityResult {
        let windows = QualitySearch.windows(for: plan)
        guard let video = plan.video, var search = QualitySearch(encoder: video.encoder), !windows.isEmpty,
              let reference = plan.losslessReference, let total = plan.expected.duration else {
            throw .failed("This conversion can't be tested.")
        }
        return try await Self.withFolder { folder in
            guard case .success(let prepared) = await AccessoryStaging.prepare(plan, into: folder.path(percentEncoded: false),
                                                                               ffmpegPath: ffmpeg.path(percentEncoded: false), runner: runner) else {
                throw AnalysisError.failed("The captions or subtitles could not be prepared.")
            }
            let assets = prepared.assets
            let workingDirectory = assets.workingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
            func encode(_ plan: ConversionPlan, window: TimeRange, to file: URL, lossless: Bool) async throws(AnalysisError) {
                guard let arguments = FFmpegArguments.encode(plan, inputPath: plan.source.path, outputPath: file.path(percentEncoded: false),
                                                             assets: assets, sample: window, lossless: lossless) else {
                    throw .failed("This conversion can't be tested.")
                }
                _ = try await run(arguments, workingDirectory: workingDirectory, timeout: .seconds(600))
            }
            let references = windows.indices.map { folder.appending(path: "reference-\($0).mkv") }
            for (window, file) in zip(windows, references) { try await encode(reference, window: window, to: file, lossless: true) }

            var results: [Int: QualityResult] = [:]
            while let crf = search.next {
                step(crf)
                guard let candidate = plan.atQuality(crf) else { throw AnalysisError.failed("This conversion can't be tested.") }
                var worst = 100.0
                var bytes: Int64 = 0
                for (index, window) in windows.enumerated() {
                    let file = folder.appending(path: "test-\(crf)-\(index)")
                    try await encode(candidate, window: window, to: file, lossless: false)
                    let path = file.path(percentEncoded: false)
                    bytes += FileStatus(path: path)?.size ?? 0
                    let log = try await run(QualitySearch.compare(encodedPath: path, referencePath: references[index].path(percentEncoded: false), video: video),
                                            timeout: .seconds(600))
                    try? FileManager.default.removeItem(at: file)
                    guard let score = QualitySearch.score(log: log) else { throw AnalysisError.failed("FFmpeg did not report a quality score.") }
                    worst = min(worst, score) // The hardest part decides.
                }
                search.record(crf, score: worst)
                results[crf] = QualityResult(crf: crf, score: worst, reachedTarget: worst >= QualitySearch.targetScore,
                                             estimatedBytes: SizeEstimate.extrapolate(sampledBytes: bytes, windows: windows, total: total))
            }
            guard let result = results[search.best ?? results.keys.min() ?? 0] else { throw AnalysisError.failed("This conversion can't be tested.") }
            return result
        }
    }

    // MARK: Speech (D56)

    /// Transcribes one audio track into a new SRT file in `directory` (never replacing one) and
    /// returns its path. Runs entirely on this Mac.
    public func transcribe(source: SourceIdentity, audioStreamIndex: Int, language: SpeechLanguage, models: SpeechModelStore, duration: MediaTime?,
                           directory: String, area: OutputArea, progress: @escaping Progress) async throws(AnalysisError) -> String {
        try await Self.withFolder { folder in
            _ = try area.validatedDirectory(directory) // Before minutes of transcription, not after.
            for (name, file) in [("speech.bin", SpeechModelFile.speech), ("voice.bin", .voiceDetection)] {
                try FileManager.default.createSymbolicLink(at: folder.appending(path: name), withDestinationURL: models.url(file))
            }
            _ = try await run(SourceAnalysis.transcribe(sourcePath: source.path, audioStreamIndex: audioStreamIndex, language: language,
                                                        model: "speech.bin", voiceModel: "voice.bin", outputName: "speech.srt"),
                              workingDirectory: folder, duration: duration, progress: progress)
            let data = try Data(contentsOf: folder.appending(path: "speech.srt"))
            guard String(decoding: data, as: UTF8.self).contains("-->") else { throw AnalysisError.failed("No speech was found in this audio track.") }

            let fileName = OutputNaming.subtitleFileName(sourceFileName: source.fileName)
            let reservation = try area.reserve(directory: directory, fileName: fileName, attemptID: UUID().uuidString)
            defer { area.release(reservation) }
            let staging = try area.createStaging(for: reservation)
            let staged = staging + "/" + fileName
            do {
                try data.write(to: URL(filePath: staged))
                return try area.publishStaged(staged, stagingDirectory: staging, reservation: reservation, requestedFileName: fileName, journal: nil).path
            } catch {
                OutputArea.removeStaging(staging, ownedFiles: [staged])
                throw AnalysisError.failed("The subtitles could not be saved to “\(OutputNaming.fileName(ofPath: directory))”.")
            }
        }
    }

    // MARK: Running

    /// Runs FFmpeg to the end and returns its log; reports the position as a fraction of `duration`.
    private func run(_ arguments: [String], workingDirectory: URL? = nil, duration: MediaTime? = nil, timeout: Duration? = nil,
                     logBytes: Int = 64 << 10, progress: Progress? = nil) async throws(AnalysisError) -> String {
        guard !Task.isCancelled else { throw .canceled }
        let handle: ProcessHandle
        do {
            handle = try runner.launch(ProcessRequest(executable: ffmpeg, arguments: arguments, workingDirectory: workingDirectory, timeout: timeout,
                                                      standardOutputRetention: .discard, standardErrorRetention: .tail(logBytes), lowPriority: true))
        } catch {
            throw .failed("FFmpeg could not be started.")
        }
        let result = await withTaskCancellationHandler {
            if let progress {
                var parser = ProgressParser()
                for await event in handle.events {
                    guard case .standardOutput(let data) = event else { continue }
                    for report in parser.append(data) where report.outTime != nil {
                        progress(ProgressEstimate(position: report.outTime, duration: duration, speed: nil, elapsedSeconds: 0).fraction)
                    }
                }
            }
            return await handle.result()
        } onCancel: {
            handle.cancel()
        }
        guard !Task.isCancelled else { throw .canceled }
        guard result.succeeded else { throw .failed(result.lastErrorLine) }
        return result.standardErrorText
    }

    private static func withFolder<T>(_ body: (URL) async throws -> T) async throws(AnalysisError) -> T {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Analysis-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return try await body(folder)
        } catch let error as AnalysisError {
            throw error
        } catch {
            throw .failed(error.localizedDescription)
        }
    }
}
