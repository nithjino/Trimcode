/// Output file naming (specification section 9.1, steps 1–2).
public enum OutputNaming {
    /// The last component of an absolute path (the path itself when it has none).
    public static func fileName(ofPath path: String) -> String {
        String(path.split(separator: "/").last ?? Substring(path))
    }

    public enum NameResult: Sendable, Hashable {
        case valid(String)
        /// Valid after replacing or adding the canonical extension.
        case adjusted(String)
        case invalid(reason: String)

        public var name: String? {
            switch self {
            case .valid(let name), .adjusted(let name): name
            case .invalid: nil
            }
        }
    }

    /// `<stem>-converted.<extension>`.
    public static func defaultFileName(sourceFileName: String, fileExtension: String) -> String {
        "\(usableStem(of: sourceFileName))-converted.\(fileExtension)"
    }

    /// Transcribed subtitles next to the converted video: `clip.srt` (D56).
    public static func subtitleFileName(sourceFileName: String) -> String { "\(usableStem(of: sourceFileName)).srt" }

    /// A saved frame's name: `clip-frame-1-05.250.png` for 1:05.250 (D33).
    public static func frameFileName(sourceFileName: String, time: MediaTime) -> String {
        "\(usableStem(of: sourceFileName))-frame-\(Timecode.format(time).replacing(":", with: "-")).png"
    }

    /// The `n`th candidate for a reservation: `name.mp4`, `name-2.mp4`, `name-3.mp4`, …
    public static func candidate(_ fileName: String, number: Int) -> String {
        guard number > 1 else { return fileName }
        let base = stem(of: fileName)
        let ext = fileExtension(of: fileName)
        return ext.isEmpty ? "\(base)-\(number)" : "\(base)-\(number).\(ext)"
    }

    /// Validates a requested name and gives it the container's canonical extension.
    public static func normalizedFileName(_ requested: String, fileExtension: String) -> NameResult {
        let trimmed = requested.trimmingSpaces()
        if trimmed.isEmpty { return .invalid(reason: "The file name is empty.") }
        if trimmed.contains("/") || trimmed.contains(":") || trimmed.unicodeScalars.contains(where: { $0.value == 0 || $0.value < 0x20 }) {
            return .invalid(reason: "File names can't contain “/”, “:”, or control characters.")
        }
        if trimmed.hasPrefix(".") { return .invalid(reason: "File names starting with “.” would be hidden.") }
        let ext = Self.fileExtension(of: trimmed)
        let name = ext.lowercased() == fileExtension ? trimmed : "\(stem(of: trimmed)).\(fileExtension)"
        // Leave room for a collision suffix within the 255-byte APFS/HFS+ name limit.
        if name.utf8.count > 240 { return .invalid(reason: "The file name is too long.") }
        return name == trimmed ? .valid(name) : .adjusted(name)
    }

    /// A source's name as the start of a new one that `normalizedFileName` accepts: Linux allows colons
    /// and control characters, a leading dot would hide the file, and a suffix must still fit.
    static func usableStem(of sourceFileName: String) -> String {
        let scalars = stem(of: sourceFileName).unicodeScalars.map { $0 == ":" || $0.value < 0x20 ? "-" : $0 }
        var name = String(String(String.UnicodeScalarView(scalars)).drop { $0 == "." || $0 == " " })
        while name.utf8.count > 220 { name.removeLast() }
        return name.isEmpty ? "video" : name
    }

    static func stem(of fileName: String) -> String {
        guard let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex else { return fileName }
        return String(fileName[..<dot])
    }

    static func fileExtension(of fileName: String) -> String {
        guard let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex else { return "" }
        return String(fileName[fileName.index(after: dot)...])
    }
}

/// A destination name held for one attempt (specification section 9.1, step 2). Reservations are
/// owned by the queue (M3/M6); the final name is confirmed only by atomic no-replace publication.
public struct OutputReservation: Sendable, Hashable, Codable {
    public var directory: String
    public var fileName: String
    public var attemptID: String

    public init(directory: String, fileName: String, attemptID: String) {
        self.directory = directory
        self.fileName = fileName
        self.attemptID = attemptID
    }

    public var path: String { directory.hasSuffix("/") ? directory + fileName : directory + "/" + fileName }
}

/// One way a produced file differs from `ExpectedOutput`.
public enum VerificationMismatch: Sendable, Hashable, CustomStringConvertible {
    case container(expected: String, actual: [String])
    case videoStreamCount(expected: Int, actual: Int)
    case videoCodec(expected: String, actual: String?)
    case videoSize(expected: String, actual: String)
    case pixelFormat(expected: String, actual: String?)
    case orientation(String)
    case audioPresence(expected: Bool, actual: Int)
    case audioCodec(expected: String, actual: String?)
    case audioChannels(expected: Int, actual: Int?)
    case unexpectedStreams([Int])
    case duration(expected: MediaTime, actual: MediaTime?, tolerance: MediaTime)
    case colorRange(expected: String, actual: String?)
    case hdr(expected: String, actual: String?)
    case subtitle(expected: String, actual: [String])

    public var description: String {
        switch self {
        case .container(let expected, let actual): "container \(actual) is not \(expected)"
        case .videoStreamCount(let expected, let actual): "\(actual) video streams instead of \(expected)"
        case .videoCodec(let expected, let actual): "video codec \(actual ?? "unknown") is not \(expected)"
        case .videoSize(let expected, let actual): "video size \(actual) is not \(expected)"
        case .pixelFormat(let expected, let actual): "pixel format \(actual ?? "unknown") is not \(expected)"
        case .colorRange(let expected, let actual): "color range \(actual ?? "unknown") is not \(expected)"
        case .hdr(let expected, let actual): "HDR format \(actual ?? "none") is not \(expected)"
        case .subtitle(let expected, let actual): "subtitle tracks \(actual) instead of one \(expected) track"
        case .orientation(let description): "output is not upright: \(description)"
        case .audioPresence(let expected, let actual): expected ? "audio missing (\(actual) audio streams)" : "unexpected audio (\(actual) streams)"
        case .audioCodec(let expected, let actual): "audio codec \(actual ?? "unknown") is not \(expected)"
        case .audioChannels(let expected, let actual): "audio channels \(actual.map(String.init) ?? "unknown") is not \(expected)"
        case .unexpectedStreams(let indices): "unexpected streams \(indices)"
        case .duration(let expected, let actual, let tolerance):
            "duration \(actual.map { String($0.seconds) } ?? "unknown") s differs from \(expected.seconds) s by more than \(tolerance.seconds) s"
        }
    }
}

/// Compares an inspected output with what its plan promised (specification section 9.1, step 5).
/// Pure: the runtime probes the staged file; this decides. Exit status and file existence are
/// never enough on their own.
public enum OutputVerifier {
    static func withoutLegacyRangeName(_ format: String) -> String {
        format.hasPrefix("yuvj") ? "yuv" + format.dropFirst(4) : format
    }

    /// From `FFmpegArguments.videoPackets` output: where the pictures end (the latest
    /// `pts + duration`) and the longest time between two frames in presentation order.
    /// Lines that do not parse (a cut first line of a tail, `N/A` times) are skipped.
    public static func packetTiming(_ csv: String) -> (end: MediaTime, longestInterval: MediaTime)? {
        var starts: [MediaTime] = []
        var end: MediaTime?
        for line in csv.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard let pts = MediaTime.parse(fields.first.map(String.init)) else { continue }
            starts.append(pts)
            let duration = fields.count > 1 ? MediaTime.parse(String(fields[1])) : nil
            let frameEnd = duration.flatMap { pts.adding($0) } ?? pts
            end = max(end ?? frameEnd, frameEnd)
        }
        guard let end else { return nil }
        starts.sort()
        let longest = zip(starts, starts.dropFirst()).compactMap { $1.subtracting($0) }.max() ?? .zero
        return (end, longest)
    }

    public static func mismatches(_ expected: ExpectedOutput, actual: MediaAsset) -> [VerificationMismatch] {
        var problems: [VerificationMismatch] = []
        if !actual.container.formatNames.contains(expected.probeFormatName) {
            problems.append(.container(expected: expected.probeFormatName, actual: actual.container.formatNames))
        }
        let videos = actual.videoStreams
        // Audio-only formats (D36) expect no picture at all.
        let expectedVideos = expected.video == nil ? 0 : 1
        if videos.count != expectedVideos { problems.append(.videoStreamCount(expected: expectedVideos, actual: videos.count)) }
        if let stream = videos.first, let expectedVideo = expected.video {
            if stream.codecName != expectedVideo.codec.rawValue {
                problems.append(.videoCodec(expected: expectedVideo.codec.rawValue, actual: stream.codecName))
            }
            if let video = stream.video {
                let size = "\(video.width)×\(video.height)"
                // A re-encode is upright with square pixels; a stream copy keeps the source's shape.
                let sar = expectedVideo.copiedGeometry?.sampleAspectRatio ?? .one
                let orientation = expectedVideo.copiedGeometry?.orientation ?? .upright
                if video.width != expectedVideo.width || video.height != expectedVideo.height || video.sampleAspectRatio != sar {
                    problems.append(.videoSize(expected: "\(expectedVideo.width)×\(expectedVideo.height) SAR \(sar)",
                                               actual: size + " SAR \(video.sampleAspectRatio)"))
                }
                // FFmpeg reports full-range 4:2:0/4:2:2/4:4:4 H.264 as the legacy "yuvj" names; the
                // range itself is compared separately.
                if video.pixelFormat.map(Self.withoutLegacyRangeName) != Self.withoutLegacyRangeName(expectedVideo.pixelFormat) {
                    problems.append(.pixelFormat(expected: expectedVideo.pixelFormat, actual: video.pixelFormat))
                }
                if video.orientation != orientation {
                    problems.append(.orientation(String(describing: video.orientation)))
                }
                if let range = expectedVideo.colorRange, video.colorRange != range {
                    problems.append(.colorRange(expected: range, actual: video.colorRange))
                }
                if let hdr = expectedVideo.hdr {
                    if let transfer = hdr.transfer, video.colorTransfer != transfer {
                        problems.append(.hdr(expected: transfer, actual: video.colorTransfer))
                    }
                    if expectedVideo.copiedGeometry != nil, let profile = hdr.dolbyVisionProfile, video.dolbyVision?.profile != profile {
                        problems.append(.hdr(expected: "Dolby Vision profile \(profile)", actual: video.hdrName))
                    }
                }
            } else {
                problems.append(.videoSize(expected: "\(expectedVideo.width)×\(expectedVideo.height)", actual: "unreadable"))
            }
        }
        let audios = actual.audioStreams
        if let audio = expected.audio {
            if audios.count != 1 {
                problems.append(.audioPresence(expected: true, actual: audios.count))
            } else if let stream = audios.first {
                if stream.codecName != audio.codec.rawValue { problems.append(.audioCodec(expected: audio.codec.rawValue, actual: stream.codecName)) }
                if stream.audio?.channels != audio.channels { problems.append(.audioChannels(expected: audio.channels, actual: stream.audio?.channels)) }
            }
        } else if !audios.isEmpty {
            problems.append(.audioPresence(expected: false, actual: audios.count))
        }
        let subtitles = actual.streams.filter { $0.kind == .subtitle }
        if let codec = expected.subtitle {
            if subtitles.count != 1 || subtitles.first?.codecName != codec.rawValue {
                problems.append(.subtitle(expected: codec.rawValue, actual: subtitles.map { $0.codecName ?? "unknown" }))
            }
        }
        let unexpected = actual.streams.filter { $0.kind != .video && $0.kind != .audio && !($0.kind == .subtitle && expected.subtitle != nil) }.map(\.index)
        if !unexpected.isEmpty { problems.append(.unexpectedStreams(unexpected)) }
        if let duration = expected.duration {
            let actualDuration = actual.duration
            let difference = actualDuration.flatMap { $0.subtracting(duration) }
            let magnitude = difference.map { $0.isNegative ? MediaTime.zero.subtracting($0) ?? $0 : $0 }
            if magnitude.map({ $0 > expected.durationTolerance }) ?? true {
                problems.append(.duration(expected: duration, actual: actualDuration, tolerance: expected.durationTolerance))
            }
        }
        return problems
    }
}
