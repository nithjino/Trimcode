/// FFmpeg runs that only read a source: the timeline's waveform (D53), suggested cuts (D54), and
/// speech transcription (D56). None writes next to the source.
public enum SourceAnalysis {
    static let progressHeader = ["-hide_banner", "-nostdin", "-nostats", "-progress", "pipe:1", "-stats_period", "0.5", "-n"]

    /// The audio track's waveform as one white-on-transparent PNG spanning `duration`.
    public static func waveform(sourcePath: String, audioStreamIndex: Int, duration: MediaTime, width: Int, height: Int,
                                outputPath: String) -> [String] {
        let end = Timecode.ffmpegSeconds(duration)
        // `showwavespic` keeps every sample in memory until the end, so the audio is reduced first
        // (about 60 MB per hour). Padding keeps a late or short track lined up with the picture.
        let graph = "[0:\(audioStreamIndex)]aresample=8000:async=1:first_pts=0,aformat=sample_fmts=s16p:channel_layouts=mono,"
            + "apad=whole_dur=\(end),atrim=end=\(end),showwavespic=s=\(width)x\(height):colors=white:scale=sqrt[wave]"
        return FFmpegArguments.quietHeader + ["-n"] + FFmpegArguments.fileInput(sourcePath)
            + ["-filter_complex", graph, "-map", "[wave]", "-frames:v", "1", "-c:v", "png", "-f", "image2", "-update", "1", "file:" + outputPath]
    }

    /// One pass that logs silence, black pictures, and scene changes (read by `CutFindings`).
    public static func detectCuts(sourcePath: String, videoStreamIndex: Int, audioStreamIndex: Int?) -> [String] {
        // Detected on a small picture: enough to see a cut, and much faster.
        var arguments = progressHeader + ["-v", "info"] + FFmpegArguments.fileInput(sourcePath)
            + ["-map", "0:\(videoStreamIndex)", "-filter:v", "scale=320:-2,blackdetect=d=0.3:pix_th=0.1,scdet=t=10"]
        if let audioStreamIndex {
            arguments += ["-map", "0:\(audioStreamIndex)", "-filter:a", "silencedetect=n=-35dB:d=0.5"]
        }
        return arguments + ["-fps_mode", "passthrough", "-f", "null", "-"]
    }

    /// Speech to SRT with FFmpeg's `whisper` filter. The file names are plain names in the run's
    /// private working folder, so no path needs filtergraph escaping.
    public static func transcribe(sourcePath: String, audioStreamIndex: Int, language: SpeechLanguage, model: String, voiceModel: String,
                                  outputName: String) -> [String] {
        // With voice detection a chunk ends at a pause; the queue is only the longest a chunk may get.
        let filter = "whisper=model=\(model):vad_model=\(voiceModel):language=\(language.code):queue=25:max_len=84:destination=\(outputName):format=srt"
        return progressHeader + ["-v", "error"] + FFmpegArguments.fileInput(sourcePath)
            + ["-map", "0:\(audioStreamIndex)", "-filter:a", filter, "-f", "null", "-"]
    }
}

/// A spoken language the speech model knows, or automatic detection.
public struct SpeechLanguage: Sendable, Hashable {
    public let code: String

    public static let automatic = SpeechLanguage(code: "auto")
    /// Only listed codes exist, so nothing else reaches the filter.
    public static let offered = ["ar", "zh", "nl", "en", "fr", "de", "hi", "id", "it", "ja", "ko", "ml", "pl", "pt", "ru", "es", "ta", "tr", "uk", "vi"]
        .map(SpeechLanguage.init)

    private init(code: String) { self.code = code }
}

/// What one detection pass found, in source time.
public struct CutFindings: Sendable, Hashable {
    public var silences: [TimeRange] = []
    public var blacks: [TimeRange] = []
    public var scenes: [MediaTime] = []

    /// Reads the filters' log lines. A silence still open at the end lasts to `duration`.
    public init(log: String, duration: MediaTime) {
        func value(_ key: String, in line: Substring) -> MediaTime? {
            guard let found = line.firstRange(of: key) else { return nil }
            let text = line[found.upperBound...].drop { $0 == " " }.prefix { !" |\t\r".contains($0) }
            return MediaTime.parse(String(text)).map { min(max($0, .zero), duration) }
        }
        var silenceStart: MediaTime?
        // Filter lines start with "[name @ address]"; file metadata printed before them does not.
        for line in log.split(whereSeparator: \.isNewline) where line.hasPrefix("[") {
            if let start = value("silence_start:", in: line) {
                silenceStart = start
            } else if let end = value("silence_end:", in: line) {
                if let start = silenceStart, let range = TimeRange(start: start, end: end) { silences.append(range) }
                silenceStart = nil
            } else if let start = value("black_start:", in: line), let end = value("black_end:", in: line) {
                if let range = TimeRange(start: start, end: end) { blacks.append(range) }
            } else if let time = value("lavfi.scd.time:", in: line), time.isPositive {
                scenes.append(time)
            }
        }
        if let silenceStart, let range = TimeRange(start: silenceStart, end: duration) { silences.append(range) }
        scenes.sort()
    }
}

/// Turns findings into parts of the whole video to keep or leave out (D54).
public enum SuggestedCuts {
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case silence, black, scenes
    }

    public struct Part: Sendable, Hashable {
        public var range: TimeRange
        /// Silent or black: suggested to leave out. Everything else is suggested to keep.
        public var isFound: Bool
    }

    /// Left at each side of a silent part, so words are not clipped.
    static let padding = MediaTime(value: 1, timescale: 5)!

    /// The whole video as consecutive parts. Silent and black parts, and scenes, shorter than
    /// `minimum` are not split off.
    public static func parts(_ findings: CutFindings, kind: Kind, minimum: MediaTime, duration: MediaTime) -> [Part] {
        var parts: [Part] = []
        var position = MediaTime.zero
        func append(to end: MediaTime, found: Bool) {
            if let range = TimeRange(start: position, end: end) { parts.append(Part(range: range, isFound: found)) }
            position = max(position, end)
        }
        switch kind {
        case .scenes:
            for time in findings.scenes {
                if let length = time.subtracting(position), length >= minimum, let rest = duration.subtracting(time), rest >= minimum {
                    append(to: time, found: false)
                }
            }
        case .silence, .black:
            for found in kind == .silence ? findings.silences : findings.blacks where found.duration >= minimum {
                var (start, end) = (found.start, found.end)
                if kind == .silence {
                    if start.isPositive { start = start.adding(padding) ?? start }
                    if end < duration { end = end.subtracting(padding) ?? end }
                }
                guard start < end, end > position else { continue }
                append(to: start, found: false)
                append(to: end, found: true)
            }
        }
        append(to: duration, found: false)
        return parts
    }

    /// The kept parts as ranges, with neighbours joined.
    public static func kept(_ parts: [Part], keeps: (Int) -> Bool) -> [TimeRange] {
        var ranges: [TimeRange] = []
        for (index, part) in parts.enumerated() where keeps(index) {
            if let last = ranges.last, last.end == part.range.start, let joined = TimeRange(start: last.start, end: part.range.end) {
                ranges[ranges.count - 1] = joined
            } else {
                ranges.append(part.range)
            }
        }
        return ranges
    }
}
