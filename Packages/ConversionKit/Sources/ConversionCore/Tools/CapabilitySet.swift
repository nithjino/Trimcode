/// What an FFmpeg build *lists*. Presence here is not proof that a conversion works
/// (specification section 5.1); runtime probes and fixtures decide usability later.
public struct CapabilitySet: Sendable, Hashable, Codable {
    /// What planning and Settings › Tools read (decision D23).
    public var encoders: Set<String>
    public var muxers: Set<String>
    public var filters: Set<String>

    public init(encoders: Set<String>, muxers: Set<String>, filters: Set<String>) {
        self.encoders = encoders
        self.muxers = muxers
        self.filters = filters
    }

    public func listsEncoder(_ name: String) -> Bool { encoders.contains(name) }
    public func listsMuxer(_ name: String) -> Bool { muxers.contains(name) }
    public func listsFilter(_ name: String) -> Bool { filters.contains(name) }
}

/// Curated names shown in Tools settings. Product profiles (M4) own the real allowlist.
public enum CuratedCapabilities {
    public static let encoders = Set(PresetRegistry.builtIn.flatMap { preset -> [String] in
        guard let container = ProfileRegistry.containers[preset.container] else { return [] }
        let video = container.audioOnly ? [] : [preset.video.encoder.rawValue]
        let audio = container.audioEncoders.isEmpty ? [] : [preset.audio.encoder.rawValue]
        return video + audio
    }).sorted()
    public static let filters = ["scale", "crop", "transpose", "trim", "atrim", "concat", "atempo", "subtitles", "overlay"]
}
