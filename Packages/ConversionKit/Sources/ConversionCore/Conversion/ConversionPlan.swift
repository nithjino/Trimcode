/// One explicit, typed video filter step. Values are integers or fixed keywords, so no user text
/// ever reaches filtergraph syntax here. The escaping serializer for captions, subtitles, and
/// paths arrives with those features (M9, specification section 6.4).
public enum VideoFilter: Sendable, Hashable, Codable {
    /// Square-pixel normalization and resizing.
    case scale(width: Int, height: Int)
    case setSampleAspectRatioToSquare
    case transposeClockwise
    case transposeCounterClockwise
    case rotate180
    /// Exact integer crop (`exact=1`: chroma subsampling never moves the requested origin).
    case crop(x: Int, y: Int, width: Int, height: Int)
    case flipHorizontal
    case flipVertical
    /// Explicit constant-frame-rate conversion (duplicates or drops frames).
    case frameRate(Rational)
    /// Deinterlacing (M8): one output frame per input frame, field order from the stream.
    case deinterlace
    case denoise(Denoise)
    /// Explicit SDR range conversion (M8): the samples change; the output tag is set to match.
    case rangeConversion(RangeConversion)
    /// GIF's 256-color palette from the whole video, applied last (D35).
    case palette(colors: Int)
    /// HDR (BT.2020 PQ, or HLG when `hlg`) to SDR BT.709 limited range with the Hable curve
    /// (D41). zscale also sets the frames' color tags, so the encoder writes BT.709.
    case toneMapToSDR(hlg: Bool)
    /// Writes the BT.2020 PQ or HLG tags an HDR source leaves out (D51); samples don't change.
    case tagHDR(hlg: Bool)

    var graphSyntax: String {
        switch self {
        case .scale(let width, let height): "scale=\(width):\(height)"
        case .setSampleAspectRatioToSquare: "setsar=1"
        case .transposeClockwise: "transpose=clock"
        case .transposeCounterClockwise: "transpose=cclock"
        case .rotate180: "hflip,vflip"
        case .crop(let x, let y, let width, let height): "crop=\(width):\(height):\(x):\(y):exact=1"
        case .flipHorizontal: "hflip"
        case .flipVertical: "vflip"
        case .frameRate(let rate): "fps=\(rate.numerator)/\(rate.denominator)"
        case .deinterlace: "bwdif=mode=send_frame:parity=auto:deint=all"
        case .denoise(let level):
            switch level {
            case .off: "null"
            case .light: "hqdn3d=2:1.5:3:2.25"
            case .medium: "hqdn3d=4:3:6:4.5"
            case .strong: "hqdn3d=8:6:12:9"
            }
        case .rangeConversion(let conversion):
            switch conversion {
            case .keep: "null"
            case .fullToLimited: "scale=in_range=full:out_range=limited"
            case .limitedToFull: "scale=in_range=limited:out_range=full"
            }
        case .palette(let colors):
            "split[pal0][pal1];[pal0]palettegen=max_colors=\(colors):stats_mode=diff[pal2];[pal1][pal2]paletteuse=dither=bayer:bayer_scale=3"
        case .tagHDR(let hlg):
            "setparams=color_primaries=bt2020:color_trc=\(hlg ? "arib-std-b67" : "smpte2084"):colorspace=bt2020nc"
        case .toneMapToSDR(let hlg):
            "zscale=tin=\(hlg ? "arib-std-b67" : "smpte2084"):pin=bt2020:min=bt2020nc:t=linear:npl=100,format=gbrpf32le,"
                + "zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p10le"
        }
    }

    public static func chain(_ filters: [VideoFilter]) -> String {
        filters.map(\.graphSyntax).joined(separator: ",")
    }

    /// FFmpeg filters these steps need (checked against the capability listing).
    public var requiredFilter: String? {
        switch self {
        case .deinterlace: "bwdif"
        case .denoise(let level): level == .off ? nil : "hqdn3d"
        case .palette: "paletteuse"
        default: nil
        }
    }
}

extension [VideoFilter] {
    /// Spatial and per-frame filters, without the final frame-rate conversion and palette.
    public var spatial: [VideoFilter] {
        filter { switch $0 { case .frameRate, .palette: false; default: true } }
    }
    /// The GIF palette step, if any: always the very last.
    public var palette: VideoFilter? { last { if case .palette = $0 { true } else { false } } }
    /// The final frame-rate conversion, if any.
    public var frameRate: VideoFilter? { last { if case .frameRate = $0 { true } else { false } } }
}

/// What a verified output must look like (specification section 9.1, step 5).
public struct ExpectedOutput: Sendable, Hashable, Codable {
    public struct Video: Sendable, Hashable, Codable {
        public var codec: CodecID
        public var width: Int
        public var height: Int
        public var pixelFormat: String
        /// Stream copy keeps the source's pixel shape and display matrix; `nil` means the output
        /// must be upright with square pixels (every re-encode).
        public var copiedGeometry: CopiedGeometry?
        /// The range tag an explicit range conversion must produce ("tv" or "pc", M8).
        public var colorRange: String?
        /// HDR kept as HDR (D51): the transfer tag, and for a copy the Dolby Vision profile, that must survive.
        public var hdr: PlannedHDR? = nil
    }

    public struct CopiedGeometry: Sendable, Hashable, Codable {
        public var sampleAspectRatio: Rational
        public var orientation: VideoProperties.Orientation
    }

    public struct Audio: Sendable, Hashable, Codable {
        public var codec: CodecID
        public var channels: Int
    }

    public var container: ContainerID
    public var probeFormatName: String
    /// `nil` for audio-only formats (D36): the output must have no video stream.
    public var video: Video?
    /// `nil` means the output must have no audio stream.
    public var audio: Audio?
    /// `nil` when the source duration is unknown: structural validation only.
    public var duration: MediaTime?
    public var durationTolerance: MediaTime
    /// Target size (M7): a larger result is held back for the person to decide, never published
    /// as if it met the target.
    public var sizeLimitBytes: Int64?
    /// One soft subtitle track of this codec (M9); otherwise the output has no subtitles.
    public var subtitle: CodecID?
}

/// HDR carried into the output (D51). `nil` in a plan means SDR.
public struct PlannedHDR: Sendable, Hashable, Codable {
    /// `smpte2084` or `arib-std-b67`; `nil` for copied Dolby Vision without a transfer tag.
    public var transfer: String?
    /// The source's Dolby Vision profile: a stream copy keeps it, an encode leaves it out.
    public var dolbyVisionProfile: Int?
}

public struct PlannedVideo: Sendable, Hashable, Codable {
    public var streamIndex: Int
    public var encoder: EncoderID
    public var codec: CodecID
    public var rateControl: RateControl
    public var speed: String
    public var pixelFormat: String
    public var filters: [VideoFilter]
    /// Neutralize the source display matrix (it is applied by `filters` instead).
    public var clearsDisplayMatrix: Bool
    public var width: Int
    public var height: Int
    /// Target size (M7): the bitrate budget, encoded in two passes.
    public var budget: SizeBudget?
    /// Output range tag written after an explicit range conversion (M8).
    public var colorRange: String?
    public var hdr: PlannedHDR? = nil

    /// Stream copy: the source video is kept as it is (no filters, no re-encode).
    public var isCopy: Bool { encoder == .copy }
    public var passCount: Int { budget == nil ? 1 : 2 }
}

public struct PlannedAudio: Sendable, Hashable, Codable {
    public var streamIndex: Int
    public var encoder: EncoderID
    public var codec: CodecID
    /// `nil` for lossless or uncompressed audio.
    public var bitrate: Int?
    public var channels: Int

    public var isCopy: Bool { encoder == .copy }
}

/// A soft subtitle track (M9): the chosen text stream converted to the container's codec.
public struct PlannedSubtitle: Sendable, Hashable, Codable {
    public var source: SubtitleChoice.Source
    public var codec: CodecID
}

public struct OmittedStream: Sendable, Hashable, Codable {
    public var index: Int
    public var kind: MediaStream.Kind
    public var reason: String
}

/// A frozen, immutable snapshot of what will be executed (specification sections 7.2, 9.2).
/// It holds values only: no reference to the draft, so later draft edits cannot change it.
public struct ConversionPlan: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public let draftRevision: Int
    public let sourceAssetID: String
    public let source: SourceIdentity
    public let toolchain: ToolchainFingerprint
    /// The preset the settings match exactly, or `nil` for custom settings.
    public let presetID: PresetID?
    public let container: ContainerProfile
    /// `nil` for audio-only formats (D36): the picture is left out.
    public let video: PlannedVideo?
    public let audio: PlannedAudio?
    public let omitted: [OmittedStream]
    /// The edits as requested (for display) and the source range read (`nil` = whole source).
    public let edits: EditRecipe
    public let trim: TimeRange?
    /// The M8 timeline (segments, speed, reverse, fades, replacement audio), or `nil` for the
    /// simple single-range path.
    public let timeline: TimelinePlan?
    /// A soft subtitle track, or `nil` (burned-in subtitles are part of the timeline).
    public let subtitle: PlannedSubtitle?
    /// Requested name with the canonical extension; the final name is reserved per attempt.
    public let outputDirectory: String
    public let outputFileName: String
    /// Explicit title written as metadata; other source metadata is stripped, except the
    /// recording date (D32).
    public let title: String?
    /// The source's recording date (ISO 8601), written as `creation_time`.
    public let creationTime: String?
    public let expected: ExpectedOutput
    /// Non-blocking findings shown before queuing (rounding, downmix, omissions…).
    public let notes: [ValidationIssue]

    /// "MKV · HEVC · AAC", "… · no audio", or "M4A · AAC" (specification section 4.2).
    public var summary: String {
        ([container.displayName] + (video.map { [$0.codec.displayName + ($0.isCopy ? " (kept)" : "")] } ?? [])
         + [audio.map { $0.codec.displayName + ($0.isCopy ? " (kept)" : "") } ?? "no audio"]).joined(separator: " · ")
    }
}

extension ConversionPlan {
    /// The same plan reading the same file at a new path (a moved or renamed source, found
    /// through its bookmark or chosen by the person). Only an identical file qualifies — same
    /// device, inode, size, and modification time — so nothing that was validated changes.
    /// A different or modified file needs reinspection and a new plan instead.
    public func relocated(to identity: SourceIdentity) -> ConversionPlan? {
        guard identity.sameFile(as: source) else { return nil }
        return ConversionPlan(id: id, draftRevision: draftRevision, sourceAssetID: sourceAssetID, source: identity,
                              toolchain: toolchain, presetID: presetID, container: container, video: video, audio: audio,
                              omitted: omitted, edits: edits, trim: trim, timeline: timeline, subtitle: subtitle, outputDirectory: outputDirectory,
                              outputFileName: outputFileName, title: title, creationTime: creationTime, expected: expected, notes: notes)
    }

    /// The same target-size plan with a smaller budget ("Retry Smaller" after an oversize
    /// result, M7). A new plan ID: it is a different encode, and retries never reuse statistics.
    public func retargeted(_ budget: SizeBudget, planID: String) -> ConversionPlan? {
        guard var video = self.video, video.budget != nil, budget.targetBytes == video.budget?.targetBytes else { return nil }
        video.budget = budget
        return ConversionPlan(id: planID, draftRevision: draftRevision, sourceAssetID: sourceAssetID, source: source,
                              toolchain: toolchain, presetID: presetID, container: container, video: video, audio: audio,
                              omitted: omitted, edits: edits, trim: trim, timeline: timeline, subtitle: subtitle, outputDirectory: outputDirectory,
                              outputFileName: outputFileName, title: title, creationTime: creationTime, expected: expected, notes: notes)
    }
}
