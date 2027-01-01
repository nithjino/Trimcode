#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Synchronization

/// One owned child process (specification sections 7.3, 7.4, 8.3).
///
/// Lifetime belongs to the `ProcessRunner` that launched it, not to whoever observes it:
/// dropping `events` or abandoning `result()` never abandons the child. `cancel()` reaches
/// the child whether or not anyone is observing.
///
/// Threads: two dedicated blocking readers drain stdout and stderr from launch to EOF, and one
/// dedicated reaper waits for exit. None of them run on the main actor or Swift's cooperative pool.
///
/// Race-free signalling: the reaper first waits with `WNOWAIT`, which observes the exit while
/// leaving the child a zombie. While unreaped, the child's PID and process group ID cannot be
/// reused, so every signal is sent under the state lock and only before `exitObserved`
/// (to the child) or before reaping (to its group). After reaping, nothing is signalled.
public final class ProcessHandle: Sendable, Identifiable {
    public let id = UUID()
    public let processID: Int32
    public let executable: String
    /// Live output chunks followed by exactly one `.terminated` event.
    public let events: AsyncStream<ProcessEvent>

    private let continuation: AsyncStream<ProcessEvent>.Continuation
    private let state: Mutex<State>
    private let eofSignal = DispatchSemaphore(value: 0)
    private let escalationInterval: Duration
    private let outputDrainGrace: Duration
    private let started = ContinuousClock.now
    private let onFinish: @Sendable (UUID, ProcessResult) -> Void

    private struct State {
        var output: RetainedOutput
        var error: RetainedOutput
        var exitObserved = false
        var reaped = false
        var stopReason: ProcessResult.StopReason?
        var escalation: ProcessResult.Escalation?
        var processGroupKilledAfterExit = false
        var result: ProcessResult?
        var waiters: [CheckedContinuation<ProcessResult, Never>] = []
    }

    private enum Stream { case output, error }

    init(child: SpawnedChild, request: ProcessRequest, onFinish: @escaping @Sendable (UUID, ProcessResult) -> Void) {
        processID = child.processID
        executable = request.executable.path(percentEncoded: false)
        escalationInterval = request.escalationInterval
        outputDrainGrace = request.outputDrainGrace
        self.onFinish = onFinish
        state = Mutex(State(
            output: RetainedOutput(retention: request.standardOutputRetention),
            error: RetainedOutput(retention: request.standardErrorRetention)
        ))
        (events, continuation) = AsyncStream.makeStream(
            of: ProcessEvent.self,
            bufferingPolicy: .bufferingNewest(max(1, request.eventBufferLimit))
        )
    }

    /// Starts the readers, the reaper, and the optional deadline. Called once by the runner
    /// after registration, so `onFinish` can never run before the handle is registered.
    func start(child: SpawnedChild, timeout: Duration?) {
        Self.thread("VideoConverter.stdout.\(processID)") { [self] in readUntilEOF(child.standardOutput, .output) }
        Self.thread("VideoConverter.stderr.\(processID)") { [self] in readUntilEOF(child.standardError, .error) }
        Self.thread("VideoConverter.reaper.\(processID)") { [self] in reap() }
        if let timeout {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout.dispatchInterval) { [weak self] in
                self?.stop(.timedOut)
            }
        }
    }

    // MARK: Public control

    /// Idempotent. Sends SIGINT to the child's process group, then SIGTERM and SIGKILL at
    /// `escalationInterval` steps while it is still running. No effect after it has exited.
    public func cancel() {
        stop(.canceled)
    }

    /// Waits for the terminal result. Awaiting is not ownership: cancelling the awaiting task
    /// does not cancel the process (use `ProcessRunner.run` for that coupling).
    public func result() async -> ProcessResult {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> ProcessResult? in
                if let result = state.result { return result }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    public var isFinished: Bool { state.withLock { $0.result != nil } }

    // MARK: Stopping

    func stop(_ reason: ProcessResult.StopReason) {
        let began = state.withLock { state -> Bool in
            guard state.stopReason == nil, !state.exitObserved else { return false }
            state.stopReason = reason
            state.escalation = .interrupt
            kill(-processID, SIGINT)
            return true
        }
        if began { schedule(.terminate) }
    }

    private func schedule(_ step: ProcessResult.Escalation) {
        DispatchQueue.global().asyncAfter(deadline: .now() + escalationInterval.dispatchInterval) { [weak self] in
            self?.escalate(step)
        }
    }

    private func escalate(_ step: ProcessResult.Escalation) {
        let next = state.withLock { state -> ProcessResult.Escalation? in
            guard !state.exitObserved else { return nil }
            state.escalation = step
            kill(-processID, step == .terminate ? SIGTERM : SIGKILL)
            return step == .terminate ? .kill : nil
        }
        if let next { schedule(next) }
    }

    // MARK: Threads

    private static func thread(_ name: String, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.stackSize = 512 * 1024
        thread.start()
    }

    private func readUntilEOF(_ descriptor: Int32, _ stream: Stream) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                deliver(Data(buffer[0..<count]), stream)
            } else if count < 0, errno == EINTR {
                continue
            } else {
                break // EOF, or an unrecoverable read error treated as EOF.
            }
        }
        close(descriptor)
        eofSignal.signal()
    }

    private func deliver(_ data: Data, _ stream: Stream) {
        let accepted = state.withLock { state -> Bool in
            guard state.result == nil else { return false }
            switch stream {
            case .output: state.output.append(data)
            case .error: state.error.append(data)
            }
            return true
        }
        guard accepted else { return }
        switch stream {
        case .output:
            continuation.yield(.standardOutput(data))
        case .error:
            continuation.yield(.standardError(data))
        }
    }

    private func reap() {
        // 1. Observe the exit without reaping: the zombie keeps PID and process group reserved.
        var info = siginfo_t()
        while waitid(P_PID, id_t(processID), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}

        // 2. No more signals to the child. On a requested stop, also clear any descendants.
        state.withLock { state in
            state.exitObserved = true
            if state.stopReason != nil {
                kill(-processID, SIGKILL)
                state.processGroupKilledAfterExit = true
            }
        }

        // 3. Drain both pipes. A lingering descendant holding them open is killed with the group.
        var pendingEOF = 2
        var outputComplete = waitForEOF(&pendingEOF)
        if !outputComplete {
            state.withLock { state in
                kill(-processID, SIGKILL)
                state.processGroupKilledAfterExit = true
            }
            outputComplete = waitForEOF(&pendingEOF)
        }

        // 4. Reap. After this point nothing may signal this PID or group.
        var status: Int32 = 0
        while waitpid(processID, &status, 0) < 0, errno == EINTR {}
        let low = status & 0x7F
        let termination: ProcessResult.Termination = low == 0 ? .exited((status >> 8) & 0xFF) : .signaled(low)
        finish(termination: termination, outputComplete: outputComplete)
    }

    private func waitForEOF(_ pending: inout Int) -> Bool {
        let deadline = DispatchTime.now() + outputDrainGrace.dispatchInterval
        while pending > 0 {
            if eofSignal.wait(timeout: deadline) == .timedOut { return false }
            pending -= 1
        }
        return true
    }

    private func finish(termination: ProcessResult.Termination, outputComplete: Bool) {
        let elapsed = ContinuousClock.now - started
        let (result, waiters) = state.withLock { state -> (ProcessResult, [CheckedContinuation<ProcessResult, Never>]) in
            state.reaped = true
            let result = ProcessResult(
                processID: processID,
                termination: termination,
                stopReason: state.stopReason,
                escalation: state.escalation,
                standardOutput: state.output.bounded,
                standardError: state.error.bounded,
                standardOutputTruncated: state.output.truncated,
                standardErrorTruncated: state.error.truncated,
                standardOutputByteCount: state.output.totalBytes,
                standardErrorByteCount: state.error.totalBytes,
                processGroupKilledAfterExit: state.processGroupKilledAfterExit,
                outputComplete: outputComplete,
                elapsed: elapsed
            )
            state.result = result
            let waiters = state.waiters
            state.waiters = []
            return (result, waiters)
        }
        // Deregister before anyone sees the result, so `liveProcessIDs` and `waitForAll()` never
        // report a child whose result was already delivered (M8 run: a 200-launch race test saw it).
        onFinish(id, result)
        for waiter in waiters { waiter.resume(returning: result) }
        continuation.yield(.terminated(result))
        continuation.finish()
    }
}

/// Bounded in-memory retention for one stream.
struct RetainedOutput: Sendable {
    let retention: OutputRetention
    var data = Data()
    var truncated = false
    var totalBytes = 0

    init(retention: OutputRetention) {
        self.retention = retention
    }

    mutating func append(_ chunk: Data) {
        totalBytes += chunk.count
        switch retention {
        case .discard:
            truncated = truncated || !chunk.isEmpty
        case .head(let limit):
            let room = max(0, limit - data.count)
            if room >= chunk.count {
                data.append(chunk)
            } else {
                data.append(chunk.prefix(room))
                truncated = true
            }
        case .tail(let limit):
            data.append(chunk)
            if data.count > limit {
                // Trim lazily (at 2× the limit) to keep appends amortized O(chunk).
                if data.count > 2 * limit || limit == 0 { data = Data(data.suffix(limit)) }
                truncated = true
            }
        }
    }

    /// Exposed buffers respect the bound exactly.
    var bounded: Data {
        if case .tail(let limit) = retention, data.count > limit { return Data(data.suffix(limit)) }
        return data
    }
}
