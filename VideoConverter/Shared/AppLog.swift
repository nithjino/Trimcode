import ConversionRuntime
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Observation
import Synchronization

/// One line of the activity log (Window › Show Logs).
struct LogEntry: Identifiable, Hashable, Sendable {
    enum Category: String, CaseIterable, Sendable {
        /// Every FFmpeg and FFprobe run: the command, then how it ended.
        case command = "Command"
        case tools = "Tools"
        case workspace = "Workspace"
        case conversion = "Conversion"
    }

    let id: Int
    let date: Date
    let category: Category
    let isError: Bool
    let message: String
    /// The full command, FFmpeg's messages, or what a check found.
    let details: String?

    /// The entry as plain text: what the terminal shows and what Copy and Save write.
    var text: String {
        var text = "\(date.formatted(Self.timestamp)) [\(category.rawValue)]\(isError ? " ERROR" : "") \(message)"
        if let details, !details.isEmpty {
            text += "\n" + details.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n")
        }
        return text
    }

    static let timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current)
}

/// The entries the Logs window shows, newest last. Bounded: the oldest are dropped first.
@MainActor @Observable
final class AppLog {
    static let capacity = 5_000

    private(set) var entries: [LogEntry] = []

    func append(_ entry: LogEntry) {
        // Entries from different threads can arrive slightly out of order; keep them by id.
        if let last = entries.last, last.id > entry.id {
            let index = entries.lastIndex { $0.id < entry.id }.map { $0 + 1 } ?? 0
            entries.insert(entry, at: index)
        } else {
            entries.append(entry)
        }
        // Several at once: each removal makes the Logs window write its whole text again.
        if entries.count > Self.capacity { entries.removeFirst(Self.capacity / 10) }
    }

    func clear() {
        entries.removeAll()
    }
}

/// Records from any thread (process reaper threads, actors, the main actor). Each entry is
/// queued for standard error at once, so starting
/// `VideoConverter.app/Contents/MacOS/VideoConverter` from Terminal shows the log there, and
/// then handed to the main actor for the Logs window.
final class LogSink: Sendable {
    private let nextID = Mutex(0)
    /// Terminal writes happen here, so a paused or unread terminal (`| less`, Ctrl-S) never
    /// blocks a caller: the main actor or a child's reaper thread.
    /// shortcut: entries queue without limit while the terminal is blocked; add a cap if that ever matters.
    private let terminal = DispatchQueue(label: "VideoConverter.log.terminal", qos: .utility)
    private let deliver: @Sendable (LogEntry) -> Void
    /// False when a desktop launch sends standard error to the system's journal (a socket):
    /// commands name the person's files, which don't belong there.
    private let printsEntries: Bool

    init(store: AppLog) {
        var status = stat()
        printsEntries = fstat(STDERR_FILENO, &status) != 0 || status.st_mode & mode_t(S_IFMT) != mode_t(S_IFSOCK)
        deliver = { [store] entry in Task { @MainActor in store.append(entry) } }
        // A closed pipe on standard error must not stop the app (SIGPIPE); writes then fail quietly.
        #if canImport(Darwin)
        _ = fcntl(STDERR_FILENO, F_SETNOSIGPIPE, 1)
        #else
        signal(SIGPIPE, SIG_IGN) // Children get the default back (`Spawner`).
        #endif
    }

    func record(_ category: LogEntry.Category, _ message: String, details: String? = nil, isError: Bool = false) {
        let entry = nextID.withLock { id in
            id += 1
            let entry = LogEntry(id: id, date: .now, category: category, isError: isError, message: message, details: details)
            // Queued under the lock, so the terminal shows entries in ID order.
            if printsEntries { terminal.async { Self.writeToStandardError(entry.text + "\n") } }
            return entry
        }
        deliver(entry)
    }

    /// What `ProcessRunner` reports: each command as it starts, then how it ended.
    var processObserver: ProcessObserver {
        { [self] event in
            switch event {
            case .launched(let processID, let executable, let arguments):
                record(.command, "Started \(Self.toolName(executable)) (process \(processID))",
                       details: ([executable] + arguments).map(JobDiagnostics.quoted).joined(separator: " "))
            case .finished(let processID, let executable, let result):
                let seconds = Double(result.elapsed.components.seconds) + Double(result.elapsed.components.attoseconds) / 1e18
                let ending = switch (result.stopReason, result.termination) {
                case (.canceled?, _): "was stopped"
                case (.timedOut?, _): "timed out and was stopped"
                case (nil, .exited(let status)): "exited with status \(status)"
                case (nil, .signaled(let signal)): "was ended by signal \(signal)"
                }
                var details: [String] = []
                if !result.outputComplete { details.append("Its output did not finish arriving.") }
                let errors = result.standardErrorText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !errors.isEmpty {
                    details.append((result.standardErrorTruncated ? "Standard error (end):\n" : "Standard error:\n") + String(errors.suffix(8_000)))
                }
                record(.command, "\(Self.toolName(executable)) (process \(processID)) \(ending) after \(seconds.formatted(.number.precision(.fractionLength(2)))) s",
                       details: details.isEmpty ? nil : details.joined(separator: "\n"),
                       isError: !result.succeeded && result.stopReason != .canceled)
            case .launchFailed(let executable, let arguments, let error):
                record(.command, "Could not start \(Self.toolName(executable)): \(error)",
                       details: ([executable] + arguments).map(JobDiagnostics.quoted).joined(separator: " "), isError: true)
            }
        }
    }

    private static func toolName(_ executable: String) -> String {
        (executable as NSString).lastPathComponent
    }

    private static func writeToStandardError(_ text: String) {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let written = bytes.withUnsafeBytes { write(STDERR_FILENO, $0.baseAddress, $0.count) }
            if written > 0 {
                bytes = bytes.dropFirst(written)
            } else if written < 0, errno == EINTR {
                continue
            } else {
                return // Closed or not writable: the Logs window still has the entry.
            }
        }
    }
}
