import ConversionCore
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

/// One file the offline speech feature needs (D56). The address names an exact revision, and the
/// checksum is checked before the file is used, so a changed or damaged file is never loaded.
public struct SpeechModelFile: Sendable, Hashable {
    public let name: String
    public let url: URL
    public let bytes: Int64
    public let sha256: String

    /// OpenAI's Whisper large-v3-turbo (MIT), reduced to 5 bits, in whisper.cpp's format.
    public static let speech = SpeechModelFile(
        name: "ggml-large-v3-turbo-q5_0.bin",
        url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin")!,
        bytes: 574_041_195, sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2")

    /// Silero voice detection (MIT): finds the pauses between sentences.
    public static let voiceDetection = SpeechModelFile(
        name: "ggml-silero-v5.1.2.bin",
        url: URL(string: "https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/ggml-silero-v5.1.2.bin")!,
        bytes: 885_098, sha256: "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf")

    public static let all = [voiceDetection, speech]
    public static let totalBytes = all.reduce(0) { $0 + $1.bytes }
    public static let host = "huggingface.co"
}

public enum SpeechModelError: Error, Sendable, Hashable, CustomStringConvertible {
    case canceled
    case network(String)
    /// The file is not the one this version of the app expects.
    case damaged
    case notSaved(String)

    public var description: String {
        switch self {
        case .canceled: "The download was canceled."
        case .network(let reason): "The speech model could not be downloaded: \(reason)"
        case .damaged: "The downloaded speech model did not match its checksum, so it was deleted. Try again later."
        case .notSaved(let reason): "The speech model could not be saved: \(reason)"
        }
    }
}

/// Where the speech model lives, and the only code in the app that uses the network. It runs
/// only after the person turned the feature on and agreed to the download.
public struct SpeechModelStore: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func url(_ file: SpeechModelFile) -> URL { directory.appending(path: file.name) }

    /// Files are moved into place only after their checksum passed, so the size is enough here.
    public var isInstalled: Bool {
        SpeechModelFile.all.allSatisfy { FileStatus(path: url($0).path(percentEncoded: false))?.size == $0.bytes }
    }

    /// Deletes only the files this store downloaded.
    public func delete() throws {
        for file in SpeechModelFile.all where FileManager.default.fileExists(atPath: url(file).path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: url(file))
        }
    }

    /// Downloads what is missing. `progress` gets 0…1 over all files.
    public func download(progress: @escaping @Sendable (Double) -> Void) async throws(SpeechModelError) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw .notSaved(error.localizedDescription)
        }
        var finished: Int64 = 0
        for file in SpeechModelFile.all {
            if FileStatus(path: url(file).path(percentEncoded: false))?.size != file.bytes {
                let done = finished
                try await download(file) { progress(Double(done + $0) / Double(SpeechModelFile.totalBytes)) }
            }
            finished += file.bytes
            progress(Double(finished) / Double(SpeechModelFile.totalBytes))
        }
    }

    func download(_ file: SpeechModelFile, received: @escaping @Sendable (Int64) -> Void) async throws(SpeechModelError) {
        let temporary = FileManager.default.temporaryDirectory.appending(path: "SpeechModel-\(UUID().uuidString)")
        let delegate = DownloadDelegate(destination: temporary, received: received)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil) // No cookies or cache.
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: file.url)
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { delegate.start(task, $0) }
        } onCancel: {
            task.cancel()
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try result.get()
        } catch {
            throw Task.isCancelled ? .canceled : .network(error.localizedDescription)
        }
        guard (task.response as? HTTPURLResponse)?.statusCode == 200 else { throw .network("the server did not offer the file.") }
        guard Self.sha256(temporary) == file.sha256 else { throw .damaged }
        guard !Task.isCancelled else { throw .canceled }
        do {
            let destination = url(file)
            if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            throw .notSaved(error.localizedDescription)
        }
    }

    static func sha256(_ url: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var hash = SHA256()
        func hashChunk() -> Bool {
            guard let chunk = try? file.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hash.update(data: chunk)
            return true
        }
        #if canImport(ObjectiveC)
        // The pool frees each chunk; the file is over half a gigabyte.
        while autoreleasepool(invoking: hashChunk) {}
        #else
        while hashChunk() {}
        #endif
        return hash.finalize().map { String($0 >> 4, radix: 16) + String($0 & 15, radix: 16) }.joined()
    }

    /// The async download API reports no progress on Linux, so this uses the callbacks.
    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
        private struct State {
            var continuation: CheckedContinuation<Result<Void, any Error>, Never>?
            var saveError: (any Error)?
            var reported: Int64 = 0
        }

        private let destination: URL
        private let received: @Sendable (Int64) -> Void
        private let state = Mutex(State())

        init(destination: URL, received: @escaping @Sendable (Int64) -> Void) {
            (self.destination, self.received) = (destination, received)
        }

        func start(_ task: URLSessionDownloadTask, _ continuation: CheckedContinuation<Result<Void, any Error>, Never>) {
            state.withLock { $0.continuation = continuation }
            task.resume()
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            // Called for every few kilobytes; once per megabyte is enough to show.
            let isNews = state.withLock { state in
                guard totalBytesWritten - state.reported >= 1 << 20 else { return false }
                state.reported = totalBytesWritten
                return true
            }
            if isNews { received(totalBytesWritten) }
        }

        /// The file is deleted when this returns.
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            do { try FileManager.default.moveItem(at: location, to: destination) } catch { state.withLock { $0.saveError = error } }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (continuation, problem) = state.withLock { state in
                defer { state.continuation = nil }
                return (state.continuation, error ?? state.saveError)
            }
            continuation?.resume(returning: problem.map { .failure($0) } ?? .success(()))
        }
    }
}
