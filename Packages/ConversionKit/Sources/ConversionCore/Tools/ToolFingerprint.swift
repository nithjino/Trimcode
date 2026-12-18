/// Identity of one resolved executable (specification section 8.1). Any change — a Homebrew
/// symlink repointed to a new Cellar version, an in-place replacement, a different build —
/// invalidates capabilities and plans validated against the old identity.
public struct ToolFingerprint: Sendable, Hashable, Codable {
    public var kind: ToolKind
    /// Symlink-resolved path. Repointing a symlink changes it.
    public var resolvedPath: String
    public var device: UInt64
    public var inode: UInt64
    public var size: Int64
    /// Modification time in nanoseconds since 1970.
    public var modificationTimeNanoseconds: Int64
    public var versionText: String

    public init(kind: ToolKind, resolvedPath: String, device: UInt64, inode: UInt64, size: Int64,
                modificationTimeNanoseconds: Int64, versionText: String) {
        self.kind = kind
        self.resolvedPath = resolvedPath
        self.device = device
        self.inode = inode
        self.size = size
        self.modificationTimeNanoseconds = modificationTimeNanoseconds
        self.versionText = versionText
    }

    /// True when the on-disk file identity matches, ignoring version text (which needs a launch).
    public func sameFile(as other: ToolFingerprint) -> Bool {
        kind == other.kind && resolvedPath == other.resolvedPath && device == other.device
            && inode == other.inode && size == other.size
            && modificationTimeNanoseconds == other.modificationTimeNanoseconds
    }
}

/// Identity of the FFmpeg/FFprobe pair a snapshot, capability inventory, or plan was built with.
public struct ToolchainFingerprint: Sendable, Hashable, Codable {
    public var ffmpeg: ToolFingerprint
    public var ffprobe: ToolFingerprint

    public init(ffmpeg: ToolFingerprint, ffprobe: ToolFingerprint) {
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
    }

    public func sameFiles(as other: ToolchainFingerprint) -> Bool {
        ffmpeg.sameFile(as: other.ffmpeg) && ffprobe.sameFile(as: other.ffprobe)
    }

    /// The same files and the same FFmpeg version: the tools a plan was validated against.
    public func matches(_ other: ToolchainFingerprint) -> Bool {
        sameFiles(as: other) && ffmpeg.versionText == other.ffmpeg.versionText
    }
}
