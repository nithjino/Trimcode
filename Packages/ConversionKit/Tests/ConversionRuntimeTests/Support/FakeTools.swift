import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
@testable import ConversionRuntime

/// Test-only scratch directory with deterministic fake executables (`/bin/sh` scripts).
/// The app itself never runs a shell; these helpers exist only to provoke process edge cases.
final class Scratch {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "VCRuntimeTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// The scratch directory without a trailing slash.
    var directory: String {
        var path = root.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    func path(_ relative: String) -> String {
        root.appending(path: relative).path(percentEncoded: false)
    }

    /// Writes an executable script at `relative` and returns its absolute path.
    @discardableResult
    func script(_ relative: String, _ body: String, executable: Bool = true) throws -> String {
        let url = root.appending(path: relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Copied by another process: a child another test starts right now would inherit this process's
        // open file, and Linux refuses to run a file someone can still write to ("Text file busy").
        let text = url.appendingPathExtension("text")
        try ("#!/bin/sh\n" + body + "\n").write(to: text, atomically: true, encoding: .utf8)
        let copy = try Process.run(URL(filePath: "/bin/cp"), arguments: [text.path(percentEncoded: false), url.path(percentEncoded: false)])
        copy.waitUntilExit()
        try FileManager.default.removeItem(at: text)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644],
                                              ofItemAtPath: url.path(percentEncoded: false))
        return url.path(percentEncoded: false)
    }

    func symlink(_ relative: String, to destination: String) throws {
        let url = root.appending(path: relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(atPath: url.path(percentEncoded: false), withDestinationPath: destination)
    }

    /// A fake FFmpeg/FFprobe answering `-version`, the capability listings, and `-h encoder=…`.
    /// `encoders` are video encoder names placed in a minimal FFmpeg-format listing.
    @discardableResult
    func fakeFFmpeg(_ relative: String, kind: ToolKind = .ffmpeg, version: String, encoders: [String] = ["libx264"],
                    garbageListings: Bool = false) throws -> String {
        let encoderRows = encoders.map { " V....D \($0.padding(toLength: 20, withPad: " ", startingAt: 0)) fake encoder (codec h264)" }
            .joined(separator: "\n")
        let listings = garbageListings ? """
            -encoders|-decoders|-muxers|-demuxers|-filters) echo "unexpected text"; exit 0 ;;
            """ : """
            -encoders) printf '%s\\n' 'Encoders:' ' V..... = Video' ' ------'
              cat <<'ROWS'
            \(encoderRows)
            ROWS
              ;;
            -decoders) printf '%s\\n' 'Decoders:' ' V..... = Video' ' ------' ' V....D h264                 H.264' ;;
            -muxers) printf '%s\\n' 'Formats:' ' D.. = Demuxing supported' ' .E. = Muxing supported' ' ---' '  E  mp4             MP4' ;;
            -demuxers) printf '%s\\n' 'Formats:' ' D.. = Demuxing supported' ' .E. = Muxing supported' ' ---' ' D   mov,mp4         QuickTime / MOV' ;;
            -filters) printf '%s\\n' 'Filters:' '  T.. = Timeline support' '  ------' ' .. scale             V->V       Scale.' ;;
            """
        return try script(relative, """
            case "$2" in
            -version) echo "\(kind.executableName) version \(version) Copyright (c) fake"; echo "configuration: --fake" ;;
            \(listings)
            -h) case "$3" in
                encoder=libx264) printf '%s\\n' 'Encoder libx264 [fake]:' '    Supported pixel formats: yuv420p nv12' 'libx264 AVOptions:' '  -crf               <float>      E..V....... quality' ;;
                *) echo "Codec '${3#*=}' is not recognized by FFmpeg." ;;
                esac ;;
            *) exit 1 ;;
            esac
            """)
    }
}

extension ProcessRunner {
    /// Launches a request and collects every event, asserting nothing.
    func collectEvents(_ request: ProcessRequest) async throws -> [ProcessEvent] {
        let handle = try launch(request)
        var events: [ProcessEvent] = []
        for await event in handle.events { events.append(event) }
        return events
    }
}

/// True when no process with this PID exists (polls briefly: an orphan reparented to launchd may
/// linger as a zombie for a moment after being killed).
func processIsGone(_ pid: Int32, within timeout: Duration = .seconds(2)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if kill(pid, 0) == -1, errno == ESRCH { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

#if os(Linux)
let isLinux = true
#else
let isLinux = false
#endif

func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

/// Whether this computer has the graphics card VAAPI encoders use.
let hasGraphicsCard = FileManager.default.fileExists(atPath: "/dev/dri/renderD128")
