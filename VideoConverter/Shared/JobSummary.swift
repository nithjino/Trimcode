import ConversionCore
import ConversionRuntime
import Foundation

/// What a job's rows, page, and the activity bar say about it.
enum JobSummary {
    static func short(_ job: QueueJob, status: EncodingStatus?) -> String {
        switch job.state {
        case .queued: "Waiting"
        case .running(.encoding):
            status?.estimate.fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "Encoding"
        case .running(let stage): stage.title
        case .completed: "Saved"
        case .failed: "Failed"
        case .canceled: "Canceled"
        case .interrupted(let interruption): interruption.kind == .outputFound ? "File found" : "Interrupted"
        }
    }

    /// Full status for the detail view and VoiceOver.
    static func status(_ job: QueueJob) -> String {
        switch job.state {
        case .queued: "Waiting"
        case .running(let stage): stage.title
        case .completed: "Completed"
        case .failed: "Failed"
        case .canceled: "Canceled"
        case .interrupted(let interruption):
            switch interruption.kind {
            case .stopped: "Interrupted"
            case .stillRunning: "Interrupted · FFmpeg still running"
            case .outputFound: "Interrupted · converted file found"
            }
        }
    }

    /// "Encoding clip.mp4 · 42% · about 1 min left" (specification section 4.2).
    static func long(_ job: QueueJob, status: EncodingStatus?, stalled: Int?, pass: (number: Int, count: Int)? = nil) -> String {
        if case .running(.encoding) = job.state, status == nil, let pass, pass.count > 1 {
            return "Encoding \(job.plan.outputFileName) · Pass \(pass.number) of \(pass.count)"
        }
        let name = job.plan.outputFileName
        switch job.state {
        case .queued: return "\(name) is waiting"
        case .running(.encoding):
            var parts = ["Encoding \(name)"]
            if let status, status.passCount > 1 { parts.append("Pass \(status.pass) of \(status.passCount)") }
            if let fraction = status?.estimate.fraction { parts.append(fraction.formatted(.percent.precision(.fractionLength(0)))) }
            if let remaining = status?.estimate.remainingSeconds { parts.append(remainingText(remaining)) }
            if let stalled { parts.append("no progress for \(stalled) s, still working") }
            return parts.joined(separator: " · ")
        case .running(let stage): return "\(stage.title) \(name)…"
        case .completed(let output): return "Saved \(output.fileName)"
        case .failed(let failure): return "Conversion failed: \(failure.message)"
        case .canceled: return "Conversion of \(name) canceled"
        case .interrupted: return "Conversion of \(name) was interrupted"
        }
    }

    static func remainingText(_ seconds: Double) -> String {
        if seconds < 60 { return "less than a minute left" }
        let minutes = Int((seconds / 60).rounded())
        guard minutes >= 60 else { return "about \(minutes) min left" }
        return "about \(minutes / 60) hr" + (minutes % 60 == 0 ? "" : " \(minutes % 60) min") + " left"
    }

    /// Everything the failed job's page shows, as plain text.
    static func failureReport(_ job: QueueJob, _ failure: JobFailure) -> String {
        let d = failure.diagnostics
        var lines = ["Status: Failed", "Source: \(job.plan.source.path)", "Settings: \(job.plan.summary)"]
        if let video = job.plan.video { lines.append("Size: \(video.width) × \(video.height)") }
        lines += ["Attempts: \(job.attempts.count)", "", failure.message, failure.recovery, "",
                  "Stage: \(d.stage.title)", "Attempt: \(d.attemptID)"]
        if let status = d.exitStatus { lines.append("Exit: \(status)") }
        if let version = d.toolVersion { lines.append("FFmpeg: \(version)") }
        lines += d.mismatches.map { "• \($0)" }
        if !d.cleanup.isEmpty { lines.append("Cleanup: \(d.cleanup)") }
        if !d.arguments.isEmpty { lines += ["", d.displayCommand] }
        if !d.standardErrorTail.isEmpty { lines += ["", d.standardErrorTail] }
        return lines.joined(separator: "\n")
    }
}
