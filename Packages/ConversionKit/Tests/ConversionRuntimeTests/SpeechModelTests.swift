import Foundation
import Testing
@testable import ConversionRuntime

/// D56, without the network: what counts as installed, the checksum, and what Delete removes.
@Suite("Speech model")
struct SpeechModelTests {
    @Test func onlyCompleteFilesCountAndDeleteTouchesNothingElse() throws {
        let scratch = try Scratch()
        let store = SpeechModelStore(directory: URL(filePath: scratch.path("Speech Model"), directoryHint: .isDirectory))
        #expect(!store.isInstalled)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        for file in SpeechModelFile.all { try Data("partial".utf8).write(to: store.url(file)) }
        #expect(!store.isInstalled, "a file of the wrong size is not a model")
        let other = store.directory.appending(path: "notes.txt")
        try Data("mine".utf8).write(to: other)
        try store.delete()
        #expect(!FileManager.default.fileExists(atPath: store.url(.speech).path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: other.path(percentEncoded: false)))
    }

    @Test func checksumMatchesAKnownValue() throws {
        let scratch = try Scratch()
        let url = URL(filePath: scratch.path("abc"))
        try Data("abc".utf8).write(to: url)
        #expect(SpeechModelStore.sha256(url) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func downloadsArePinnedToARevision() {
        for file in SpeechModelFile.all {
            #expect(file.url.scheme == "https" && file.url.host() == SpeechModelFile.host && !file.url.path().contains("/main/"))
            #expect(file.sha256.count == 64)
        }
    }
}
