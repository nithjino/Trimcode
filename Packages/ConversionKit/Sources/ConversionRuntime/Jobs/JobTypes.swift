import ConversionCore
import Foundation

/// Named stage shown to the person (specification sections 4.3, 9.2).
public enum JobStage: String, Sendable, Hashable, Codable {
    case preparing
    case encoding
    case verifying
    case publishing
}

public struct EncodingStatus: Sendable, Hashable {
    public var position: MediaTime?
    public var estimate: ProgressEstimate
    public var speed: Double?
    public var elapsedSeconds: Double
    /// "Pass 1 of 2" (section 4.4); each pass reports its own progress from zero.
    public var pass = 1
    public var passCount = 1
}

public enum JobEvent: Sendable {
    case stage(JobStage)
    /// A pass of a two-pass encode starts (always after `.stage(.encoding)`).
    case pass(Int, of: Int)
    case progress(EncodingStatus)
    /// No new progress for this many seconds. Slow is not failure: nothing is stopped.
    case stalled(seconds: Int)
    /// Something the person should know about this attempt that does not stop it, such as
    /// installed fonts standing in for oversized attached ones (specification section 6.4).
    case note(String)
    /// Always the last event, delivered exactly once.
    case finished(JobOutcome)
}

public struct PublishedOutput: Sendable, Hashable, Codable {
    public var path: String
    public var size: Int64
    public var duration: MediaTime?
    public var attemptID: String
    /// Another file took the reserved name after reservation; a new name was used.
    public var renamedForCollision: Bool
    /// Cancel was requested after publication had begun; the finished file was kept.
    public var cancelArrivedDuringPublication: Bool
    /// Target size the person chose, when they kept a larger result anyway (M7).
    public var exceededTargetBytes: Int64?

    public var fileName: String { OutputNaming.fileName(ofPath: path) }

    /// A file found at its destination after the app stopped: adopted by the person, or a held
    /// result whose save finished just before a crash. Never a second success.
    static func found(at path: String, size: Int64, plan: ConversionPlan, attemptID: String,
                      exceededTargetBytes: Int64? = nil) -> PublishedOutput {
        PublishedOutput(path: path, size: size, duration: plan.expected.duration, attemptID: attemptID,
                        renamedForCollision: (path as NSString).lastPathComponent != plan.outputFileName,
                        cancelArrivedDuringPublication: false, exceededTargetBytes: exceededTargetBytes)
    }
}

/// Everything needed to explain a failure without exposing it as primary copy (section 11).
public struct JobDiagnostics: Sendable, Hashable, Codable {
    public var stage: JobStage
    public var attemptID: String
    public var toolVersion: String?
    public var arguments: [String]
    public var exitStatus: String?
    public var standardErrorTail: String
    public var mismatches: [String]
    public var cleanup: String

    /// Display-only shell rendering of the command (never executed; specification section 11).
    public var displayCommand: String {
        arguments.map(Self.quoted).joined(separator: " ")
    }

    public static func quoted(_ token: String) -> String {
        let safe = token.allSatisfy { $0.isLetter || $0.isNumber || "-_./:=+,%@".contains($0) }
        return safe && !token.isEmpty ? token : "'" + token.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

public struct JobFailure: Error, Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable {
        case toolsChanged, sourceChanged, destinationMissing, destinationNotWritable, destinationUnsupported
        case insufficientSpace, diskFull, encodeFailed, verificationFailed, publicationFailed, internalError
        /// The checked result is larger than the target size; it is held privately (M7).
        case oversize
    }

    public var kind: Kind
    public var message: String
    public var recovery: String
    public var diagnostics: JobDiagnostics
    /// An oversize result kept in the attempt's private staging directory until the person
    /// saves it under a new name, retries smaller, or discards it (section 5.4).
    public var held: HeldOutput?
}

public struct HeldOutput: Sendable, Hashable, Codable {
    public var attemptID: String
    public var stagingDirectory: String
    public var path: String
    public var bytes: Int64
    public var targetBytes: Int64
}

public struct CancellationReport: Sendable, Hashable, Codable {
    public var stage: JobStage
    /// Attempt-owned partial files and the staging directory were removed.
    public var cleanedUp: Bool
}

public enum JobOutcome: Sendable, Hashable {
    case completed(PublishedOutput)
    case failed(JobFailure)
    case canceled(CancellationReport)
}
