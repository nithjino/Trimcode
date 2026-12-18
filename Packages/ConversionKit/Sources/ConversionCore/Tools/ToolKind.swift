/// The two external executables the app requires. Neither ships with macOS or with the app.
public enum ToolKind: String, Sendable, Hashable, Codable, CaseIterable {
    case ffmpeg
    case ffprobe

    /// File name looked up inside candidate directories.
    public var executableName: String { rawValue }

    /// Name used in product copy.
    public var displayName: String {
        switch self {
        case .ffmpeg: "FFmpeg"
        case .ffprobe: "FFprobe"
        }
    }
}
