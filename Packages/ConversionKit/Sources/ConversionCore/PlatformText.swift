/// The words in shared messages that differ between the Mac and Linux apps.
public enum PlatformText {
    #if os(Linux)
    public static let computer = "computer"
    public static let system = "Linux"
    public static let systemDisk = "system disk"
    public static let supportFolder = "data folder"
    public static let processor = "this computer's processor"
    /// Stock Fedora has `ffmpeg-free`, which has no H.264 (x264) or HEVC (x265) encoder.
    public static let installFFmpeg = "Install FFmpeg from RPM Fusion: “sudo dnf install ffmpeg”, or “sudo dnf swap ffmpeg-free ffmpeg --allowerasing” if Fedora's limited version is installed. Then choose Check Again,"
    public static let unsafeVolumes = "Network folders and some removable drives"
    #else
    public static let computer = "Mac"
    public static let system = "macOS"
    public static let systemDisk = "startup disk"
    public static let supportFolder = "Application Support folder"
    public static let processor = "Apple silicon"
    public static let installFFmpeg = "Install FFmpeg (for example with Homebrew), then choose Check Again,"
    public static let unsafeVolumes = "Network folders and drives formatted as exFAT or FAT"
    #endif
}
