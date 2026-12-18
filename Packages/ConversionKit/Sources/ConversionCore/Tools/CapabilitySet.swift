/// What an FFmpeg build *lists*. Presence here is not proof that a conversion works
/// (specification section 5.1); runtime probes and fixtures decide usability later.
public struct CapabilitySet: Sendable, Hashable, Codable {
    public struct CodecEntry: Sendable, Hashable, Codable {
        public enum MediaType: String, Sendable, Hashable, Codable {
            case video, audio, subtitle, data, attachment, unknown
        }

        public var name: String
        public var mediaType: MediaType
        public var isExperimental: Bool
        /// Codec named in "(codec xyz)", or the entry name when no codec is named.
        public var codec: String
        public var description: String
    }

    /// What planning and Settings › Tools read (decision D23).
    public var encoders: [String: CodecEntry]
    public var muxers: Set<String>
    public var filters: Set<String>

    public init(encoders: [String: CodecEntry], muxers: Set<String>, filters: Set<String>) {
        self.encoders = encoders
        self.muxers = muxers
        self.filters = filters
    }

    public func listsEncoder(_ name: String) -> Bool { encoders[name] != nil }
    public func listsMuxer(_ name: String) -> Bool { muxers.contains(name) }
    public func listsFilter(_ name: String) -> Bool { filters.contains(name) }
}

/// Curated names shown in Tools settings. Product profiles (M4) own the real allowlist.
public enum CuratedCapabilities {
    public static let encoders = [
        "libx264", "h264_videotoolbox", "libx265", "hevc_videotoolbox", "libsvtav1",
        "libvpx", "libvpx-vp9", "prores_ks", "aac", "libopus", "libvorbis", "flac",
    ]
    public static let filters = ["scale", "crop", "transpose", "trim", "atrim", "concat", "atempo", "subtitles", "overlay"]
}
