import ConversionCore
import Foundation
import Testing
@testable import ConversionRuntime

/// Discovery against test-only fake executables.
@Suite("Tool discovery", .timeLimit(.minutes(1)))
struct ToolDiscoveryTests {
    let runner = ProcessRunner()

    func discovery(known: [String] = [], path: String? = nil, timeout: Duration = .seconds(5)) -> ToolDiscovery {
        ToolDiscovery(runner: runner, policy: ToolSearchPolicy(knownDirectories: known), environmentPATH: path, versionTimeout: timeout)
    }

    @Test func prefersSiblingPairOverEarlierSplitDirectories() async throws {
        let scratch = try Scratch()
        try scratch.fakeFFmpeg("first/ffmpeg", version: "1.0")
        try scratch.fakeFFmpeg("pair dir é/ffmpeg", version: "2.0")
        try scratch.fakeFFmpeg("pair dir é/ffprobe", kind: .ffprobe, version: "2.0")
        let report = await discovery(known: [scratch.path("first"), scratch.path("pair dir é")]).discover()
        #expect(report.pairing == .sibling)
        #expect(report.ffmpeg.resolved?.version.versionText == "2.0")
        #expect(report.ffprobe.resolved?.path.contains("pair dir é") == true)
        #expect(!report.usedExplicitSelection)
    }

    @Test func labelsSplitInstallationsFromSparsePATHAndCustomLocations() async throws {
        let scratch = try Scratch()
        try scratch.fakeFFmpeg("usr/local/bin/ffmpeg", version: "9.0.2")
        try scratch.fakeFFmpeg("Custom Tools/ffprobe", kind: .ffprobe, version: "9.0.2")
        let path = "/nonexistent/bin:\(scratch.path("usr/local/bin")):\(scratch.path("Custom Tools"))"
        let report = await discovery(path: path).discover()
        #expect(report.isReady)
        #expect(report.pairing == .split)
        #expect(report.fingerprint != nil)
    }

    @Test func noSearchLocationsMeansMissingTools() async {
        let report = await discovery().discover()
        #expect(!report.isReady)
        #expect(report.pairing == .incomplete)
        #expect(report.ffmpeg == .problem(.notFound(searchedDirectories: [])))
        #expect(report.fingerprint == nil)
    }

    @Test func distinguishesFailureKinds() async throws {
        let scratch = try Scratch()
        let impostor = try scratch.script("impostor", "echo 'usage: something else'")
        let failing = try scratch.script("failing", "echo 'boom' >&2\nexit 3")
        let plain = try scratch.script("plain", "echo hi", executable: false)
        // Killed, not aborted: macOS shows a "quit unexpectedly" dialog for an abort, over whatever is on the screen.
        let dyld = try scratch.script("dyld", "echo 'dyld[1]: Library not loaded: @rpath/libavdevice.62.dylib' >&2\nkill -KILL $$")
        let loader = try scratch.script("loader", "echo 'ffmpeg: error while loading shared libraries: libavdevice.so.62: cannot open shared object file' >&2\nexit 127")
        let killed = try scratch.script("killed", "kill -KILL $$")
        let hang = try scratch.script("hang", "sleep 30")
        // Under a concurrent background-priority test run, an aborting child can take
        // longer than 300 ms to finish and drain. Only the deliberate hang needs that limit.
        let normalDiscovery = discovery(timeout: .seconds(5))

        func check(_ path: String, _ matches: (ToolProblem) -> Bool) async {
            let status = await normalDiscovery.validate(kind: .ffmpeg, path: path)
            #expect(status.problem.map(matches) == true, "\(path): \(status)")
        }
        await check(impostor) { if case .notFFmpegOutput = $0 { true } else { false } }
        await check(failing) { if case .nonzeroExit(_, 3, let excerpt) = $0 { excerpt.contains("boom") } else { false } }
        await check(plain) { $0 == .notExecutable(path: plain) }
        await check(dyld) { if case .missingLibrary(_, let excerpt) = $0 { excerpt.contains("libavdevice") } else { false } }
        await check(loader) { if case .missingLibrary(_, let excerpt) = $0 { excerpt.contains("libavdevice") } else { false } }
        await check(killed) { if case .killedBySystem(_, SIGKILL, _) = $0 { true } else { false } }
        let hungStatus = await discovery(timeout: .milliseconds(300)).validate(kind: .ffmpeg, path: hang)
        #expect(hungStatus.problem == .timedOut(path: hang))
        await check("relative/ffmpeg") { $0 == .notAbsolute(path: "relative/ffmpeg") }
        await check(scratch.root.path(percentEncoded: false)) { if case .notExecutable = $0 { true } else { false } }
        #expect(runner.liveProcessIDs.isEmpty)
    }

    @Test func launchErrorsMapToSpecificProblems() {
        let cases: [(ProcessLaunchError.Kind, ToolProblem)] = [
            (.permissionDenied, .permissionDenied(path: "/x")),
            (.badArchitecture, .wrongArchitecture(path: "/x")),
            (.badExecutableFormat, .badExecutableFormat(path: "/x")),
            (.notFound, .notExecutable(path: "/x")),
        ]
        for (kind, problem) in cases {
            #expect(ToolDiscovery.problem(for: ProcessLaunchError(executable: "/x", kind: kind, code: 0), path: "/x") == problem)
        }
    }

    @Test func brokenExplicitSelectionDoesNotFallBack() async throws {
        let scratch = try Scratch()
        try scratch.fakeFFmpeg("good/ffmpeg", version: "1.0")
        let ffprobe = try scratch.fakeFFmpeg("good/ffprobe", kind: .ffprobe, version: "1.0")
        let report = await discovery(known: [scratch.path("good")])
            .discover(explicit: ToolSelection(ffmpegPath: "/nonexistent/ffmpeg", ffprobePath: ffprobe))
        #expect(report.ffmpeg == .problem(.notExecutable(path: "/nonexistent/ffmpeg")))
        #expect(report.ffprobe.resolved != nil)
        #expect(report.pairing == .incomplete)
        #expect(report.usedExplicitSelection)
    }

    @Test func fingerprintFollowsSymlinkIdentity() async throws {
        let scratch = try Scratch()
        let real = try scratch.fakeFFmpeg("Cellar/ffmpeg/9.0.2/bin/ffmpeg", version: "9.0.2")
        try scratch.symlink("bin/ffmpeg", to: real)
        let tool = try #require(await discovery().validate(kind: .ffmpeg, path: scratch.path("bin/ffmpeg")).resolved)
        #expect(tool.path == scratch.path("bin/ffmpeg"))
        #expect(tool.resolvedPath.hasSuffix("/Cellar/ffmpeg/9.0.2/bin/ffmpeg"))
        #expect(tool.fingerprint.versionText == "9.0.2")
        #expect(tool.versionSupport == .tested(major: 9))
        #expect(tool.fingerprint.size > 0 && tool.fingerprint.inode > 0)
    }

    @Test func untestedVersionsAreLabeledNotRejected() async throws {
        let scratch = try Scratch()
        let snapshot = try scratch.fakeFFmpeg("ffmpeg", version: "N-118000-gdeadbeef")
        let tool = try #require(await discovery().validate(kind: .ffmpeg, path: snapshot).resolved)
        #expect(tool.versionSupport == ToolVersionSupport.classify("N-118000-gdeadbeef"), "labeled untested")
    }
}
