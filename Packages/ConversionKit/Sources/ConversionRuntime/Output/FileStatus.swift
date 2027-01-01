#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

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
        var info = stat()
        guard (followSymlinks ? stat(path, &info) : lstat(path, &info)) == 0 else { return nil }
        #if os(Linux)
        device = UInt64(info.st_dev)
        let modified = info.st_mtim
        #else
        device = UInt64(UInt32(bitPattern: info.st_dev))
        let modified = info.st_mtimespec
        #endif
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modificationTimeNanoseconds = Int64(modified.tv_sec) * 1_000_000_000 + Int64(modified.tv_nsec)
        isRegularFile = (info.st_mode & S_IFMT) == S_IFREG
        isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
    }
}
