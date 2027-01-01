import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import CLinux
import Glibc
#endif
import Foundation
import Synchronization

public enum OutputAreaError: Error, Sendable, Hashable {
    case directoryMissing(path: String)
    case directoryNotWritable(path: String)
    /// The destination is not a local volume that can rename without replacing (D07): a network
    /// share, or an exFAT or FAT drive.
    case unsupportedVolume(path: String)
    case insufficientSpace(availableBytes: Int64)
    case stagingFailed(code: Int32)
    case publicationFailed(code: Int32)
    case noFreeName
}

extension OutputAreaError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .directoryMissing: "The destination folder no longer exists."
        case .directoryNotWritable: "Trimcode can't save files in the destination folder."
        case .unsupportedVolume:
            "Trimcode can't save safely to this disk. \(PlatformText.unsafeVolumes) can't guarantee that an existing file is never replaced."
        case .insufficientSpace(let available):
            "There is not enough free space at the destination (\(ByteCountFormatter.string(fromByteCount: available, countStyle: .file)) available)."
        case .stagingFailed: "Trimcode couldn't prepare the destination folder."
        case .publicationFailed: "The file could not be moved to its final name."
        case .noFreeName: "Every name tried for the file is already taken in the destination folder."
        }
    }
}

/// Reserves destination names, owns per-attempt staging directories, and publishes verified
/// files with an atomic no-replace rename (specification section 9.1). One instance per app,
/// so concurrent drafts and attempts can never be promised the same name.
public final class OutputArea: Sendable {
    /// Minimum free space required before encoding starts; disk-full during encoding is still handled.
    public let minimumFreeBytes: Int64
    private let reserved = Mutex<[String: String]>([:]) // name key → attempt ID
    static let stagingPrefix = ".VideoConverter-"
    static let maximumCandidates = 1000

    public init(minimumFreeBytes: Int64 = 64 << 20) {
        self.minimumFreeBytes = minimumFreeBytes
    }

    // MARK: Reservation

    /// Reserves the first free name `name`, `name-2`, … in `directory` for `attemptID`.
    /// A name is free only if nothing exists there (any type, including a dangling symlink)
    /// and no other attempt holds it. Comparison follows the volume's case and Unicode rules.
    public func reserve(directory: String, fileName: String, attemptID: String) throws(OutputAreaError) -> OutputReservation {
        try reserveName(directory: try validatedDirectory(directory), fileName: fileName, attemptID: attemptID)
    }

    /// Name reservation only, in an already validated (resolved) directory.
    func reserveName(directory: String, fileName: String, attemptID: String) throws(OutputAreaError) -> OutputReservation {
        let caseSensitive = Self.isCaseSensitive(directory)
        for number in 1...Self.maximumCandidates {
            let candidate = OutputNaming.candidate(fileName, number: number)
            let key = Self.key(directory: directory, name: candidate, caseSensitive: caseSensitive)
            let taken = reserved.withLock { reservations -> Bool in
                if reservations[key] != nil || Self.exists(directory + "/" + candidate) { return true }
                reservations[key] = attemptID
                return false
            }
            if !taken { return OutputReservation(directory: directory, fileName: candidate, attemptID: attemptID) }
        }
        throw .noFreeName
    }

    public func release(_ reservation: OutputReservation) {
        let key = Self.key(directory: reservation.directory, name: reservation.fileName,
                           caseSensitive: Self.isCaseSensitive(reservation.directory))
        reserved.withLock { reservations in
            if reservations[key] == reservation.attemptID { reservations.removeValue(forKey: key) }
        }
    }

    // MARK: Staging

    /// Creates `<directory>/.VideoConverter-<attemptID>` (mode 0700). It is a child of the
    /// destination, so publication is a same-volume rename. Fails if it already exists.
    public func createStaging(for reservation: OutputReservation) throws(OutputAreaError) -> String {
        let path = reservation.directory + "/" + Self.stagingPrefix + reservation.attemptID
        guard mkdir(path, 0o700) == 0 else { throw .stagingFailed(code: errno) }
        guard let staging = FileStatus(path: path), let destination = FileStatus(path: reservation.directory),
              staging.device == destination.device else {
            rmdir(path)
            throw .unsupportedVolume(path: reservation.directory)
        }
        #if os(Linux)
        do throws(OutputAreaError) {
            try checkExclusiveRename(in: path, destination: reservation.directory)
        } catch {
            rmdir(path)
            throw error
        }
        #endif
        return path
    }

    #if os(Linux)
    /// Linux can't be asked whether a disk supports exclusive renaming, so this tries it: a taken
    /// name must be refused and a free one must work. Leaves nothing behind.
    private func checkExclusiveRename(in staging: String, destination: String) throws(OutputAreaError) {
        let (first, second, free) = (staging + "/check-1", staging + "/check-2", staging + "/check-3")
        defer { for file in [first, second, free] { unlink(file) } }
        for file in [first, second] {
            let descriptor = open(file, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw .stagingFailed(code: errno) }
            close(descriptor)
        }
        let refusesTaken = Self.renameExclusively(first, to: second) != 0 && errno == EEXIST
        guard refusesTaken, Self.renameExclusively(first, to: free) == 0 else { throw .unsupportedVolume(path: destination) }
    }
    #endif

    /// Atomic, and fails with `EEXIST` instead of replacing. Nothing that could replace a file is ever tried.
    private static func renameExclusively(_ source: String, to destination: String) -> Int32 {
        #if os(Linux)
        let status = renameat2(AT_FDCWD, source, AT_FDCWD, destination, renameNoReplace)
        return status != 0 && errno == EINVAL ? linkExclusively(source, to: destination) : status
        #else
        renamex_np(source, destination, UInt32(RENAME_EXCL))
        #endif
    }

    #if os(Linux)
    /// The same promise on a disk whose driver has no exclusive rename, such as `ntfs-3g`: a hard link
    /// is atomic and never replaces a file. Ending between the two steps leaves one file with two
    /// names, which recovery recognizes by its inode.
    static func linkExclusively(_ source: String, to destination: String) -> Int32 {
        guard link(source, destination) == 0 else { return -1 }
        unlink(source)
        return 0
    }
    #endif

    /// Removes only the listed attempt-owned files, then the (now empty) staging directory.
    /// Never deletes recursively: anything unexpected is left in place and reported.
    @discardableResult
    public static func removeStaging(_ stagingDirectory: String, ownedFiles: [String]) -> Bool {
        guard stagingDirectory.contains("/" + Self.stagingPrefix) else { return false }
        for file in ownedFiles where file.hasPrefix(stagingDirectory + "/") {
            unlink(file)
        }
        return rmdir(stagingDirectory) == 0 || errno == ENOENT
    }

    // MARK: Publication

    public struct Publication: Sendable, Hashable {
        public var path: String
        public var reservation: OutputReservation
        /// True when the reserved name was taken by someone else after reservation.
        public var renamedForCollision: Bool
    }

    /// Waits until a file's contents, or a folder's names, are on the disk, so a power cut right after
    /// "finished" can't leave an empty file. Returns the error code when the disk couldn't store them;
    /// a file system that can't flush is no reason to refuse.
    private static func flush(_ path: String) -> Int32? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil } // A missing file fails at the rename.
        defer { close(descriptor) }
        #if !os(Linux)
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return nil } // `fsync` alone stops at the drive's cache there.
        #endif
        guard fsync(descriptor) != 0 else { return nil }
        let code = errno
        return [EIO, ENOSPC, EDQUOT].contains(code) ? code : nil
    }

    /// Moves the staged file to its reserved name without ever replacing an existing file.
    /// If another process created that name meanwhile, the next free name is used; the
    /// other file is never touched (specification section 9.1, step 6).
    /// - Parameter requestedFileName: the plan's requested name; collision candidates derive from it.
    public func publish(stagedPath: String, reservation: OutputReservation, requestedFileName: String) throws(OutputAreaError) -> Publication {
        var current = reservation
        var renamed = false
        // The caller releases only `reservation`; a collision name this call took is released here.
        defer { if current != reservation { release(current) } }
        if let code = Self.flush(stagedPath) { throw .publicationFailed(code: code) }
        for _ in 0..<Self.maximumCandidates {
            if Self.renameExclusively(stagedPath, to: current.path) == 0 {
                _ = Self.flush(current.directory) // The new name too. The file itself is already safe.
                let publication = Publication(path: current.path, reservation: current, renamedForCollision: renamed)
                current = reservation // Published: the caller releases the name it now holds.
                return publication
            }
            let code = errno
            guard code == EEXIST else { throw .publicationFailed(code: code) }
            // Late collision: hold the next free name (the lost one is still held, so it is
            // skipped), then release the lost one.
            let next = try reserveName(directory: current.directory, fileName: requestedFileName, attemptID: current.attemptID)
            release(current)
            current = next
            renamed = true
        }
        throw .noFreeName
    }

    /// The end of publication, shared by an attempt and by saving a held result: the exclusive
    /// rename, the journal's `published` record (before anything is released, so a crash after
    /// the rename is tied to the attempt), `afterRecord`, then releasing the name and removing
    /// the now-empty staging folder. On a thrown error nothing was renamed; the caller cleans up.
    public func publishStaged(_ stagedPath: String, stagingDirectory: String, reservation: OutputReservation,
                              requestedFileName: String, journal: AttemptJournalWriter?,
                              afterRecord: () -> Void = {}) throws(OutputAreaError) -> Publication {
        let publication = try publish(stagedPath: stagedPath, reservation: reservation, requestedFileName: requestedFileName)
        journal?.update {
            $0.stage = .published
            $0.publishedPath = publication.path
        }
        afterRecord()
        release(publication.reservation)
        Self.removeStaging(stagingDirectory, ownedFiles: [])
        return publication
    }

    // MARK: Checks

    /// Existing, writable, local directory with enough free space; returns its resolved path.
    func validatedDirectory(_ directory: String) throws(OutputAreaError) -> String {
        guard directory.hasPrefix("/") else { throw .directoryMissing(path: directory) }
        var resolved = URL(filePath: directory).resolvingSymlinksInPath().path(percentEncoded: false)
        while resolved.count > 1 && resolved.hasSuffix("/") { resolved.removeLast() } // Never build "dir//name".
        guard FileStatus(path: resolved)?.isDirectory == true else { throw .directoryMissing(path: directory) }
        guard access(resolved, W_OK | X_OK) == 0 else { throw .directoryNotWritable(path: directory) }
        #if os(Linux)
        // Foundation has no answers about volumes here. `createStaging` tries the exclusive rename itself.
        var volume = statfs()
        if statfs(resolved, &volume) == 0 {
            let type = UInt32(truncatingIfNeeded: volume.f_type)
            // A FUSE mount may be a network share, unless it is on a disk of this computer.
            if Self.networkFileSystems.contains(type) || type == Self.fuse && !Self.isOnLocalDisk(resolved) {
                throw .unsupportedVolume(path: directory)
            }
        }
        var space = statvfs()
        let available = statvfs(resolved, &space) == 0 ? Int64(clamping: UInt64(space.f_bavail) * UInt64(space.f_frsize)) : nil
        #else
        let values = try? URL(filePath: resolved).resourceValues(forKeys: [.volumeIsLocalKey, .volumeSupportsExclusiveRenamingKey,
                                                                              .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if values?.volumeIsLocal == false || values?.volumeSupportsExclusiveRenaming == false { throw .unsupportedVolume(path: directory) }
        let available = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        #endif
        if let available, available < minimumFreeBytes { throw .insufficientSpace(availableBytes: available) }
        return resolved
    }

    #if os(Linux)
    /// NFS, SMB, CIFS, SMB2 (`statfs` magic numbers).
    private static let networkFileSystems: Set<UInt32> = [0x6969, 0x517B, 0xFF53_4D42, 0xFE53_4D42]
    private static let fuse: UInt32 = 0x6573_5546

    /// A file system on a real disk has that disk's device number. Others get one with major number 0.
    static func isOnLocalDisk(_ path: String) -> Bool {
        guard let device = FileStatus(path: path)?.device else { return false }
        return (device >> 8) & 0xFFF | (device >> 32) & ~0xFFF != 0 // glibc's `major`, which is a macro.
    }
    #endif

    /// Why nothing can be saved on `directory`'s disk (D59), or `nil`. The export checks again.
    /// Async, so it runs off the main actor: a network volume can answer slowly.
    public func volumeProblem(_ directory: String) async -> String? {
        do throws(OutputAreaError) {
            _ = try validatedDirectory(directory)
            return nil
        } catch {
            guard case .unsupportedVolume = error else { return nil }
            return error.errorDescription
        }
    }

    static func exists(_ path: String) -> Bool {
        // Anything but "no such entry" (a permission error, say) counts as taken.
        FileStatus(path: path, followSymlinks: false) != nil || errno != ENOENT
    }

    static func isCaseSensitive(_ directory: String) -> Bool {
        (try? URL(filePath: directory).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames ?? true
    }

    /// Canonical decomposition always (APFS and HFS+ treat NFC/NFD names as the same file);
    /// case folding only on case-insensitive volumes.
    static func key(directory: String, name: String, caseSensitive: Bool) -> String {
        let canonical = (directory + "/" + name).decomposedStringWithCanonicalMapping
        return caseSensitive ? canonical : canonical.lowercased()
    }
}
