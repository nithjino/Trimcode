import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import ConversionRuntime

@Suite("Output area")
struct OutputAreaTests {
    let area = OutputArea(minimumFreeBytes: 1)

    func write(_ path: String, _ content: String) throws {
        try content.write(toFile: path, atomically: false, encoding: .utf8)
    }

    @Test func reservesFirstFreeNameRespectingDiskAndOtherReservations() throws {
        let scratch = try Scratch()
        let dir = scratch.directory
        try write(dir + "/Clip-Converted.MP4", "existing") // case variant on a case-insensitive volume
        let first = try area.reserve(directory: dir, fileName: "clip-converted.mp4", attemptID: "a")
        let second = try area.reserve(directory: dir, fileName: "clip-converted.mp4", attemptID: "b")
        let caseInsensitive = !OutputArea.isCaseSensitive(dir)
        #expect(first.fileName == (caseInsensitive ? "clip-converted-2.mp4" : "clip-converted.mp4"))
        #expect(second.fileName == (caseInsensitive ? "clip-converted-3.mp4" : "clip-converted-2.mp4"))
        area.release(first)
        #expect(try area.reserve(directory: dir, fileName: "clip-converted.mp4", attemptID: "c").fileName == first.fileName)
    }

    /// Section 13.2 "symlink/hardlink aliases": names that already lead to the source (or anything
    /// else) are never reused, and publication writes a new directory entry, so the source can never
    /// be written through an alias.
    @Test func aliasesOfTheSourceAreNeverWrittenThrough() throws {
        let scratch = try Scratch()
        let source = scratch.path("clip.mp4")
        try Data("original".utf8).write(to: URL(filePath: source))
        try FileManager.default.createSymbolicLink(atPath: scratch.path("clip-converted.mp4"), withDestinationPath: source)
        try FileManager.default.linkItem(atPath: source, toPath: scratch.path("clip-converted-2.mp4"))
        // A dangling symlink holds its name too.
        try FileManager.default.createSymbolicLink(atPath: scratch.path("clip-converted-3.mp4"), withDestinationPath: scratch.path("missing"))
        let reservation = try area.reserve(directory: scratch.directory, fileName: "clip-converted.mp4", attemptID: "a")
        #expect(reservation.fileName == "clip-converted-4.mp4")
        let staging = try area.createStaging(for: reservation)
        try Data("converted".utf8).write(to: URL(filePath: staging + "/output.mp4"))
        let published = try area.publish(stagedPath: staging + "/output.mp4", reservation: reservation, requestedFileName: "clip-converted.mp4")
        #expect(published.path.hasSuffix("/clip-converted-4.mp4"))
        #expect(try String(contentsOfFile: source, encoding: .utf8) == "original", "the source and its aliases are untouched")
        #expect(try String(contentsOfFile: scratch.path("clip-converted-2.mp4"), encoding: .utf8) == "original")
    }

    @Test func unicodeNormalizationFormsAreTheSameName() throws {
        let scratch = try Scratch()
        let dir = scratch.directory
        let composed = "Caf\u{E9}.mp4"
        let decomposed = "Cafe\u{301}.mp4"
        let first = try area.reserve(directory: dir, fileName: composed, attemptID: "a")
        let second = try area.reserve(directory: dir, fileName: decomposed, attemptID: "b")
        #expect(first.fileName == composed)
        #expect(second.fileName != decomposed, "NFC and NFD spell the same file on APFS/HFS+")
    }

    @Test func concurrentReservationsNeverShareAName() async throws {
        let scratch = try Scratch()
        let dir = scratch.directory
        let area = area
        let names = await withTaskGroup(of: String.self) { group in
            for index in 0..<50 {
                group.addTask { (try? area.reserve(directory: dir, fileName: "same.mp4", attemptID: "a\(index)").fileName) ?? "error" }
            }
            return await group.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(Set(names).count == 50 && !names.contains("error"))
    }

    @Test func stagingIsPrivateAndCleanupRemovesOnlyOwnedFiles() throws {
        let scratch = try Scratch()
        let reservation = try area.reserve(directory: scratch.directory, fileName: "out.mp4", attemptID: "attempt-1")
        let staging = try area.createStaging(for: reservation)
        var info = stat()
        #expect(stat(staging, &info) == 0 && info.st_mode & 0o777 == 0o700)
        #expect(staging.hasSuffix("/.VideoConverter-attempt-1"))
        #expect(throws: OutputAreaError.self) { try area.createStaging(for: reservation) } // never reused

        let owned = staging + "/output.mp4"
        let foreign = staging + "/not-ours.txt"
        try write(owned, "partial")
        try write(foreign, "keep")
        #expect(!OutputArea.removeStaging(staging, ownedFiles: [owned, scratch.path("outside.txt")]))
        #expect(!FileManager.default.fileExists(atPath: owned))
        #expect(FileManager.default.fileExists(atPath: foreign), "unexpected files are left in place, never deleted recursively")
        try FileManager.default.removeItem(atPath: foreign)
        #expect(OutputArea.removeStaging(staging, ownedFiles: []))
        #expect(!OutputArea.removeStaging(scratch.path("plain-dir"), ownedFiles: []), "only staging directories are ever removed")
    }

    @Test func publicationNeverReplacesALateCollision() throws {
        let scratch = try Scratch()
        let dir = scratch.directory
        let reservation = try area.reserve(directory: dir, fileName: "video.mp4", attemptID: "a")
        let staging = try area.createStaging(for: reservation)
        try write(staging + "/output.mp4", "converted")
        try write(dir + "/video.mp4", "someone else's file") // created after reservation
        let publication = try area.publish(stagedPath: staging + "/output.mp4", reservation: reservation, requestedFileName: "video.mp4")
        #expect(publication.renamedForCollision)
        #expect(publication.path == dir + "/video-2.mp4")
        #expect(try String(contentsOfFile: dir + "/video.mp4", encoding: .utf8) == "someone else's file")
        #expect(try String(contentsOfFile: publication.path, encoding: .utf8) == "converted")
        area.release(publication.reservation)
        // Neither the lost name nor the published one is still held.
        for name in ["video.mp4", "video-2.mp4"] {
            try FileManager.default.removeItem(atPath: dir + "/" + name)
            #expect(try area.reserve(directory: dir, fileName: "video.mp4", attemptID: name).fileName == name)
        }
    }

    /// exFAT is local and writable but has no exclusive rename: it must be refused before encoding, not after.
    @Test(.disabled(if: isLinux, "Needs hdiutil; Linux refuses by file system type and by trying the rename"))
    func aDriveWithoutExclusiveRenameIsRefused() async throws {
        let scratch = try Scratch()
        let image = scratch.path("exfat.dmg")
        let mount = scratch.path("Mount")
        try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: false)
        let hdiutil = URL(filePath: "/usr/bin/hdiutil")
        let runner = ProcessRunner()
        let create = try await runner.run(ProcessRequest(executable: hdiutil, arguments: ["create", "-size", "8m", "-fs", "ExFAT", "-volname", "VCEXFAT",
                                                                                          "-layout", "MBRSPUD", image], timeout: .seconds(60)))
        try #require(create.succeeded, "hdiutil create: \(create.standardErrorText)")
        let attach = try await runner.run(ProcessRequest(executable: hdiutil, arguments: ["attach", "-nobrowse", "-noautoopen", "-mountpoint", mount, image],
                                                         timeout: .seconds(60)))
        try #require(attach.succeeded, "hdiutil attach: \(attach.standardErrorText)")
        defer { _ = try? Process.run(hdiutil, arguments: ["detach", "-force", mount]).waitUntilExit() }
        #expect(throws: OutputAreaError.unsupportedVolume(path: mount)) {
            try area.reserve(directory: mount, fileName: "a.mp4", attemptID: "a")
        }
        #expect(await area.volumeProblem(mount) != nil)
        #expect(await area.volumeProblem(scratch.directory) == nil)
    }

    #if os(Linux)
    /// What publishing uses on `ntfs-3g`, which has no exclusive rename.
    @Test func publishingWithAHardLinkNeverReplacesAndLeavesOneName() throws {
        let scratch = try Scratch()
        let (new, taken, free) = (scratch.path("new"), scratch.path("taken"), scratch.path("free"))
        try write(new, "new")
        try write(taken, "mine")
        #expect(OutputArea.linkExclusively(new, to: taken) != 0 && errno == EEXIST)
        #expect(try String(contentsOfFile: taken, encoding: .utf8) == "mine")
        #expect(try String(contentsOfFile: new, encoding: .utf8) == "new")
        #expect(OutputArea.linkExclusively(new, to: free) == 0)
        #expect(try String(contentsOfFile: free, encoding: .utf8) == "new")
        #expect(!OutputArea.exists(new))
        #expect(!OutputArea.isOnLocalDisk("/proc"), "not a disk, as with a network share")
    }
    #endif

    @Test func theExclusiveRenameCheckLeavesNothingBehind() async throws {
        let scratch = try Scratch()
        let reservation = try area.reserve(directory: scratch.directory, fileName: "out.mp4", attemptID: "a")
        let staging = try area.createStaging(for: reservation)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging).isEmpty)
        #expect(await area.volumeProblem(scratch.directory) == nil)
    }

    @Test func userNumberedNamesAreNotReinterpreted() throws {
        let scratch = try Scratch()
        let dir = scratch.directory
        let reservation = try area.reserve(directory: dir, fileName: "clip-2024.mp4", attemptID: "a")
        let staging = try area.createStaging(for: reservation)
        try write(staging + "/output.mp4", "x")
        try write(dir + "/clip-2024.mp4", "theirs")
        let publication = try area.publish(stagedPath: staging + "/output.mp4", reservation: reservation, requestedFileName: "clip-2024.mp4")
        #expect(publication.path == dir + "/clip-2024-2.mp4")
    }

    @Test func destinationProblemsAreSpecific() throws {
        let scratch = try Scratch()
        #expect(throws: OutputAreaError.directoryMissing(path: scratch.path("missing"))) {
            try area.reserve(directory: scratch.path("missing"), fileName: "a.mp4", attemptID: "a")
        }
        try FileManager.default.createDirectory(atPath: scratch.path("locked"), withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o555])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path("locked")) }
        #expect(throws: OutputAreaError.directoryNotWritable(path: scratch.path("locked"))) {
            try area.reserve(directory: scratch.path("locked"), fileName: "a.mp4", attemptID: "a")
        }
        let greedy = OutputArea(minimumFreeBytes: .max)
        let full = #expect(throws: OutputAreaError.self) {
            try greedy.reserve(directory: scratch.directory, fileName: "a.mp4", attemptID: "a")
        }
        #expect((full as (any Error)?)?.localizedDescription.hasPrefix("There is not enough free space") == true, "a sentence, not a code name")
    }

    /// The attempt journal, source identities, and tool fingerprints read the device the same way (H06).
    @Test func fileIdentitiesAgreeOnDeviceAndInode() throws {
        let scratch = try Scratch()
        let path = scratch.path("file.txt")
        try write(path, "x")
        let journal = try #require(AttemptJournal.FileIdentity.of(path))
        let source = try MediaInspector.identity(of: path)
        let tool = try #require(ToolDiscovery.fingerprint(kind: .ffmpeg, path: path, versionText: "9"))
        #expect(journal.device == source.device && source.device == tool.device)
        #expect(journal.inode == source.inode && source.inode == tool.inode)
    }
}
