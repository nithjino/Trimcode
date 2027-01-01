import ConversionCore
import ConversionRuntime
import Foundation
import Synchronization
import Testing
#if os(Linux)
@testable import Trimcode
#endif

/// Test-only helpers for the app's own types. This bundle compiles the app sources directly
/// (no host app is launched), so tests use internal types without starting the UI.
enum AppTestSupport {
    /// A scratch directory removed when the returned object is released.
    final class Scratch: Sendable {
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "VCAppTests-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func path(_ name: String) -> String { root.appending(path: name).path(percentEncoded: false) }

        /// An empty file standing in for a video (the scripted probe never reads it).
        func video(_ name: String) throws -> URL {
            let url = root.appending(path: name)
            try Data(name.utf8).write(to: url)
            return url
        }

        /// A `/bin/sh` script (test-only; the app never runs a shell).
        @discardableResult
        func script(_ name: String, _ body: String) throws -> String {
            let path = path(name)
            try ("#!/bin/sh\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }
    }

    /// A toolchain whose fake FFmpeg/FFprobe only answer `-version` (enough for a resolved
    /// FFprobe path); `ffprobeBody` runs for anything else.
    static func toolchain(_ scratch: Scratch, runner: ProcessRunner, ffprobeBody: String = "exit 1") async throws -> ToolchainService {
        let ffmpeg = try scratch.script("ffmpeg", """
            if [ "$2" = -version ]; then echo 'ffmpeg version 9.0.2 Copyright (c) fake'; exit 0; fi
            exit 1
            """)
        let ffprobe = try scratch.script("ffprobe", """
            if [ "$2" = -version ]; then echo 'ffprobe version 9.0.2 Copyright (c) fake'; exit 0; fi
            \(ffprobeBody)
            """)
        let service = ToolchainService(runner: runner, discovery: ToolDiscovery(runner: runner, policy: .none, environmentPATH: nil), store: nil)
        let snapshot = await service.setExplicitSelection(ToolSelection(ffmpegPath: ffmpeg, ffprobePath: ffprobe))
        try #require(snapshot.discovery.ffprobe.resolved != nil, "fake FFprobe resolves")
        return service
    }

    /// Two visibly different video tracks (different sizes) and a stereo audio track.
    static let twoTrackProbe = #"""
    {"format": {"format_name": "matroska,webm", "duration": "10.000000", "start_time": "0.000000"},
     "streams": [
      {"index": 0, "codec_type": "video", "codec_name": "h264", "width": 640, "height": 480, "pix_fmt": "yuv420p",
       "sample_aspect_ratio": "1:1", "r_frame_rate": "30/1", "avg_frame_rate": "30/1", "time_base": "1/1000",
       "start_time": "0.000000", "disposition": {"default": 1}},
      {"index": 1, "codec_type": "video", "codec_name": "h264", "width": 2560, "height": 1440, "pix_fmt": "yuv420p",
       "sample_aspect_ratio": "1:1", "r_frame_rate": "30/1", "avg_frame_rate": "30/1", "time_base": "1/1000",
       "start_time": "0.000000"},
      {"index": 2, "codec_type": "audio", "codec_name": "aac", "channels": 2, "channel_layout": "stereo", "sample_rate": "48000",
       "start_time": "0.000000", "disposition": {"default": 1}}
     ]}
    """#

    /// The two-track asset for `path` (identity of a real file when it exists).
    static func asset(path: String, id: String) -> MediaAsset {
        let document = try! JSONDecoder().decode(ProbeDocument.self, from: Data(twoTrackProbe.utf8))
        let source = (try? MediaInspector.identity(of: path))
            ?? SourceIdentity(path: path, resolvedPath: path, device: 1, inode: 1, size: 1, modificationTimeNanoseconds: 1)
        return try! ProbeNormalizer.normalize(document, id: id, source: source)
    }

    /// Polls a main-actor condition until it holds or the deadline passes.
    @MainActor
    static func eventually(_ seconds: Double = 5, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation,
                           _ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record(comment ?? "condition not met within \(seconds) s", sourceLocation: sourceLocation)
    }
}

/// A scripted inspection: each probe waits until released, and records start and cancellation.
/// With `honorsCancellation: false` it keeps waiting after cancel (a probe that finishes anyway).
final class ScriptedProbe: Sendable {
    private struct State {
        var started: [String] = []
        var canceled: [String] = []
        var released: Set<String> = []
        var waiting: [String: CheckedContinuation<Bool, Never>] = [:]
    }

    private let state = Mutex(State())
    let honorsCancellation: Bool

    init(honorsCancellation: Bool = true) {
        self.honorsCancellation = honorsCancellation
    }

    var started: [String] { state.withLock { $0.started } }
    var canceled: [String] { state.withLock { $0.canceled } }

    var probe: WorkspaceStore.Probe {
        { path, _, assetID in
            self.state.withLock { $0.started.append(path) }
            let released = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let now = self.state.withLock { state -> Bool? in
                        if state.released.contains(path) { return true }
                        if self.honorsCancellation, state.canceled.contains(path) { return false }
                        state.waiting[path] = continuation
                        return nil
                    }
                    if let now { continuation.resume(returning: now) }
                }
            } onCancel: {
                let waiter = self.state.withLock { state -> CheckedContinuation<Bool, Never>? in
                    state.canceled.append(path)
                    return self.honorsCancellation ? state.waiting.removeValue(forKey: path) : nil
                }
                waiter?.resume(returning: false)
            }
            return released ? .success(AppTestSupport.asset(path: path, id: assetID)) : .failure(.canceled)
        }
    }

    func release(_ path: String) {
        let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            state.released.insert(path)
            return state.waiting.removeValue(forKey: path)
        }
        waiter?.resume(returning: true)
    }
}
