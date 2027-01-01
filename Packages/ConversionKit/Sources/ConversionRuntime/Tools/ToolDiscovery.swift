import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// User-chosen absolute executable paths. A broken explicit selection is reported as an error;
/// discovery never silently switches to another executable (specification section 8.1).
public struct ToolSelection: Sendable, Hashable, Codable {
    public var ffmpegPath: String
    public var ffprobePath: String

    public init(ffmpegPath: String, ffprobePath: String) {
        self.ffmpegPath = ffmpegPath
        self.ffprobePath = ffprobePath
    }
}

public struct ResolvedTool: Sendable, Hashable, Codable {
    public var kind: ToolKind
    /// Path as found or selected (may be a symlink, e.g. `/opt/homebrew/bin/ffmpeg`).
    public var path: String
    public var fingerprint: ToolFingerprint
    public var version: ToolVersionInfo
    public var versionSupport: ToolVersionSupport

    /// Symlink-resolved identity path (e.g. the Homebrew Cellar location).
    public var resolvedPath: String { fingerprint.resolvedPath }
}

public enum ToolProblem: Sendable, Hashable, Codable {
    case notFound(searchedDirectories: [String])
    case notAbsolute(path: String)
    case notExecutable(path: String)
    case permissionDenied(path: String)
    case wrongArchitecture(path: String)
    case badExecutableFormat(path: String)
    case launchFailed(path: String, message: String)
    /// The system could not load a library the tool links (typically a broken package-manager install).
    case missingLibrary(path: String, diagnosticExcerpt: String)
    /// Killed by the system before it answered (code-signing or policy enforcement, for example).
    case killedBySystem(path: String, signal: Int32, diagnosticExcerpt: String)
    case nonzeroExit(path: String, status: Int32, diagnosticExcerpt: String)
    case notFFmpegOutput(path: String, excerpt: String)
    case timedOut(path: String)

    /// Short product copy. Raw diagnostics stay in Details.
    public var summary: String {
        switch self {
        case .notFound: "Not found in the usual installation locations."
        case .notAbsolute: "The selected location is not an absolute file path."
        case .notExecutable: "The selected file is not an executable program."
        case .permissionDenied: "\(PlatformText.system) did not allow the program to run."
        case .wrongArchitecture: "The program is built for a different kind of \(PlatformText.computer)."
        case .badExecutableFormat: "The file is not a program this \(PlatformText.computer) can run."
        case .launchFailed: "The program could not be started."
        case .missingLibrary: "The program is missing a library it needs. The installation may be incomplete."
        case .killedBySystem: "\(PlatformText.system) stopped the program as soon as it started."
        case .nonzeroExit: "The program reported an error when asked for its version."
        case .notFFmpegOutput: "The program did not identify itself as expected."
        case .timedOut: "The program did not respond in time."
        }
    }

    /// What the person can do about it.
    public var recovery: String {
        switch self {
        case .notFound:
            "\(PlatformText.installFFmpeg) or choose Locate Tools… if it is installed elsewhere."
        case .missingLibrary:
            "Reinstall or repair FFmpeg with the tool you installed it with, then choose Check Again."
        case .wrongArchitecture, .badExecutableFormat:
            "Install an FFmpeg build for \(PlatformText.processor), then choose Check Again."
        case .permissionDenied, .killedBySystem:
            "Check the program's permissions and security settings, or choose another installation."
        default:
            "Choose Locate Tools… to select a working installation, or reinstall FFmpeg."
        }
    }

    public var path: String? {
        switch self {
        case .notFound: nil
        case .notAbsolute(let path), .notExecutable(let path), .permissionDenied(let path),
             .wrongArchitecture(let path), .badExecutableFormat(let path), .timedOut(let path),
             .launchFailed(let path, _), .missingLibrary(let path, _), .killedBySystem(let path, _, _),
             .nonzeroExit(let path, _, _), .notFFmpegOutput(let path, _):
            path
        }
    }
}

public enum ToolStatus: Sendable, Hashable, Codable {
    case ready(ResolvedTool)
    case problem(ToolProblem)

    public var resolved: ResolvedTool? {
        if case .ready(let tool) = self { tool } else { nil }
    }

    public var problem: ToolProblem? {
        if case .problem(let problem) = self { problem } else { nil }
    }
}

public enum ToolPairing: String, Sendable, Hashable, Codable {
    /// Both found in the same directory by automatic discovery.
    case sibling
    /// Found automatically in different directories; labeled for the user.
    case split
    /// Both chosen explicitly by the user.
    case explicit
    /// At least one tool is unavailable.
    case incomplete
}

public struct ToolDiscoveryReport: Sendable, Hashable, Codable {
    public var ffmpeg: ToolStatus
    public var ffprobe: ToolStatus
    public var pairing: ToolPairing
    /// True when the statuses come from an explicit user selection.
    public var usedExplicitSelection: Bool
    public var searchedDirectories: [String]

    public var isReady: Bool { ffmpeg.resolved != nil && ffprobe.resolved != nil }

    public func status(for kind: ToolKind) -> ToolStatus {
        switch kind {
        case .ffmpeg: ffmpeg
        case .ffprobe: ffprobe
        }
    }

    public var fingerprint: ToolchainFingerprint? {
        guard let ffmpeg = ffmpeg.resolved, let ffprobe = ffprobe.resolved else { return nil }
        return ToolchainFingerprint(ffmpeg: ffmpeg.fingerprint, ffprobe: ffprobe.fingerprint)
    }
}

/// Locates and validates FFmpeg/FFprobe without a shell, `which`, or login-profile execution.
public struct ToolDiscovery: Sendable {
    public var runner: ProcessRunner
    public var policy: ToolSearchPolicy
    /// The inherited PATH consulted after known locations. Finder-launched apps receive a
    /// sparse launchd PATH, which is why known locations come first.
    public var environmentPATH: String?
    public var versionTimeout: Duration

    public init(
        runner: ProcessRunner,
        policy: ToolSearchPolicy = ToolSearchPolicy(),
        environmentPATH: String? = ProcessInfo.processInfo.environment["PATH"],
        // Generous on purpose: a full FFmpeg build (dozens of libraries) took ~2 s to start under
        // encoding load at background priority and exceeded 5 s during the integration suite
        // (2026-11-08, ffmpeg-full 9.0.2). A slow tool is not a missing tool; a hung one still times out.
        versionTimeout: Duration = .seconds(20)
    ) {
        self.runner = runner
        self.policy = policy
        self.environmentPATH = environmentPATH
        self.versionTimeout = versionTimeout
    }

    public func discover(explicit selection: ToolSelection? = nil) async -> ToolDiscoveryReport {
        if let selection {
            async let ffmpeg = validate(kind: .ffmpeg, path: selection.ffmpegPath)
            async let ffprobe = validate(kind: .ffprobe, path: selection.ffprobePath)
            let (a, b) = await (ffmpeg, ffprobe)
            let ready = a.resolved != nil && b.resolved != nil
            return ToolDiscoveryReport(ffmpeg: a, ffprobe: b, pairing: ready ? .explicit : .incomplete,
                                       usedExplicitSelection: true, searchedDirectories: [])
        }

        let directories = policy.candidateDirectories(environmentPATH: environmentPATH)
        func executable(_ kind: ToolKind, in directory: String) -> String? {
            let path = directory + "/" + kind.executableName
            return FileManager.default.isExecutableFile(atPath: path) ? path : nil
        }

        var ffmpegPath: String?
        var ffprobePath: String?
        var pairing: ToolPairing = .incomplete
        // Prefer a sibling pair: the first directory containing both executables.
        if let directory = directories.first(where: { executable(.ffmpeg, in: $0) != nil && executable(.ffprobe, in: $0) != nil }) {
            ffmpegPath = executable(.ffmpeg, in: directory)
            ffprobePath = executable(.ffprobe, in: directory)
            pairing = .sibling
        } else {
            ffmpegPath = directories.lazy.compactMap { executable(.ffmpeg, in: $0) }.first
            ffprobePath = directories.lazy.compactMap { executable(.ffprobe, in: $0) }.first
            pairing = (ffmpegPath != nil && ffprobePath != nil) ? .split : .incomplete
        }

        let notFound = ToolStatus.problem(.notFound(searchedDirectories: directories))
        async let ffmpegStatus: ToolStatus = if let ffmpegPath { await validate(kind: .ffmpeg, path: ffmpegPath) } else { notFound }
        async let ffprobeStatus: ToolStatus = if let ffprobePath { await validate(kind: .ffprobe, path: ffprobePath) } else { notFound }
        let (a, b) = await (ffmpegStatus, ffprobeStatus)
        if a.resolved == nil || b.resolved == nil { pairing = .incomplete }
        return ToolDiscoveryReport(ffmpeg: a, ffprobe: b, pairing: pairing,
                                   usedExplicitSelection: false, searchedDirectories: directories)
    }

    /// Runs `<path> -hide_banner -version` with a short timeout and bounded output.
    public func validate(kind: ToolKind, path: String) async -> ToolStatus {
        guard path.hasPrefix("/") else { return .problem(.notAbsolute(path: path)) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: path) else {
            return .problem(.notExecutable(path: path))
        }

        let result: ProcessResult
        do {
            result = try await runner.run(ProcessRequest(
                executable: URL(filePath: path),
                arguments: ["-hide_banner", "-version"],
                timeout: versionTimeout,
                standardOutputRetention: .head(64 * 1024),
                standardErrorRetention: .tail(16 * 1024),
                escalationInterval: .milliseconds(500),
                outputDrainGrace: .milliseconds(500)
            ))
        } catch let error as ProcessLaunchError {
            return .problem(Self.problem(for: error, path: path))
        } catch {
            return .problem(.launchFailed(path: path, message: String(describing: error)))
        }

        if result.stopReason == .timedOut { return .problem(.timedOut(path: path)) }
        let stdout = String(decoding: result.standardOutput, as: UTF8.self)
        let stderr = result.standardErrorText
        switch result.termination {
        case .exited(0):
            break
        // Linux's loader starts, finds a library missing, and exits; dyld aborts (below).
        case .exited(127) where stderr.contains("error while loading shared libraries"):
            return .problem(.missingLibrary(path: path, diagnosticExcerpt: Self.excerpt(stderr)))
        case .exited(let status):
            return .problem(.nonzeroExit(path: path, status: status, diagnosticExcerpt: Self.excerpt(stderr)))
        case .signaled(let signal):
            return .problem(Self.abnormalTermination(path: path, signal: signal, standardError: stderr))
        }
        guard let version = ToolVersionInfo.parse(versionOutput: stdout, expected: kind) else {
            return .problem(.notFFmpegOutput(path: path, excerpt: Self.excerpt(stdout)))
        }
        guard let fingerprint = Self.fingerprint(kind: kind, path: path, versionText: version.versionText) else {
            return .problem(.notExecutable(path: path))
        }
        return .ready(ResolvedTool(
            kind: kind, path: path, fingerprint: fingerprint, version: version,
            versionSupport: ToolVersionSupport.classify(version.versionText)
        ))
    }

    static func problem(for error: ProcessLaunchError, path: String) -> ToolProblem {
        switch error.kind {
        case .notAbsolute: .notAbsolute(path: path)
        case .notFound: .notExecutable(path: path)
        case .permissionDenied: .permissionDenied(path: path)
        case .badArchitecture: .wrongArchitecture(path: path)
        case .badExecutableFormat: .badExecutableFormat(path: path)
        case .invalidArgument, .resourceExhausted, .other: .launchFailed(path: path, message: error.description)
        }
    }

    /// A tool killed by a signal it was not sent by the runner: dyld aborts on a missing
    /// library; code-signing/policy enforcement kills outright.
    static func abnormalTermination(path: String, signal: Int32, standardError: String) -> ToolProblem {
        if standardError.contains("Library not loaded") || standardError.contains("dyld") {
            return .missingLibrary(path: path, diagnosticExcerpt: excerpt(standardError))
        }
        return .killedBySystem(path: path, signal: signal, diagnosticExcerpt: excerpt(standardError))
    }

    static func excerpt(_ text: String) -> String {
        String(text.prefix(2000))
    }

    /// Identity of the file `path` currently resolves to. `nil` if it cannot be inspected.
    public static func fingerprint(kind: ToolKind, path: String, versionText: String) -> ToolFingerprint? {
        let resolved = URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false)
        guard let status = FileStatus(path: resolved) else { return nil }
        return ToolFingerprint(kind: kind, resolvedPath: resolved, device: status.device, inode: status.inode, size: status.size,
                               modificationTimeNanoseconds: status.modificationTimeNanoseconds, versionText: versionText)
    }
}
