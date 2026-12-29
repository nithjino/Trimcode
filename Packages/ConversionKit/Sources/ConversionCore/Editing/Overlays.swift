/// M9 accessory content (specification section 6.4): text subtitles, captions, image overlays.
///
/// Nothing a person types or names ever reaches filtergraph syntax: caption text is drawn into
/// a transparent PNG (Core Text, at the output size) and overlaid as an input; overlay images
/// and external subtitle files are passed as `-i file:<path>` argument tokens; burned-in
/// subtitles are staged under generated simple names in the attempt's private folder.

/// Which text subtitles to carry and how.
public struct SubtitleChoice: Sendable, Hashable, Codable {
    public enum Source: Sendable, Hashable, Codable {
        /// A text subtitle stream of the source video.
        case embedded(streamIndex: Int, codecName: String)
        /// A separately inspected subtitle file (SRT, ASS/SSA, WebVTT).
        case external(source: SourceIdentity, streamIndex: Int, codecName: String)

        public var codecName: String {
            switch self {
            case .embedded(_, let codec), .external(_, _, let codec): codec
            }
        }
    }

    public enum Mode: String, Sendable, Hashable, Codable, CaseIterable {
        /// A selectable subtitle track (only with unchanged timing).
        case softTrack
        /// Drawn into the picture at source time (needs libass).
        case burnIn
    }

    public var source: Source
    public var mode: Mode

    public init(source: Source, mode: Mode) {
        self.source = source
        self.mode = mode
    }

    /// Text subtitle codecs v1 accepts as input.
    public static let textCodecs: Set<String> = ["subrip", "srt", "ass", "ssa", "mov_text", "webvtt", "text"]

    /// The product-approved soft-track codec for each container (section 6.4).
    public static func softTrackCodec(for container: ContainerID, from codec: String) -> CodecID? {
        switch container {
        case .mp4, .mov: CodecID(rawValue: "mov_text")
        case .webm: CodecID(rawValue: "webvtt")
        case .matroska: isASS(codec) ? CodecID(rawValue: "ass") : CodecID(rawValue: "subrip")
        default: nil
        }
    }

    /// How subtitles are shown unless the person chooses: a track, or drawn into the picture when
    /// the format has a picture but can't hold a subtitle track (GIF).
    public static func defaultMode(for container: ContainerID) -> Mode {
        guard ProfileRegistry.containers[container]?.audioOnly == false else { return .softTrack }
        return softTrackCodec(for: container, from: "subrip") == nil ? .burnIn : .softTrack
    }

    /// Converting ASS styling to plain-text tracks loses positions, fonts, and colors.
    public static func losesStyling(from codec: String, to output: CodecID) -> Bool {
        isASS(codec) && output.rawValue != "ass"
    }

    /// ASS or its predecessor SSA: styled subtitles.
    public static func isASS(_ codec: String) -> Bool { codec == "ass" || codec == "ssa" }
}

public enum CaptionPosition: String, Sendable, Hashable, Codable, CaseIterable {
    case top, middle, bottom
}

public enum CaptionColor: String, Sendable, Hashable, Codable, CaseIterable {
    case white, yellow, black
}

/// An animated layer position, in output time and pixels.
public struct LayerKey: Sendable, Hashable, Codable {
    public var time: MediaTime
    public var x: Int
    public var y: Int

    public init(time: MediaTime, x: Int, y: Int) {
        self.time = time
        self.x = x
        self.y = y
    }

    public static let limit = 64

    static func valid(_ keys: [Self]) -> Bool {
        keys.count <= limit && keys.first?.time.isNegative != true
            && zip(keys, keys.dropFirst()).allSatisfy { Timecode.microseconds($0.time) < Timecode.microseconds($1.time) }
    }

    public static func index(near time: MediaTime, in keys: [Self], within frame: MediaTime) -> Int? {
        var nearest: Int?
        var distance = frame
        for index in keys.indices {
            let at = keys[index].time
            if let difference = max(at, time).subtracting(min(at, time)), difference < distance {
                distance = difference
                nearest = index
            }
        }
        return nearest
    }

    public static func setting(_ key: Self, in keys: [Self], within frame: MediaTime) -> [Self]? {
        var updated = keys
        if let index = index(near: key.time, in: keys, within: frame) {
            updated[index].x = key.x
            updated[index].y = key.y
        } else {
            updated.insert(key, at: keys.firstIndex { $0.time > key.time } ?? keys.count)
        }
        return valid(updated) ? updated : nil
    }

    public static func position(at time: MediaTime, in keys: [Self], x: Int, y: Int,
                                maxX: Int, maxY: Int) -> (x: Int, y: Int) {
        guard let first = keys.first, time >= first.time else {
            return keys.isEmpty ? (x, y) : (min(max(x, 0), max(maxX, 0)), min(max(y, 0), max(maxY, 0)))
        }
        let before = keys.last { $0.time <= time } ?? first
        let after = keys.first { $0.time > time } ?? before
        let duration = after.time.seconds - before.time.seconds
        let fraction = duration > 0 ? (time.seconds - before.time.seconds) / duration : 0
        func axis(_ a: Int, _ b: Int, _ limit: Int) -> Int {
            let value = Double(a) + (Double(b) - Double(a)) * fraction
            return Int(min(max(value.rounded(), 0), Double(max(limit, 0))))
        }
        return (axis(before.x, after.x, maxX), axis(before.y, after.y, maxY))
    }
}

/// Text drawn over the output (output coordinates and output time).
public struct Caption: Sendable, Hashable, Codable {
    public var text: String
    /// Text height as a fraction of the output height (0.02…0.25).
    public var size: Double
    public var position: CaptionPosition
    public var color: CaptionColor
    /// A contrasting outline for legibility on any background.
    public var outline: Bool
    /// Output-time interval; `nil` shows it for the whole output.
    public var interval: TimeRange?

    public init(text: String, size: Double = 0.07, position: CaptionPosition = .bottom, color: CaptionColor = .white,
                outline: Bool = true, interval: TimeRange? = nil) {
        self.text = text
        self.size = size
        self.position = position
        self.color = color
        self.outline = outline
        self.interval = interval
    }

    public static let sizeRange: ClosedRange<Double> = 0.02...0.25
}

/// A local image (alpha kept) placed in output pixels and output time.
public struct ImageOverlay: Sendable, Hashable, Codable {
    public var source: SourceIdentity
    public var imageWidth: Int
    public var imageHeight: Int
    /// Top-left corner in output pixels.
    public var x: Int
    public var y: Int
    /// Drawn width in output pixels; the height keeps the image's shape.
    public var width: Int
    /// 0 (invisible) … 1 (opaque).
    public var opacity: Double
    public var interval: TimeRange?
    public var keyframes: [LayerKey]

    public init(source: SourceIdentity, imageWidth: Int, imageHeight: Int, x: Int, y: Int, width: Int, opacity: Double = 1,
                interval: TimeRange? = nil, keyframes: [LayerKey] = []) {
        self.source = source
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.x = x
        self.y = y
        self.width = width
        self.opacity = opacity
        self.interval = interval
        self.keyframes = keyframes
    }

    /// Drawn height (shape kept, at least 1 pixel).
    public var height: Int {
        guard imageWidth > 0 else { return 1 }
        return max(1, Int((Double(width) * Double(imageHeight) / Double(imageWidth)).rounded()))
    }
}

/// A blurred rectangle (license plates, faces) in output pixels and output time (decision D29).
public struct BlurRegion: Sendable, Hashable, Codable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    /// 1 light, 2 medium, 3 strong.
    public var strength: Int
    /// Output time range, or `nil` for the whole output.
    public var interval: TimeRange?
    public var keyframes: [LayerKey]

    public static let strengthRange = 1...3
    public static let minimumSide = 8

    public init(x: Int, y: Int, width: Int, height: Int, strength: Int = 2, interval: TimeRange? = nil, keyframes: [LayerKey] = []) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.strength = strength
        self.interval = interval
        self.keyframes = keyframes
    }

    /// The centered quarter of a `width` × `height` picture: the starting rectangle.
    public static func centered(width: Int, height: Int) -> BlurRegion {
        BlurRegion(x: width / 4, y: height / 4, width: max(width / 2, minimumSide), height: max(height / 2, minimumSide))
    }

    /// FFmpeg 9 requires the radius to be strictly below half the smaller chroma side.
    public var radius: Int { max(1, min(strength * 10, min(width, height) / 4 - 1)) }
}

/// One planned layer over the output, in order: captions are rendered assets, images are inputs.
public struct OverlayLayer: Sendable, Hashable, Codable {
    public enum Content: Sendable, Hashable, Codable {
        /// Caption `index` of the recipe, rendered as a full-frame transparent PNG.
        case caption(index: Int)
        case image(source: SourceIdentity)
    }

    public var content: Content
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var opacity: Double
    public var interval: TimeRange?
    /// Captions and fixed images have no position keys.
    public var keyframes: [LayerKey]? = nil
}

/// Burned-in subtitles: staged by the attempt as `subtitles.<ext>` (and attached fonts beside
/// them), drawn at source time before segments are selected (section 6.3 step 3).
public struct BurnInPlan: Sendable, Hashable, Codable {
    /// The staged file's format, which its name records (`subtitles.ass`, `.vtt`, or `.srt`).
    public enum Format: Sendable, Hashable {
        case ass, webvtt, srt

        /// ASS and SSA stay ASS, WebVTT stays WebVTT, and every other text format becomes SRT.
        public init(codec: String) {
            self = SubtitleChoice.isASS(codec) ? .ass : codec == "webvtt" ? .webvtt : .srt
        }

        public var fileExtension: String {
            switch self {
            case .ass: "ass"
            case .webvtt: "vtt"
            case .srt: "srt"
            }
        }

        /// FFmpeg's codec and muxer name.
        public var ffmpegName: String {
            switch self {
            case .ass: "ass"
            case .webvtt: "webvtt"
            case .srt: "srt"
            }
        }
    }

    public var source: SubtitleChoice.Source
    /// Generated staged name, relative to the attempt's working directory.
    public var stagedName: String
    /// Attachment streams of the source (fonts) extracted beside the staged subtitles as
    /// `font-<n>.ttf` and given to libass; never installed anywhere.
    public var fontAttachments: [Int]
    public var usesAttachedFonts: Bool { !fontAttachments.isEmpty }
    /// Derived from `stagedName`, so the saved JSON stays the same.
    public var format: Format { stagedName.hasSuffix(".ass") ? .ass : stagedName.hasSuffix(".vtt") ? .webvtt : .srt }
    /// Leading entries of the video filters that normalize the picture (square pixels and the
    /// source orientation); subtitles are drawn after them, on the upright picture.
    public var normalizationFilterCount: Int
}

/// Where auxiliary files are at execution time (prepared per attempt or per preview).
public struct AuxiliaryAssets: Sendable, Hashable {
    /// Rendered caption PNGs, by caption index.
    public var captions: [Int: String]
    /// The private directory holding staged subtitles and fonts (process working directory).
    public var workingDirectory: String?

    public init(captions: [Int: String] = [:], workingDirectory: String? = nil) {
        self.captions = captions
        self.workingDirectory = workingDirectory
    }

    public static let none = AuxiliaryAssets()
}
