import Darwin

/// What `stat` (or `lstat`) reports about a path, converted in one place. The device number
/// uses the bit pattern of Darwin's signed `st_dev`, so a negative value can never trap.
struct FileStatus {
    var device: UInt64
    var inode: UInt64
    var size: Int64
    var modificationTimeNanoseconds: Int64
    var isRegularFile: Bool
    var isDirectory: Bool

    /// `nil` when the call fails (`errno` says why). Without `followSymlinks`, a symlink is
    /// described itself rather than its target.
    init?(path: String, followSymlinks: Bool = true) {
        var info = Darwin.stat()
        guard (followSymlinks ? stat(path, &info) : lstat(path, &info)) == 0 else { return nil }
        device = UInt64(UInt32(bitPattern: info.st_dev))
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modificationTimeNanoseconds = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        isRegularFile = (info.st_mode & S_IFMT) == S_IFREG
        isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
    }
}
