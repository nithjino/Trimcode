import ConversionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import ConversionRuntime

/// M1 process edge cases (specification section 12, M1 acceptance; section 13.2 "Process").
@Suite("Process runner", .timeLimit(.minutes(2)))
struct ProcessRunnerTests {
    let runner = ProcessRunner()

    // MARK: Exit status and arguments

    @Test func capturesOutputAndZeroExit() async throws {
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: "/bin/echo"), arguments: ["hello", "wörld with spaces"]))
        #expect(result.succeeded)
        #expect(text(result.standardOutput) == "hello wörld with spaces\n")
        #expect(result.escalation == nil)
    }

    @Test func reportsNonzeroExit() async throws {
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: "/usr/bin/false"), arguments: []))
        #expect(result.termination == .exited(1))
        #expect(!result.succeeded)
    }

    @Test func argumentsAreNotShellInterpreted() async throws {
        let literal = "$(touch /tmp/should-not-exist); `id` | * ; 'quoted' \"double\" -leading"
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: "/bin/echo"), arguments: [literal]))
        #expect(text(result.standardOutput) == literal + "\n")
    }

    @Test func environmentIsMinimalAndStdinClosed() async throws {
        let env = try await runner.run(ProcessRequest(executable: URL(filePath: "/usr/bin/env"), arguments: []))
        #expect(Set(text(env.standardOutput).split(separator: "\n").map(String.init)) == Set(ProcessRequest.minimalEnvironment.map { "\($0)=\($1)" }))
        #expect(Set(ProcessRequest.minimalEnvironment.keys) == (isLinux ? ["LC_ALL", "PATH", "HOME"] : ["LC_ALL", "PATH"]))
        let cat = try await runner.run(ProcessRequest(executable: URL(filePath: "/bin/cat"), arguments: [], timeout: .seconds(5)))
        #expect(cat.succeeded)
        #expect(cat.standardOutput.isEmpty)
    }

    @Test func workingDirectoryIsApplied() async throws {
        let scratch = try Scratch()
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: "/bin/pwd"), arguments: [], workingDirectory: scratch.root))
        #expect(text(result.standardOutput).hasSuffix(scratch.root.lastPathComponent + "\n"))
    }

    /// A busy Mac lowers a process's priority for a moment, so the highest of several readings counts.
    static let priorityReadings = "for i in 1 2 3 4 5 6 7 8; do ps -o pri= -p $$; sleep 0.1; done"
    static func highest(_ readings: String) -> Int? { readings.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }.max() }

    #if os(Linux)
    static func runsAtNormalPriority() throws -> Bool { getpriority(__priority_which_t(PRIO_PROCESS.rawValue), 0) < 10 }
    #else
    /// Foundation starts this child, so a mistake in `Spawner` fails the test instead of skipping it.
    static func runsAtNormalPriority() throws -> Bool {
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", priorityReadings]
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return highest(text) ?? 0 > 20 // 20 is utility, the level `lowPriority` asks for.
    }
    #endif

    /// A descriptor opened elsewhere without close-on-exec must not reach the child.
    @Test func extraDescriptorsAreClosedInTheChild() async throws {
        let descriptor = fcntl(0, F_DUPFD, 100)
        try #require(descriptor >= 100)
        defer { close(descriptor) }
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: "/bin/sh"), arguments: ["-c", "ls /dev/fd"]))
        let open = Set(text(result.standardOutput).split(separator: "\n").map(String.init))
        #expect(open.isSuperset(of: ["0", "1", "2"]) && !open.contains("\(descriptor)"), "\(open)")
    }

    // Under `taskpolicy`, and on GitHub's Macs, every child already runs at low priority, so there is nothing to compare.
    @Test(.enabled(if: try runsAtNormalPriority(), "The test run itself is at low priority"))
    func lowPriorityChildRunsBelowNormalPriority() async throws {
        func priority(low: Bool) async throws -> Int? {
            let result = try await runner.run(ProcessRequest(executable: URL(filePath: "/bin/sh"),
                                                             arguments: ["-c", Self.priorityReadings],
                                                             lowPriority: low))
            return Self.highest(text(result.standardOutput))
        }
        let normal = try #require(try await priority(low: false))
        let low = try #require(try await priority(low: true))
        #expect(low < normal)
    }

    @Test func observerHearsEachCommandAndHowItEnded() async throws {
        let events = Mutex<[ProcessLogEvent]>([])
        let observed = ProcessRunner { event in events.withLock { $0.append(event) } }
        let result = try await observed.run(ProcessRequest(executable: URL(filePath: "/bin/sh"), arguments: ["-c", "echo oops >&2; exit 3"]))
        _ = try? observed.launch(ProcessRequest(executable: URL(filePath: "/nonexistent/ffprobe"), arguments: ["-v", "error"]))
        let seen = events.withLock { $0 }
        try #require(seen.count == 3)
        guard case .launched(let pid, let executable, let arguments) = seen[0] else { Issue.record("\(seen[0])"); return }
        #expect(pid == result.processID && executable == "/bin/sh" && arguments == ["-c", "echo oops >&2; exit 3"])
        guard case .finished(let finishedPID, _, let finished) = seen[1] else { Issue.record("\(seen[1])"); return }
        #expect(finishedPID == pid && finished.termination == .exited(3) && finished.standardErrorText == "oops\n")
        guard case .launchFailed(let missing, let missingArguments, let error) = seen[2] else { Issue.record("\(seen[2])"); return }
        #expect(missing == "/nonexistent/ffprobe" && missingArguments == ["-v", "error"] && error.kind == .notFound)
    }

    // MARK: Launch failures

    @Test func launchFailuresAreClassified() async throws {
        let scratch = try Scratch()
        let plain = try scratch.script("not-executable", "echo hi", executable: false)
        let cases: [(String, [String], ProcessLaunchError.Kind)] = [
            ("/nonexistent/ffmpeg", [], .notFound),
            (plain, [], .permissionDenied),
            ("relative/ffmpeg", [], .notAbsolute),
            ("/bin/echo", ["bad\u{0}argument"], .invalidArgument),
        ]
        for (path, arguments, expected) in cases {
            do {
                _ = try runner.launch(ProcessRequest(executable: URL(filePath: path), arguments: arguments))
                Issue.record("\(path) launched unexpectedly")
            } catch {
                #expect(error.kind == expected, "\(path)")
            }
        }
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func unicodeAndSpacesInExecutablePath() async throws {
        let scratch = try Scratch()
        let tool = try scratch.script("Zoë's tools [x]/my tool", "printf '%s|' \"$@\"")
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: tool), arguments: ["a b", "ü", ""]))
        #expect(result.succeeded)
        #expect(text(result.standardOutput) == "a b|ü||")
    }

    // MARK: Output draining

    @Test func floodedStdoutAndStderrDoNotDeadlock() async throws {
        let scratch = try Scratch()
        let flood = try scratch.script("flood", """
            /usr/bin/head -c 20000000 /dev/zero >&2 &
            /usr/bin/head -c 20000000 /dev/zero
            wait
            """)
        let result = try await runner.run(ProcessRequest(
            executable: URL(filePath: flood), arguments: [], timeout: .seconds(60),
            standardOutputRetention: .head(4096), standardErrorRetention: .tail(8192)
        ))
        #expect(result.succeeded)
        #expect(result.standardOutputByteCount == 20_000_000)
        #expect(result.standardErrorByteCount == 20_000_000)
        #expect(result.standardOutput.count == 4096 && result.standardOutputTruncated)
        #expect(result.standardError.count == 8192 && result.standardErrorTruncated)
    }

    @Test func fragmentedOutputAndSplitUTF8ReassembleIntoLines() async throws {
        let scratch = try Scratch()
        let fragments = try scratch.script("fragments", """
            printf 'progress=con'; sleep 0.05
            printf 'tinue\\r\\nframe=1'; sleep 0.05
            printf '0\\ncaf\\303'; sleep 0.05
            printf '\\251\\nunterminated'
            """)
        let events = try await runner.collectEvents(ProcessRequest(executable: URL(filePath: fragments), arguments: []))
        var splitter = LineSplitter()
        var lines: [String] = []
        var chunks = 0
        for case .standardOutput(let data) in events {
            chunks += 1
            lines += splitter.append(data).map(\.text)
        }
        lines += splitter.finish().map(\.text)
        #expect(chunks >= 3, "output should arrive in several chunks")
        #expect(lines == ["progress=continue", "frame=10", "café", "unterminated"])
    }

    @Test func descendantHoldingPipesIsAwaitedWithinGrace() async throws {
        let scratch = try Scratch()
        let late = try scratch.script("late", "(sleep 0.3; echo late) &\necho early")
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: late), arguments: [], outputDrainGrace: .seconds(5)))
        #expect(result.succeeded)
        #expect(text(result.standardOutput) == "early\nlate\n")
        #expect(!result.processGroupKilledAfterExit)
    }

    @Test func descendantHoldingPipesPastGraceIsKilled() async throws {
        let scratch = try Scratch()
        let lingering = try scratch.script("lingering", "sleep 30 &\necho $!")
        let result = try await runner.run(ProcessRequest(executable: URL(filePath: lingering), arguments: [], outputDrainGrace: .milliseconds(200)))
        #expect(result.termination == .exited(0))
        #expect(result.processGroupKilledAfterExit)
        #expect(result.outputComplete)
        let grandchild = try #require(Int32(text(result.standardOutput).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await processIsGone(grandchild))
    }

    // MARK: Stopping

    @Test func timeoutInterruptsTheChild() async throws {
        let result = try await runner.run(ProcessRequest(
            executable: URL(filePath: "/bin/sleep"), arguments: ["30"], timeout: .milliseconds(200), escalationInterval: .milliseconds(300)
        ))
        #expect(result.stopReason == .timedOut)
        #expect(result.escalation == .interrupt)
        #expect(result.termination == .signaled(SIGINT))
        #expect(result.elapsed < .seconds(3))
    }

    @Test func cancellationLeavesNoOrphanChildOrDescendant() async throws {
        let scratch = try Scratch()
        // Background jobs of a non-interactive shell ignore SIGINT, so the grandchild survives the
        // interrupt; the runner must still clear the process group once the child has exited.
        let parent = try scratch.script("parent", "sleep 60 &\necho $!\nwait")
        let handle = try runner.launch(ProcessRequest(executable: URL(filePath: parent), arguments: [], escalationInterval: .milliseconds(300)))
        var grandchild: Int32?
        for await event in handle.events {
            if case .standardOutput(let data) = event {
                grandchild = Int32(text(data).trimmingCharacters(in: .whitespacesAndNewlines))
                break
            }
        }
        handle.cancel()
        let result = await handle.result()
        #expect(result.stopReason == .canceled)
        #expect(result.processGroupKilledAfterExit)
        #expect(await processIsGone(result.processID))
        #expect(await processIsGone(try #require(grandchild)))
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func signalResistantChildEscalatesToKill() async throws {
        let scratch = try Scratch()
        let stubborn = try scratch.script("stubborn", "trap '' INT TERM\necho ready\nwhile :; do sleep 0.05; done")
        let handle = try runner.launch(ProcessRequest(executable: URL(filePath: stubborn), arguments: [], escalationInterval: .milliseconds(200)))
        for await event in handle.events { if case .standardOutput = event { break } }
        handle.cancel()
        let result = await handle.result()
        #expect(result.escalation == .kill)
        #expect(result.termination == .signaled(SIGKILL))
        #expect(result.elapsed < .seconds(5))
        #expect(await processIsGone(result.processID))
    }

    /// Quit with no export running (code review R01): a signal-resistant preview or probe is
    /// still escalated to SIGKILL and reaped, and nothing can launch afterwards.
    @Test func shutdownReapsSignalResistantChildrenAndRefusesLaterLaunches() async throws {
        let runner = ProcessRunner()
        let scratch = try Scratch()
        let stubborn = try scratch.script("stubborn", "trap '' INT TERM\necho ready\nwhile :; do sleep 0.05; done")
        let handle = try runner.launch(ProcessRequest(executable: URL(filePath: stubborn), arguments: [], escalationInterval: .milliseconds(200)))
        for await event in handle.events { if case .standardOutput = event { break } }
        await runner.shutdown()
        let result = await handle.result()
        #expect(result.escalation == .kill && result.termination == .signaled(SIGKILL))
        #expect(await processIsGone(result.processID))
        #expect(runner.liveProcessIDs.isEmpty)
        #expect(throws: ProcessLaunchError.self) {
            try runner.launch(ProcessRequest(executable: URL(filePath: "/bin/echo"), arguments: ["late"]))
        }
    }

    /// A helper that ends cleanly on interrupt is still canceled: its partial result is never a success.
    @Test func aCanceledChildRunHasNoResult() async throws {
        let scratch = try Scratch()
        let polite = try scratch.script("polite", "trap 'exit 0' INT TERM\ntouch '\(scratch.path("ready"))'\nwhile :; do sleep 0.05; done")
        let run = runner.childRun
        let task = Task { await run(ProcessRequest(executable: URL(filePath: polite), arguments: [])) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: scratch.path("ready")), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        #expect(await task.value == nil)
    }

    @Test func cancelIsIdempotentAndIgnoredAfterExit() async throws {
        let handle = try runner.launch(ProcessRequest(executable: URL(filePath: "/bin/echo"), arguments: ["done"]))
        let result = await handle.result()
        handle.cancel()
        handle.cancel()
        #expect(result.stopReason == nil)
        #expect(await handle.result() == result)
    }

    @Test func taskCancellationOfRunStopsTheChild() async throws {
        let runner = runner
        let task = Task { try await runner.run(ProcessRequest(executable: URL(filePath: "/bin/sleep"), arguments: ["30"])) }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        let result = try await task.value
        #expect(result.stopReason == .canceled)
    }

    @Test func cancellationBeforeLaunchLaunchesNothing() async throws {
        let runner = runner
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.run(ProcessRequest(executable: URL(filePath: "/bin/sleep"), arguments: ["30"]))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(runner.liveProcessIDs.isEmpty)
    }

    // MARK: Terminal events and races

    @Test func exactlyOneTerminalEventAndStableResult() async throws {
        let handle = try runner.launch(ProcessRequest(executable: URL(filePath: "/bin/echo"), arguments: ["x"]))
        var terminals = 0
        var last: ProcessEvent?
        for await event in handle.events {
            if case .terminated = event { terminals += 1 }
            last = event
        }
        #expect(terminals == 1)
        guard case .terminated(let fromStream)? = last else { Issue.record("last event was not terminal"); return }
        let first = await handle.result()
        let second = await handle.result()
        #expect(first == fromStream && second == fromStream)
    }

    @Test func cancelRacingLaunchAndExitAlwaysProducesOneResult() async throws {
        let runner = runner
        await withTaskGroup(of: (Int32, Int).self) { group in
            for index in 0..<200 {
                group.addTask {
                    let handle = try! runner.launch(ProcessRequest(
                        executable: URL(filePath: index.isMultiple(of: 2) ? "/usr/bin/true" : "/bin/sleep"),
                        arguments: index.isMultiple(of: 2) ? [] : ["0.01"],
                        escalationInterval: .milliseconds(100)
                    ))
                    if index.isMultiple(of: 3) { handle.cancel() }
                    var terminals = 0
                    for await event in handle.events { if case .terminated = event { terminals += 1 } }
                    let result = await handle.result()
                    // A cancel that lost the race to a natural exit is not reported as a stop.
                    if result.stopReason == nil {
                        #expect(result.termination == .exited(0))
                    }
                    return (result.processID, terminals)
                }
            }
            for await (pid, terminals) in group {
                #expect(terminals == 1)
                #expect(kill(pid, 0) == -1 && errno == ESRCH, "pid \(pid) still exists after its result")
            }
        }
        await runner.waitForAll()
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func droppedHandleStillRunsToCompletion() async throws {
        let scratch = try Scratch()
        let marker = scratch.path("marker")
        let writer = try scratch.script("writer", "sleep 0.2\necho finished > \"$1\"")
        _ = try runner.launch(ProcessRequest(executable: URL(filePath: writer), arguments: [marker]))
        #expect(runner.liveProcessIDs.count == 1)
        await runner.waitForAll()
        #expect((try? String(contentsOfFile: marker, encoding: .utf8)) == "finished\n")
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func cancelAllStopsEveryChild() async throws {
        let handles = try (0..<3).map { _ in
            try runner.launch(ProcessRequest(executable: URL(filePath: "/bin/sleep"), arguments: ["30"], escalationInterval: .milliseconds(200)))
        }
        #expect(runner.liveProcessIDs.count == 3)
        runner.cancelAll()
        for handle in handles {
            #expect(await handle.result().stopReason == .canceled)
        }
        #expect(runner.liveProcessIDs.isEmpty)
    }

    // MARK: Bounded retention and logs

    @Test func retentionPoliciesAreBounded() {
        var head = RetainedOutput(retention: .head(5))
        var tail = RetainedOutput(retention: .tail(5))
        var discard = RetainedOutput(retention: .discard)
        for chunk in ["abc", "defg", "hij"] {
            head.append(Data(chunk.utf8)); tail.append(Data(chunk.utf8)); discard.append(Data(chunk.utf8))
        }
        #expect(text(head.bounded) == "abcde" && head.truncated && head.totalBytes == 10)
        #expect(text(tail.bounded) == "fghij" && tail.truncated)
        #expect(discard.bounded.isEmpty && discard.truncated)
    }
}
