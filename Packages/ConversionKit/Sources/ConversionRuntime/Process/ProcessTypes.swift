#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// How much of one output stream a finished `ProcessResult` keeps in memory.
/// Live consumers read `ProcessHandle.events`; retention only bounds the final buffers.
public enum OutputRetention: Sendable, Hashable {
    case discard
    /// Keep the first N bytes (structured output such as probe JSON; overflow is an error there).
    case head(Int)
    /// Keep the last N bytes (diagnostics: the end of stderr explains a failure).
    case tail(Int)
}

/// A request to run one external executable: an absolute path and an argument array, never a
/// shell string (specification section 8.3).
public struct ProcessRequest: Sendable {
    public var executable: URL
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: URL?
    /// Deadline after which the child is stopped with `StopReason.timedOut`. `nil` means none:
    /// full exports rely on user cancellation and stall diagnostics, not deadlines.
    public var timeout: Duration?
    public var standardOutputRetention: OutputRetention
    public var standardErrorRetention: OutputRetention
    /// Wait between interrupt → terminate → kill escalation steps (spec: 2 s each).
    public var escalationInterval: Duration
    /// After the child exits, how long to wait for pipe EOF before killing its process group
    /// (a descendant may still hold the pipes open).
    public var outputDrainGrace: Duration
    /// Live events kept for a slow consumer; older chunks are dropped from the stream only.
    public var eventBufferLimit: Int
    /// Run at utility QoS so long encodes yield the CPU to interactive work (decision D29).
    public var lowPriority: Bool

    public init(
        executable: URL,
        arguments: [String],
        environment: [String: String] = ProcessRequest.minimalEnvironment,
        workingDirectory: URL? = nil,
        timeout: Duration? = nil,
        standardOutputRetention: OutputRetention = .head(1 << 20),
        standardErrorRetention: OutputRetention = .tail(256 << 10),
        escalationInterval: Duration = .seconds(2),
        outputDrainGrace: Duration = .seconds(2),
        eventBufferLimit: Int = 256,
        lowPriority: Bool = false
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.timeout = timeout
        self.standardOutputRetention = standardOutputRetention
        self.standardErrorRetention = standardErrorRetention
        self.escalationInterval = escalationInterval
        self.outputDrainGrace = outputDrainGrace
        self.eventBufferLimit = eventBufferLimit
        self.lowPriority = lowPriority
    }

    /// A predictable environment: stable parsing locale and a system-only PATH.
    /// Nothing from the user's shell or the app's launch environment is propagated, except `HOME` on Linux.
    public static let minimalEnvironment: [String: String] = {
        var environment = [
            "LC_ALL": "C",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        #if os(Linux)
        // Fontconfig finds the person's own fonts through it (burned-in subtitles).
        environment["HOME"] = ProcessInfo.processInfo.environment["HOME"]
        #endif
        return environment
    }()
}

public enum ProcessEvent: Sendable {
    case standardOutput(Data)
    case standardError(Data)
    /// Always the last event, delivered exactly once.
    case terminated(ProcessResult)
}

public struct ProcessResult: Sendable, Hashable {
    public enum Termination: Sendable, Hashable {
        case exited(Int32)
        case signaled(Int32)
    }

    public enum StopReason: String, Sendable, Hashable, Codable {
        case timedOut
        case canceled
    }

    /// The strongest stop signal the runner sent.
    public enum Escalation: Int, Sendable, Hashable, Comparable, Codable {
        case interrupt = 1, terminate, kill
        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public var processID: Int32
    public var termination: Termination
    /// Set only when the runner was asked to stop the child before it exited on its own.
    public var stopReason: StopReason?
    public var escalation: Escalation?
    public var standardOutput: Data
    public var standardError: Data
    public var standardOutputTruncated: Bool
    public var standardErrorTruncated: Bool
    public var standardOutputByteCount: Int
    public var standardErrorByteCount: Int
    /// The child's process group was killed after the child exited: on cancellation, or
    /// because a descendant kept the output pipes open past `outputDrainGrace`.
    public var processGroupKilledAfterExit: Bool
    /// False when EOF never arrived on a pipe; output after the result was built is lost.
    public var outputComplete: Bool
    public var elapsed: Duration

    /// Exit status 0, not stopped by the runner, and all output received. Not proof that a
    /// conversion succeeded: outputs still need verification (specification section 8.3).
    public var succeeded: Bool { termination == .exited(0) && stopReason == nil && outputComplete }

    /// Standard error as text (invalid UTF-8 is replaced).
    public var standardErrorText: String { String(decoding: standardError, as: UTF8.self) }
    /// The last nonempty line of standard error, or "".
    public var lastErrorLine: String { standardErrorText.split(whereSeparator: \.isNewline).last.map(String.init) ?? "" }
}

public struct ProcessLaunchError: Error, Sendable, Hashable, CustomStringConvertible {
    public enum Kind: String, Sendable, Hashable, Codable {
        case notAbsolute
        case invalidArgument
        case notFound
        case permissionDenied
        case badExecutableFormat
        case badArchitecture
        case resourceExhausted
        case other
    }

    public var executable: String
    public var kind: Kind
    public var code: Int32

    public var description: String {
        "\(kind.rawValue) launching \(executable): \(String(cString: strerror(code))) (\(code))"
    }

    static func classify(_ code: Int32) -> Kind {
        switch code {
        case ENOENT, ENOTDIR: .notFound
        case EACCES, EPERM: .permissionDenied
        case ENOEXEC: .badExecutableFormat
        #if canImport(Darwin)
        case EBADARCH: .badArchitecture // Linux reports ENOEXEC.
        #endif
        case EAGAIN, ENOMEM, EMFILE, ENFILE: .resourceExhausted
        default: .other
        }
    }
}

extension Duration {
    var dispatchInterval: DispatchTimeInterval {
        let (seconds, attoseconds) = components
        let nanoseconds = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        guard !nanoseconds.overflow else { return .never }
        return .nanoseconds(Int(clamping: nanoseconds.partialValue + attoseconds / 1_000_000_000))
    }
}
