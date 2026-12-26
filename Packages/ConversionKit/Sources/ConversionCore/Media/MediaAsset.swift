/// Identity of a local file at inspection time (specification section 6.1). A plan is only
/// valid for the exact file it was built from; any change requires reinspection.
public struct SourceIdentity: Sendable, Hashable, Codable {
    /// Path as chosen by the person.
    public var path: String
    /// Symlink-resolved path (aliases are compared on this and on device/inode).
    public var resolvedPath: String
    public var device: UInt64
    public var inode: UInt64
    public var size: Int64
    public var modificationTimeNanoseconds: Int64

    public init(path: String, resolvedPath: String, device: UInt64, inode: UInt64, size: Int64, modificationTimeNanoseconds: Int64) {
        self.path = path
        self.resolvedPath = resolvedPath
        self.device = device
        self.inode = inode
        self.size = size
        self.modificationTimeNanoseconds = modificationTimeNanoseconds
    }

    /// Same file contents identity (not merely the same name).
    public func sameFile(as other: SourceIdentity) -> Bool {
        device == other.device && inode == other.inode && size == other.size
            && modificationTimeNanoseconds == other.modificationTimeNanoseconds
    }

    public var fileName: String { OutputNaming.fileName(ofPath: path) }
}

/// An inspected, immutable media file.
public struct MediaAsset: Sendable, Hashable, Codable, Identifiable {
    public struct Container: Sendable, Hashable, Codable {
        /// FFprobe demuxer names, e.g. `["mov", "mp4", "m4a", "3gp", "3g2", "mj2"]`.
        public var formatNames: [String]
        public var duration: MediaTime?
        public var startTime: MediaTime?
        public var bitRate: Int64?
        public var title: String?
        /// When the recording was made: the `creation_time` tag (ISO 8601), or the file's
        /// creation date when the tag is missing. Written to every export (D32).
        public var creationTime: String? = nil
    }

    public struct Chapter: Sendable, Hashable, Codable {
        public var start: MediaTime?
        public var end: MediaTime?
        public var title: String?
    }

    public var id: String
    public var source: SourceIdentity
    public var container: Container
    public var streams: [MediaStream]
    public var chapters: [Chapter]
    /// Inspection findings: unknown values, unsupported characteristics, omitted streams.
    public var notes: [ValidationIssue]

    public func stream(at index: Int) -> MediaStream? { streams.first { $0.index == index } }

    /// Same media apart from where the file lives: container, timing, chapters, and every
    /// stream. Relinking a queued job accepts only this (M6); anything else needs a new plan.
    public func hasSameMedia(as other: MediaAsset) -> Bool {
        container.formatNames == other.container.formatNames && container.duration == other.container.duration
            && container.startTime == other.container.startTime && streams == other.streams && chapters == other.chapters
    }

    /// Video streams that carry moving pictures (attached artwork excluded).
    public var videoStreams: [MediaStream] { streams.filter { $0.kind == .video && !$0.isAttachedPicture } }
    public var audioStreams: [MediaStream] { streams.filter { $0.kind == .audio } }
    public var subtitleStreams: [MediaStream] { streams.filter { $0.kind == .subtitle } }

    /// Best known duration: container duration, else the longest stream duration.
    public var duration: MediaTime? {
        container.duration ?? streams.compactMap(\.duration).max()
    }
}

public struct MediaStream: Sendable, Hashable, Codable, Identifiable {
    public enum Kind: String, Sendable, Hashable, Codable {
        case video, audio, subtitle, data, attachment, unknown
    }

    public var index: Int
    public var kind: Kind
    public var codecName: String?
    public var profile: String?
    public var timeBase: Rational?
    public var startTime: MediaTime?
    public var duration: MediaTime?
    public var frameCount: Int64?
    public var isDefault: Bool
    public var isAttachedPicture: Bool
    public var isForced: Bool
    public var language: String?
    public var title: String?
    public var video: VideoProperties?
    public var audio: AudioProperties?
    public var subtitle: SubtitleProperties?
    /// Bits per second as the container reports it (Matroska: the `BPS` statistics tag); `nil`
    /// when unknown. Shown in File Info only; nothing is planned from it.
    public var bitRate: Int64? = nil

    public var id: Int { index }

    /// The codec's display name, or "unknown" when FFprobe did not name one.
    public var codecDisplayName: String { codecName.map { CodecID(rawValue: $0).displayName } ?? "unknown" }
}

public struct VideoProperties: Sendable, Hashable, Codable {
    public enum DynamicRange: String, Sendable, Hashable, Codable {
        /// Explicit SDR transfer (bt709, bt601, sRGB…).
        case sdr
        /// No transfer characteristic tagged; treated as SDR but never retagged as such.
        case unspecified
        case hdrPQ
        case hdrHLG
    }

    /// How the stored picture must be turned to display upright. Mirrored or non-right-angle
    /// display matrices are not supported in v1 and are reported, not guessed.
    public enum Orientation: Sendable, Hashable, Codable {
        case upright
        case rotatedClockwise(degrees: Int)
        case unsupported(description: String)

        public var swapsDimensions: Bool {
            if case .rotatedClockwise(let degrees) = self { degrees == 90 || degrees == 270 } else { false }
        }
    }

    /// Whether frame timing was confirmed constant. Container headers alone cannot prove CFR:
    /// Matroska reports the nominal rate for variable content (M0 finding).
    public enum FrameTiming: Sendable, Hashable, Codable {
        case constant(Rational)
        /// Frame count contradicts duration × rate.
        case variable(nominal: Rational?)
        /// Not enough information to tell; timing is preserved either way.
        case unverified(nominal: Rational?)

        public var nominalRate: Rational? {
            switch self {
            case .constant(let rate): rate
            case .variable(let rate), .unverified(let rate): rate
            }
        }
    }

    public var width: Int
    public var height: Int
    /// 1/1 when the stream reports none or `0:1`.
    public var sampleAspectRatio: Rational
    public var pixelFormat: String?
    public var bitDepth: Int?
    public var hasAlpha: Bool
    public var frameTiming: FrameTiming
    public var orientation: Orientation
    /// The source carries a display matrix (even an identity one) that the planner must neutralize.
    public var hasDisplayMatrix: Bool
    public var colorPrimaries: String?
    public var colorTransfer: String?
    public var colorSpace: String?
    public var colorRange: String?
    public var dynamicRange: DynamicRange
    public var fieldOrder: String?
    public var dolbyVision: DolbyVision? = nil
    /// Found in the first frame (`MediaInspector`); `nil` when not looked for or unknown.
    public var hasHDR10Plus: Bool? = nil

    /// Square-pixel size before orientation (width scaled by SAR; height unchanged).
    public var squarePixelSize: (width: Int, height: Int) {
        guard sampleAspectRatio != .one else { return (width, height) }
        // Int128 and clamping: an absurd probed aspect ratio can't trap; the planner's size limits
        // reject the result instead.
        let scaled = (Int128(width) * Int128(sampleAspectRatio.numerator) + Int128(sampleAspectRatio.denominator) / 2)
            / Int128(sampleAspectRatio.denominator)
        return (Int(clamping: scaled), height)
    }

    /// Upright, square-pixel display size.
    public var displaySize: (width: Int, height: Int) {
        let size = squarePixelSize
        return orientation.swapsDimensions ? (size.height, size.width) : size
    }

    /// PQ or HLG: kept as HDR in 10-bit or tone-mapped to SDR (decisions D41, D51).
    public var isHDR: Bool { dynamicRange == .hdrPQ || dynamicRange == .hdrHLG }

    public var isInterlaced: Bool {
        guard let fieldOrder else { return false }
        return ["tt", "bb", "tb", "bt"].contains(fieldOrder)
    }

    static func alpha(pixelFormat: String?) -> Bool {
        guard let format = pixelFormat?.lowercased() else { return false }
        return format.hasPrefix("yuva") || format.hasPrefix("gbrap") || format.hasPrefix("ya")
            || ["rgba", "bgra", "argb", "abgr", "rgba64", "bgra64"].contains(where: { format.hasPrefix($0) })
    }
}

public struct AudioProperties: Sendable, Hashable, Codable {
    public var channels: Int?
    public var channelLayout: String?
    public var sampleRate: Int?
    public var sampleFormat: String?
}

public struct SubtitleProperties: Sendable, Hashable, Codable {
    /// Picture-based subtitles (PGS, VobSub, DVB) cannot be converted to text and are not
    /// burned in by v1 (decision D10).
    public var isBitmap: Bool

    static let bitmapCodecs: Set<String> = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub", "dvb_teletext"]
}

/// Default stream choice (specification section 6.1): the first default-flagged eligible stream,
/// otherwise the first eligible stream. Attached pictures are never chosen as video.
public enum StreamSelection {
    public static func defaultVideo(in asset: MediaAsset) -> MediaStream? {
        let candidates = asset.videoStreams
        return candidates.first(where: \.isDefault) ?? candidates.first
    }

    public static func defaultAudio(in asset: MediaAsset) -> MediaStream? {
        let candidates = asset.audioStreams
        return candidates.first(where: \.isDefault) ?? candidates.first
    }
}
