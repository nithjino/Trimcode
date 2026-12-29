/// Which source audio to export.
public enum AudioChoice: Sendable, Hashable, Codable {
    case stream(index: Int)
    case none
}

/// Output audio channels (decision D21). Every v1 audio encoder holds at most two channels, so
/// `original` keeps a mono or stereo source as it is and mixes more channels down to stereo.
public enum AudioChannels: String, Sendable, Hashable, Codable, CaseIterable {
    case original, stereo, mono

    public var displayName: String {
        switch self {
        case .original: "Original"
        case .stereo: "Stereo"
        case .mono: "Mono"
        }
    }

    /// The output channel count for a source with `source` channels (unknown: stereo).
    public func count(source: Int?, maximum: Int) -> Int {
        switch self {
        case .original: max(1, min(source ?? 2, maximum))
        case .stereo: min(2, maximum)
        case .mono: 1
        }
    }
}

/// The editable intent for one source (specification section 7.2). Only `edit` changes it, and
/// every edit increments `revision`, which previews and plans use to reject stale results.
public struct ConversionDraft: Sendable, Hashable, Codable {
    /// The same values a preset holds, so a preset applies and compares field for field.
    public typealias VideoEncoding = Preset.Video
    public typealias AudioEncoding = Preset.Audio

    public struct Settings: Sendable, Hashable, Codable {
        /// The preset these settings started from; settings may since have been customized.
        public var presetID: PresetID?
        public var videoStreamIndex: Int?
        public var audio: AudioChoice
        public var container: ContainerID
        public var video: VideoEncoding
        public var audioEncoding: AudioEncoding
        /// Explicit title metadata; source metadata is otherwise stripped (section 5.3).
        public var title: String?
        /// Destination folder (absolute path).
        public var outputDirectory: String
        /// Requested file name; the planner normalizes its extension.
        public var outputFileName: String
        /// Trim, crop, rotation, resize, and frame rate (M5).
        public var edits: EditRecipe = .none

        /// True when the encoding settings equal the starting (built-in) preset's.
        public var matchesPreset: Bool {
            guard let presetID, let preset = PresetRegistry.preset(presetID) else { return false }
            return matches(preset)
        }

        /// True when the container and encoding settings equal `preset`'s (built-in or custom).
        public func matches(_ preset: Preset) -> Bool {
            container == preset.container && video == preset.video && audioEncoding == preset.audio
        }
    }

    public let sourceAssetID: String
    public private(set) var revision: Int
    public private(set) var settings: Settings

    public init(sourceAssetID: String, settings: Settings) {
        self.sourceAssetID = sourceAssetID
        self.revision = 1
        self.settings = settings
    }

    /// A draft with default stream choices and the default output name next to the source.
    public static func make(for asset: MediaAsset, preset: Preset = PresetRegistry.generalMP4, outputDirectory: String? = nil) -> ConversionDraft {
        let container = ProfileRegistry.containers[preset.container]
        let directory = outputDirectory ?? String(asset.source.path.split(separator: "/", omittingEmptySubsequences: false).dropLast().joined(separator: "/"))
        var settings = Settings(
            presetID: preset.id,
            videoStreamIndex: StreamSelection.defaultVideo(in: asset)?.index,
            audio: StreamSelection.defaultAudio(in: asset).map { .stream(index: $0.index) } ?? .none,
            container: preset.container,
            video: preset.video,
            audioEncoding: preset.audio,
            title: nil,
            outputDirectory: directory.isEmpty ? "/" : directory,
            outputFileName: OutputNaming.defaultFileName(sourceFileName: asset.source.fileName,
                                                         fileExtension: container?.fileExtension ?? "mp4")
        )
        settings.outputFileName = FormatChanges.fileName(settings.outputFileName, for: preset.container)
        return ConversionDraft(sourceAssetID: asset.id, settings: settings)
    }

    public mutating func edit(_ change: (inout Settings) -> Void) {
        let before = settings
        change(&settings)
        if settings != before { revision += 1 }
    }
}

extension ConversionDraft.Settings {
    /// The selected video stream and its properties, or `nil` when the selection is not a usable
    /// video stream (missing, another kind, or an attached picture).
    public func selectedVideo(in asset: MediaAsset) -> (stream: MediaStream, video: VideoProperties)? {
        guard let index = videoStreamIndex, let stream = asset.stream(at: index), stream.kind == .video,
              !stream.isAttachedPicture, let video = stream.video else { return nil }
        return (stream, video)
    }

    /// The selected source audio stream, or `nil` for no audio or a selection that is not audio.
    public func selectedAudio(in asset: MediaAsset) -> MediaStream? {
        guard case .stream(let index) = audio, let stream = asset.stream(at: index), stream.kind == .audio else { return nil }
        return stream
    }
}

/// Pure rules for changing format choices without leaving an invalid combination behind
/// (specification section 12, M4: "Changing format cannot leave an invalid codec/rate/pixel
/// setting queued"). Each function returns the adjusted settings and plain-language notes about
/// anything it had to change, which the inspector shows. The planner still blocks any invalid
/// combination, so these rules are a convenience, not the safety boundary.
public enum FormatChanges {
    /// One video's settings, copied to use on others (D52).
    public struct CopiedSettings: Sendable, Hashable {
        public var settings: ConversionDraft.Settings
        /// The picture they were made for: crop and range conversion depend on it.
        public var video: VideoProperties?

        public init(settings: ConversionDraft.Settings, asset: MediaAsset) {
            self.settings = settings
            video = settings.selectedVideo(in: asset)?.video
        }
    }

    public struct Result: Sendable, Hashable {
        public var settings: ConversionDraft.Settings
        public var changes: [String]
    }

    /// Applies a preset's container and encoding settings; streams, title, and destination stay.
    public static func apply(_ preset: Preset, to settings: ConversionDraft.Settings) -> ConversionDraft.Settings {
        var settings = settings
        settings.presetID = preset.id
        settings.container = preset.container
        settings.video = preset.video
        settings.audioEncoding = preset.audio
        settings.outputFileName = fileName(settings.outputFileName, for: preset.container)
        return settings
    }

    /// Switches container, replacing encoders the new container does not allow.
    public static func changeContainer(_ settings: ConversionDraft.Settings, to container: ContainerID,
                                       capabilities: CapabilitySet? = nil) -> Result {
        guard let profile = ProfileRegistry.containers[container] else { return Result(settings: settings, changes: []) }
        var settings = settings
        var changes: [String] = []
        settings.container = container
        settings.outputFileName = fileName(settings.outputFileName, for: container)
        // A kept (copied) stream stays kept; the planner explains if the new container can't hold it.
        if settings.video.encoder != .copy, !profile.videoEncoders.contains(settings.video.encoder),
           let replacement = preferred(profile.videoEncoders, capabilities: capabilities) {
            let before = ProfileRegistry.videoEncoders[settings.video.encoder]?.displayName ?? settings.video.encoder.rawValue
            let result = changeVideoEncoder(settings, to: replacement)
            settings = result.settings
            changes.append("\(profile.displayName) can't hold \(before) video, so the video codec is now \(ProfileRegistry.videoEncoders[replacement]?.displayName ?? replacement.rawValue).")
        }
        if settings.audioEncoding.encoder != .copy, !profile.audioEncoders.contains(settings.audioEncoding.encoder),
           let replacement = preferred(profile.audioEncoders, capabilities: capabilities) {
            let before = ProfileRegistry.audioEncoders[settings.audioEncoding.encoder]?.displayName ?? settings.audioEncoding.encoder.rawValue
            settings = changeAudioEncoder(settings, to: replacement).settings
            changes.append("\(profile.displayName) can't hold \(before) audio, so the audio codec is now \(ProfileRegistry.audioEncoders[replacement]?.displayName ?? replacement.rawValue).")
        }
        changes += burnInUnsupportedSubtitles(&settings)
        return Result(settings: settings, changes: changes)
    }

    /// Switches a subtitle track to Burn In when the format can't hold one; returns the note to show.
    public static func burnInUnsupportedSubtitles(_ settings: inout ConversionDraft.Settings) -> [String] {
        guard settings.edits.subtitles?.mode == .softTrack, SubtitleChoice.defaultMode(for: settings.container) == .burnIn else { return [] }
        settings.edits.subtitles?.mode = .burnIn
        let name = ProfileRegistry.containers[settings.container]?.displayName ?? settings.container.rawValue
        return ["\(name) can't hold a subtitle track, so the subtitles are now burned into the picture."]
    }

    /// Switches video encoder, keeping rate control and speed only when the new encoder supports them.
    public static func changeVideoEncoder(_ settings: ConversionDraft.Settings, to encoder: EncoderID) -> Result {
        if encoder == .copy {
            var settings = settings
            settings.video = .init(encoder: .copy, rateControl: .copy, speed: "default")
            guard settings.edits.toneMapHDR else { return Result(settings: settings, changes: []) }
            settings.edits.toneMapHDR = false
            return Result(settings: settings, changes: ["Convert to SDR was turned off, because the original video is kept as it is."])
        }
        guard let profile = ProfileRegistry.videoEncoders[encoder] else { return Result(settings: settings, changes: []) }
        var settings = settings
        var changes: [String] = []
        let previous = ProfileRegistry.videoEncoders[settings.video.encoder]
        settings.video.encoder = encoder
        // Rate settings never leak between encoder families (section 12, M7 acceptance): a quality
        // number means different things to x264, x265, libvpx, SVT-AV1, and ProRes (profile 2
        // must not become CRF 2), so quality resets whenever the family changes.
        let sameFamily = previous?.family == profile.family
        let keep: Bool = switch settings.video.rateControl {
        case .quality: sameFamily && profile.supports(settings.video.rateControl)
        case .averageBitrate: profile.supports(settings.video.rateControl)
        case .targetSize, .copy: false
        }
        if !keep {
            settings.video.rateControl = profile.defaultRateControl
            changes.append("Quality was reset to \(profile.displayName)'s default.")
        }
        if !profile.speeds.contains(where: { $0.value == settings.video.speed }) {
            settings.video.speed = profile.defaultSpeed
        }
        return Result(settings: settings, changes: changes)
    }

    /// Switches audio encoder, keeping the bitrate only when it is valid for the new encoder.
    public static func changeAudioEncoder(_ settings: ConversionDraft.Settings, to encoder: EncoderID) -> Result {
        if encoder == .copy {
            var settings = settings
            settings.audioEncoding.encoder = .copy
            settings.audioEncoding.bitrate = nil
            return Result(settings: settings, changes: [])
        }
        guard let profile = ProfileRegistry.audioEncoders[encoder] else { return Result(settings: settings, changes: []) }
        var settings = settings
        settings.audioEncoding.encoder = encoder
        if let range = profile.bitrates {
            if !(settings.audioEncoding.bitrate.map(range.contains) ?? false) { settings.audioEncoding.bitrate = profile.defaultBitrate }
        } else {
            settings.audioEncoding.bitrate = nil
        }
        return Result(settings: settings, changes: [])
    }

    /// Copied settings applied to another video (D52): the format, encoding, and edits that mean
    /// the same on any video. What belongs to one video stays the target's: its tracks, times
    /// (trim, segments, timed layers), subtitles, replacement audio, joined videos, blurs, name,
    /// title, and folder. Crop needs the same picture size, and an HDR choice an HDR video.
    public static func paste(_ copied: CopiedSettings, onto settings: ConversionDraft.Settings, asset: MediaAsset) -> ConversionDraft.Settings {
        let source = copied.settings
        var settings = settings
        settings.presetID = source.presetID
        settings.container = source.container
        settings.video = source.video
        settings.audioEncoding = source.audioEncoding
        settings.outputFileName = fileName(settings.outputFileName, for: source.container)
        if source.audio == .none {
            settings.audio = .none
        } else if settings.audio == .none, let audio = StreamSelection.defaultAudio(in: asset) {
            settings.audio = .stream(index: audio.index)
        }

        let video = settings.selectedVideo(in: asset)?.video
        var edits = settings.edits
        edits.rotation = source.edits.rotation
        edits.flipHorizontal = source.edits.flipHorizontal
        edits.flipVertical = source.edits.flipVertical
        edits.resize = source.edits.resize
        edits.frameRate = source.edits.frameRate
        edits.speed = source.edits.speed
        edits.speedAudio = source.edits.speedAudio
        edits.reverse = source.edits.reverse
        edits.reverseAudio = source.edits.reverseAudio
        edits.deinterlace = source.edits.deinterlace
        edits.denoise = source.edits.denoise
        edits.fadeIn = source.edits.fadeIn
        edits.fadeOut = source.edits.fadeOut
        edits.fadeAudio = source.edits.fadeAudio
        edits.normalizeLoudness = source.edits.normalizeLoudness
        edits.captions = source.edits.captions.filter { $0.interval == nil }
        edits.overlays = source.edits.overlays.filter { $0.interval == nil && $0.keyframes.isEmpty }
        edits.toneMapHDR = source.edits.toneMapHDR && video?.isHDR == true
        if let video, let from = copied.video, video.displaySize == from.displaySize { edits.crop = source.edits.crop }
        if video?.colorRange == copied.video?.colorRange { edits.rangeConversion = source.edits.rangeConversion }
        settings.edits = edits
        return settings
    }

    /// The explicit software retry after a hardware encoder failed (M7, section 8.2): the
    /// software equivalent with the same bitrate when it allows it, otherwise its default.
    /// `nil` when the encoder is not hardware. Never applied without the person asking.
    public static func softwareFallback(_ settings: ConversionDraft.Settings) -> Result? {
        guard let profile = ProfileRegistry.videoEncoders[settings.video.encoder], profile.isHardware,
              let software = profile.softwareEquivalent else { return nil }
        var result = changeVideoEncoder(settings, to: software)
        if case .averageBitrate = settings.video.rateControl,
           ProfileRegistry.videoEncoders[software]?.supports(settings.video.rateControl) == true {
            result.settings.video.rateControl = settings.video.rateControl
            result.changes = []
        }
        result.settings.presetID = nil
        return result
    }

    /// Replaces the file name's extension with the container's.
    public static func fileName(_ name: String, for container: ContainerID) -> String {
        guard let ext = ProfileRegistry.containers[container]?.fileExtension else { return name }
        return OutputNaming.normalizedFileName(name, fileExtension: ext).name ?? name
    }

    /// First allowed encoder this FFmpeg lists (or the first allowed when listings are unknown).
    static func preferred(_ encoders: [EncoderID], capabilities: CapabilitySet?) -> EncoderID? {
        guard let capabilities else { return encoders.first }
        return encoders.first { capabilities.listsEncoder($0.rawValue) } ?? encoders.first
    }
}
