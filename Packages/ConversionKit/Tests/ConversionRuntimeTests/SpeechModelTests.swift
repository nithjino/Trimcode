#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Synchronization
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

    /// A server on this computer that answers one request.
    private func serve(_ body: Data) throws -> URL {
        #if canImport(Darwin)
        let server = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let server = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, length) == 0 && listen(server, 1) == 0 && getsockname(server, $0, &length) == 0 }
        } ? UInt16(bigEndian: address.sin_port) : 0
        try #require(port != 0)
        Thread.detachNewThread {
            let client = accept(server, nil, nil)
            var request = [UInt8](repeating: 0, count: 4096)
            _ = read(client, &request, request.count)
            let answer = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
            answer.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count, case let count = write(client, bytes.baseAddress! + sent, bytes.count - sent), count > 0 { sent += count }
            }
            close(client)
            close(server)
        }
        return URL(string: "http://127.0.0.1:\(port)/model")!
    }

    @Test func aDownloadReportsProgressAndOnlyTheRightFileIsKept() async throws {
        let scratch = try Scratch()
        let store = SpeechModelStore(directory: scratch.root)
        let body = Data(repeating: 7, count: 5 << 20)
        try body.write(to: scratch.root.appending(path: "expected"))
        let checksum = try #require(SpeechModelStore.sha256(scratch.root.appending(path: "expected")))
        let progress = Mutex<[Int64]>([])
        let good = SpeechModelFile(name: "good", url: try serve(body), bytes: Int64(body.count), sha256: checksum)
        try await store.download(good) { count in progress.withLock { $0.append(count) } }
        #expect(try Data(contentsOf: store.url(good)) == body)
        // A busy computer can deliver everything before the first report, so one is enough.
        let counts = progress.withLock { $0 }
        #expect(!counts.isEmpty && counts == counts.sorted() && counts.allSatisfy { 0 < $0 && $0 <= body.count }, "\(counts)")

        let wrong = SpeechModelFile(name: "wrong", url: try serve(body), bytes: Int64(body.count), sha256: "0")
        await #expect(throws: SpeechModelError.damaged) { try await store.download(wrong) { _ in } }
        #expect(!FileManager.default.fileExists(atPath: store.url(wrong).path(percentEncoded: false)))
    }

    @Test func downloadsArePinnedToARevision() {
        for file in SpeechModelFile.all {
            #expect(file.url.scheme == "https" && file.url.host() == SpeechModelFile.host && !file.url.path().contains("/main/"))
            #expect(file.sha256.count == 64)
        }
    }
}
