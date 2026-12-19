/// The basic edits for one draft (specification sections 6.2, 6.3, M5): a single trim range,
/// crop, user rotation and flips, resize, and an explicit frame-rate choice. Values are typed;
/// there is no raw filter text. The planner compiles them in the canonical order of section 6.3.
///
/// Coordinate spaces:
/// - `trim` is in normalized source presentation time: 0 is the container start, the origin
///   FFmpeg uses for input seeking and that every selected stream shares.
/// - `crop` is in integer pixels of the upright, square-pixel source picture (source display
///   matrix and sample aspect ratio already applied), before user rotation and resize.
/// - `resize` is the size after crop and user rotation, before encoder alignment.
public struct EditRecipe: Sendable, Hashable, Codable {
    public var trim: TimeRange?
    public var crop: CropRect?
    public var rotation: UserRotation
    /// Mirror left↔right, applied after rotation (as the person sees the rotated picture).
    public var flipHorizontal: Bool
    /// Mirror top↔bottom, applied after rotation.
    public var flipVertical: Bool
    public var resize: ResizeChoice
    public var frameRate: FrameRateChoice

    // MARK: M8

    /// Two or more ordered source ranges, concatenated in this order (repeats and overlaps are
    /// intentional). Empty: the single `trim` (or the whole source) is the timeline. Never both.
    public var segments: [TimeRange] = []
    /// Playback speed of the assembled timeline. Not a frame-rate conversion.
    public var speed: PlaybackSpeed = .normal
    /// Source audio under a speed change: kept at its pitch (default) or left out.
    public var speedAudio: SpeedAudio = .preservePitch
    public var reverse = false
    /// Reverse the source audio too (default); otherwise it is left out.
    public var reverseAudio = true
    public var deinterlace = false
    public var denoise: Denoise = .off
    /// Explicit SDR full/limited range conversion: changes samples and the range tag together.
    public var rangeConversion: RangeConversion = .keep
    /// Tone-map an HDR source to SDR (D41); without it HDR can't be converted. Ignored for SDR
    /// sources and audio-only formats, so it is not a picture edit there.
    public var toneMapHDR = false
    /// Fades inside the output duration (they never extend it).
    public var fadeIn: MediaTime?
    public var fadeOut: MediaTime?
    /// Fade the audio with the picture (default on).
    public var fadeAudio = true
    public var replacementAudio: ReplacementAudio?

    // MARK: M9

    /// Text subtitles to carry as a track or burn in; `nil`: none (never copied implicitly).
    public var subtitles: SubtitleChoice?
    /// Captions over the output, drawn in list order.
    public var captions: [Caption] = []
    /// Image overlays over the output, drawn after the captions.
    public var overlays: [ImageOverlay] = []
    /// Blurred rectangles, drawn before captions and images (decision D29).
    public var blurs: [BlurRegion] = []
    /// Single-pass `loudnorm` on the output audio (decision D29).
    public var normalizeLoudness = false

    // MARK: D34

    /// Whole other videos played after this one's segments, in order.
    public var joinedClips: [JoinedClip] = []

    public init(trim: TimeRange? = nil, crop: CropRect? = nil, rotation: UserRotation = .none,
                flipHorizontal: Bool = false, flipVertical: Bool = false,
                resize: ResizeChoice = .original, frameRate: FrameRateChoice = .preserve) {
        self.trim = trim
        self.crop = crop
        self.rotation = rotation
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        self.resize = resize
        self.frameRate = frameRate
    }

    public static let none = EditRecipe()

    public var isEmpty: Bool { self == .none }

    /// Edits that need the timeline filter graph (M8): several segments, speed, reverse, fades,
    /// replacement audio, layers, blurs, or loudness. Per-frame effects (deinterlace, denoise,
    /// range) do not.
    public var changesTimeline: Bool {
        segments.count >= 2 || speed != .normal || reverse || fadeIn != nil || fadeOut != nil || replacementAudio != nil
            || !captions.isEmpty || !overlays.isEmpty || subtitles?.mode == .burnIn || !blurs.isEmpty || normalizeLoudness
            || !joinedClips.isEmpty
    }

    /// Edits only the picture shows, which audio-only formats can't carry (D36).
    public var changesPicture: Bool {
        crop != nil || rotation != .none || flipHorizontal || flipVertical || resize != .original || frameRate != .preserve
            || deinterlace || denoise != .off || rangeConversion != .keep || subtitles != nil
            || !captions.isEmpty || !overlays.isEmpty || !blurs.isEmpty
    }

    /// Edits that change which source times reach the output (soft subtitle tracks need none).
    public var changesTiming: Bool {
        trim != nil || !segments.isEmpty || speed != .normal || reverse || replacementAudio != nil || !joinedClips.isEmpty
    }

    /// The ordered source ranges this recipe reads (one for a trim, none for the whole source).
    public var ranges: [TimeRange] {
        segments.isEmpty ? (trim.map { [$0] } ?? []) : segments
    }

    public enum Layer: Sendable, Hashable {
        case blur(Int), image(Int), caption(Int)
    }

    public func shownRange(of layer: Layer, duration: MediaTime) -> TimeRange? {
        let interval: TimeRange?
        switch layer {
        case .blur(let index):
            guard blurs.indices.contains(index) else { return nil }
            interval = blurs[index].interval
        case .image(let index):
            guard overlays.indices.contains(index) else { return nil }
            interval = overlays[index].interval
        case .caption(let index):
            guard captions.indices.contains(index) else { return nil }
            interval = captions[index].interval
        }
        return interval ?? TimeRange(start: .zero, end: duration)
    }

    public mutating func setShownRange(_ range: TimeRange, of layer: Layer) {
        switch layer {
        case .blur(let index): if blurs.indices.contains(index) { blurs[index].interval = range }
        case .image(let index): if overlays.indices.contains(index) { overlays[index].interval = range }
        case .caption(let index): if captions.indices.contains(index) { captions[index].interval = range }
        }
    }

    /// Keep both halves at least one frame long. A timed layer and a whole-output layer
    /// use the same bounds once the output duration is known.
    public func splitting(_ layer: Layer, at time: MediaTime, duration: MediaTime, frame: MediaTime) -> EditRecipe? {
        guard let range = shownRange(of: layer, duration: duration), time > range.start, time < range.end,
              let before = TimeRange(start: range.start, end: time), before.duration >= frame,
              let after = TimeRange(start: time, end: range.end), after.duration >= frame else { return nil }
        var result = self
        result.setShownRange(before, of: layer)
        switch layer {
        case .blur(let index): result.blurs.insert(blurs[index], at: index + 1)
        case .image(let index): result.overlays.insert(overlays[index], at: index + 1)
        case .caption(let index): result.captions.insert(captions[index], at: index + 1)
        }
        result.setShownRange(after, of: layer.following)
        return result
    }
}

extension EditRecipe.Layer {
    /// The largest keyed top-left corner. A blur stays inside the picture, as its crop must; an
    /// image may hang off the right and bottom edges, as an unkeyed one may. `TimelineGraph`
    /// writes the same limits (`main_w-overlay_w` for blurs, `main_w-1` for images).
    public func maxPosition(width: Int, height: Int, frameWidth: Int, frameHeight: Int) -> (x: Int, y: Int) {
        if case .blur = self { (frameWidth - width, frameHeight - height) } else { (frameWidth - 1, frameHeight - 1) }
    }

    public var following: Self {
        switch self {
        case .blur(let index): .blur(index + 1)
        case .image(let index): .image(index + 1)
        case .caption(let index): .caption(index + 1)
        }
    }
}

/// Offered playback speeds (exact rationals; section 6.3 step 5).
public struct PlaybackSpeed: Sendable, Hashable, Codable {
    public var rate: Rational

    public init(_ rate: Rational) { self.rate = rate }

    public static let normal = PlaybackSpeed(.one)
    public static let offered: [PlaybackSpeed] = [(1, 4), (1, 2), (3, 4), (1, 1), (5, 4), (3, 2), (2, 1), (3, 1), (4, 1)]
        .map { PlaybackSpeed(Rational($0.0, $0.1)!) }

    public var label: String {
        let value = Double(rate.numerator) / Double(rate.denominator)
        return value.compactText + "×"
    }
}

public enum SpeedAudio: String, Sendable, Hashable, Codable, CaseIterable {
    /// `atempo`: same pitch at the new speed.
    case preservePitch
    /// Leave the source audio out.
    case mute
}

public enum Denoise: String, Sendable, Hashable, Codable, CaseIterable {
    case off, light, medium, strong
}

public enum RangeConversion: String, Sendable, Hashable, Codable, CaseIterable {
    case keep
    /// Full (0–255, "pc") to limited (16–235, "tv").
    case fullToLimited
    /// Limited to full.
    case limitedToFull
}

/// What happens when replacement audio and the edited video differ in length (section 6.3).
public enum AudioDurationPolicy: String, Sendable, Hashable, Codable, CaseIterable {
    /// Trim longer audio, pad shorter audio with silence: the video's length.
    case fitToVideo
    /// Repeat the fully edited video, then trim to the audio's length.
    case loopVideo
    /// The audio's length: hold the last frame if the audio is longer, trim the video if shorter.
    case keepAudioLength
}

/// A separately inspected audio file replacing the source audio (M8).
/// A whole video played after the edited one's segments (D34): its default video track and,
/// if it has one, its default audio track. It keeps the facts the compiler checks, so joining
/// is planned without the other file's asset.
public struct JoinedClip: Sendable, Hashable, Codable {
    public var source: SourceIdentity
    public var videoStreamIndex: Int
    public var video: VideoProperties
    /// `nil` when the file has no sound: it is joined with silence.
    public var audioStreamIndex: Int?
    public var duration: MediaTime

    /// `nil` without a video track or a known length.
    public init?(_ asset: MediaAsset) {
        guard let stream = StreamSelection.defaultVideo(in: asset), let video = stream.video,
              let duration = asset.duration, duration.isPositive else { return nil }
        source = asset.source
        videoStreamIndex = stream.index
        self.video = video
        audioStreamIndex = StreamSelection.defaultAudio(in: asset)?.index
        self.duration = duration
    }
}

public struct ReplacementAudio: Sendable, Hashable, Codable {
    public var source: SourceIdentity
    public var streamIndex: Int
    public var codecName: String?
    public var channels: Int?
    public var duration: MediaTime
    public var policy: AudioDurationPolicy

    public init(source: SourceIdentity, streamIndex: Int, codecName: String?, channels: Int?, duration: MediaTime, policy: AudioDurationPolicy) {
        self.source = source
        self.streamIndex = streamIndex
        self.codecName = codecName
        self.channels = channels
        self.duration = duration
        self.policy = policy
    }
}

/// An integer pixel rectangle in the upright, square-pixel source picture.
public struct CropRect: Sendable, Hashable, Codable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static func full(width: Int, height: Int) -> CropRect {
        CropRect(x: 0, y: 0, width: width, height: height)
    }

    /// Whether the rectangle lies inside a `width × height` picture and is at least `minimum` on each side.
    public func fits(width boundsWidth: Int, height boundsHeight: Int, minimum: Int = CropRect.minimumSide) -> Bool {
        x >= 0 && y >= 0 && width >= minimum && height >= minimum
            && x <= boundsWidth - width && y <= boundsHeight - height
    }

    public func isFullFrame(width boundsWidth: Int, height boundsHeight: Int) -> Bool {
        self == .full(width: boundsWidth, height: boundsHeight)
    }

    /// Smallest crop side accepted (tiny crops cannot be encoded meaningfully).
    public static let minimumSide = 16
}

/// User rotation, clockwise, in quarter turns. Applied after crop.
public enum UserRotation: Int, Sendable, Hashable, Codable, CaseIterable {
    case none = 0
    case clockwise90 = 90
    case upsideDown = 180
    case counterClockwise90 = 270

    public var swapsDimensions: Bool { self == .clockwise90 || self == .counterClockwise90 }

    /// One quarter turn clockwise ("Rotate Right").
    public var turnedRight: UserRotation { UserRotation(rawValue: (rawValue + 90) % 360)! }
    /// One quarter turn counterclockwise ("Rotate Left").
    public var turnedLeft: UserRotation { UserRotation(rawValue: (rawValue + 270) % 360)! }
}

/// The requested picture size after crop and rotation. Aspect lock is part of the value: a
/// locked size names one side and derives the other from the current crop and rotation, so a
/// later crop change keeps the shape instead of distorting it.
public enum ResizeChoice: Sendable, Hashable, Codable {
    case original
    /// Height follows the picture's aspect (aspect locked).
    case width(Int)
    /// Width follows the picture's aspect (aspect locked).
    case height(Int)
    /// Both sides fixed (aspect unlocked); the picture may be stretched.
    case exact(width: Int, height: Int)
    /// A common "p" size (D37): the shorter side, whichever way the picture faces (aspect locked).
    case shortSide(Int)

    public var isAspectLocked: Bool {
        if case .exact = self { false } else { true }
    }

    /// The requested size for a picture of `width × height` (after crop and rotation).
    /// Derived sides round to the nearest pixel.
    public func size(forWidth width: Int, height: Int) -> (width: Int, height: Int) {
        switch self {
        case .original:
            return (width, height)
        case .width(let target):
            return (target, Self.scaled(target, by: height, over: width))
        case .height(let target):
            return (Self.scaled(target, by: width, over: height), target)
        case .exact(let w, let h):
            return (w, h)
        case .shortSide(let target):
            return width >= height ? Self.height(target).size(forWidth: width, height: height)
                : Self.width(target).size(forWidth: width, height: height)
        }
    }

    /// `value × numerator / denominator`, rounded to nearest; 0 for a nonpositive denominator.
    static func scaled(_ value: Int, by numerator: Int, over denominator: Int) -> Int {
        guard denominator > 0 else { return 0 }
        let product = Int64(value) * Int64(numerator)
        return Int((product * 2 + Int64(denominator)) / (Int64(denominator) * 2))
    }

    /// Largest side accepted for a requested size.
    public static let maximumSide = 8192

    /// Common "p" sizes, named by the picture's short side (1080p = 1920 × 1080 at 16:9,
    /// 1440 × 1080 at 4:3, 1080 × 1920 in portrait).
    public static let commonShortSides = [4320, 2160, 1440, 1080, 720, 540, 480, 360, 240, 144]

    /// The common short sides smaller than a `width × height` picture, largest first.
    public static func smallerPresets(forWidth width: Int, height: Int) -> [Int] {
        commonShortSides.filter { $0 < min(width, height) }
    }
}

/// Frame timing for the output (specification section 6.2). The default preserves source
/// timing; constant-frame-rate conversion is a separate explicit choice that may duplicate or
/// drop frames.
public enum FrameRateChoice: Sendable, Hashable, Codable {
    case preserve
    case constant(Rational)

    /// The rates offered for conversion; 10–15 fps keep GIFs small (D35).
    public static let offered: [Rational] = [
        Rational(10, 1)!, Rational(12, 1)!, Rational(15, 1)!, Rational(24000, 1001)!, Rational(24, 1)!, Rational(25, 1)!, Rational(30000, 1001)!,
        Rational(30, 1)!, Rational(50, 1)!, Rational(60000, 1001)!, Rational(60, 1)!,
    ]

    /// "29.97 fps", "30 fps".
    public static func label(_ rate: Rational) -> String {
        let hundredths = (rate.numerator * 100 + rate.denominator / 2) / rate.denominator
        let whole = hundredths / 100
        let fraction = hundredths % 100
        if fraction == 0 { return "\(whole) fps" }
        let digits = fraction % 10 == 0 ? "\(fraction / 10)" : (fraction < 10 ? "0\(fraction)" : "\(fraction)")
        return "\(whole).\(digits) fps"
    }
}
