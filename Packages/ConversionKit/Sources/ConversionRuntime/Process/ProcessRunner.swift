import Darwin
import Foundation
import Synchronization

/// Launches and owns every external process the app runs: probes, version checks, capability
/// queries, previews, and encode passes (specification section 8.3: "track every launched
/// process"). Create one per app (composition root) and inject it; tests create their own.
public final class ProcessRunner: Sendable {
    private struct Live {
        var handles: [UUID: ProcessHandle] = [:]
        /// Set by `shutdown()`: every later launch is refused.
        var closed = false
    }

    private let live = Mutex(Live())
    private let observer: ProcessObserver?

    /// - Parameter observer: told about every launch and result (the app's activity log).
    public init(observer: ProcessObserver? = nil) {
        self.observer = observer
    }

    /// Spawns the child and returns its owned handle. The runner keeps the handle alive until
    /// the child has been reaped and its output drained, even if the caller drops it.
    public func launch(_ request: ProcessRequest) throws(ProcessLaunchError) -> ProcessHandle {
        // `URL(filePath: "relative/x")` silently resolves against the current directory;
        // executables must be absolute as given (specification section 8.1).
        guard request.executable.isFileURL, request.executable.baseURL == nil,
              request.executable.relativePath.hasPrefix("/") else {
            throw ProcessLaunchError(executable: request.executable.relativePath, kind: .notAbsolute, code: EINVAL)
        }
        // Spawn and register under the lock, so a launch racing `shutdown()` is either refused
        // or registered (and then canceled and awaited), never missed.
        let executable = request.executable.path(percentEncoded: false)
        let handle: ProcessHandle
        do throws(ProcessLaunchError) {
            handle = try live.withLock { live throws(ProcessLaunchError) -> ProcessHandle in
                guard !live.closed else {
                    throw ProcessLaunchError(executable: executable, kind: .other, code: ECANCELED)
                }
                let child = try Spawner.spawn(
                    path: executable,
                    arguments: request.arguments,
                    environment: request.environment,
                    workingDirectory: request.workingDirectory?.path(percentEncoded: false),
                    lowPriority: request.lowPriority
                )
                // The observer hears of the launch before the reaper can report its result.
                observer?(.launched(processID: child.processID, executable: executable, arguments: request.arguments))
                let handle = ProcessHandle(child: child, request: request) { [weak self] id, result in
                    _ = self?.live.withLock { $0.handles.removeValue(forKey: id) }
                    self?.observer?(.finished(processID: result.processID, executable: executable, result: result))
                }
                live.handles[handle.id] = handle
                handle.start(child: child, timeout: request.timeout)
                return handle
            }
        } catch {
            observer?(.launchFailed(executable: executable, arguments: request.arguments, error: error))
            throw error
        }
        return handle
    }

    /// Launch, await the result, and cancel the child if the awaiting task is cancelled.
    /// Throws `ProcessLaunchError`, or `CancellationError` if cancelled before launch.
    public func run(_ request: ProcessRequest) async throws -> ProcessResult {
        try Task.checkCancellation()
        let handle = try launch(request)
        return await withTaskCancellationHandler {
            await handle.result()
        } onCancel: {
            handle.cancel()
        }
    }

    /// PIDs of children not yet reaped and drained.
    public var liveProcessIDs: [Int32] {
        live.withLock { $0.handles.values.map(\.processID) }.sorted()
    }

    /// Requests cancellation of every live child.
    public func cancelAll() {
        for handle in live.withLock({ Array($0.handles.values) }) { handle.cancel() }
    }

    /// Waits until every child launched so far has finished.
    public func waitForAll() async {
        for handle in live.withLock({ Array($0.handles.values) }) { _ = await handle.result() }
    }

    /// Quit path: refuses every later launch, cancels every live child (interrupt, then
    /// terminate and kill at the request's escalation steps), and waits until all are reaped.
    public func shutdown() async {
        live.withLock { $0.closed = true }
        cancelAll()
        await waitForAll()
    }

    public var isShutDown: Bool { live.withLock { $0.closed } }
}

/// What a `ProcessRunner` reports to its observer. Called on the launching thread or the
/// child's reaper thread, never the main actor; an observer must return quickly.
public typealias ProcessObserver = @Sendable (ProcessLogEvent) -> Void

public enum ProcessLogEvent: Sendable {
    case launched(processID: Int32, executable: String, arguments: [String])
    /// After the child has been reaped and its output drained.
    case finished(processID: Int32, executable: String, result: ProcessResult)
    case launchFailed(executable: String, arguments: [String], error: ProcessLaunchError)
}
