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

/// M10 long-job resource checks (specification sections 10, 13.3): during a 4K conversion the
/// app's own memory stays bounded (progress and stderr are retained in bounded buffers, frames
/// never pass through the app), and a cancel stops FFmpeg within the graceful budget.
@Suite(
    "Resource integration",
    .integrationFixtures,
    .timeLimit(.minutes(15)),
    .serialized
)
struct ResourceIntegrationTests: IntegrationSuite {
    let runner = ProcessRunner()

    /// This process's physical footprint (what Activity Monitor shows as Memory).
    static func footprint() -> Int64 {
        #if os(Linux)
        let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
        let line = status.split(separator: "\n").first { $0.hasPrefix("RssAnon:") } ?? ""
        return (Int64(line.filter(\.isNumber)) ?? 0) * 1024
        #else
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
        #endif
    }

    func job(seconds: Int, scratch: Scratch) async throws -> (ConversionJob, ConversionPlan, String) {
        let source = scratch.path("uhd.mp4")
        let made = try await runner.run(ProcessRequest(executable: URL(filePath: tools.ffmpegPath), arguments: [
            "-hide_banner", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=3840x2160:rate=30:duration=\(seconds)",
            "-f", "lavfi", "-i", "sine=duration=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-shortest", "file:" + source,
        ], timeout: .seconds(300)))
        guard made.succeeded else { throw PlanningFixtures.Failure("4K source: \(String(decoding: made.standardError, as: UTF8.self))") }
        let service = ToolchainService(runner: runner, discovery: ToolDiscovery(runner: runner, policy: .none, environmentPATH: nil), store: nil)
        await service.setExplicitSelection(tools)
        let snapshot = await service.validatedSnapshot()
        let asset = try await MediaInspector(runner: runner).inspect(path: source, ffprobePath: tools.ffprobePath, assetID: "uhd")
        let out = scratch.path("Out")
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        var draft = ConversionDraft.make(for: asset, outputDirectory: out)
        draft.edit { $0.video.speed = "veryfast" }
        guard case .planned(let plan) = Planner.plan(draft, in: Planner.Context(asset: asset, toolchain: snapshot.fingerprint,
                                                                                capabilities: snapshot.capabilities?.capabilities), planID: "uhd") else {
            throw PlanningFixtures.Failure("not planned")
        }
        return (ConversionJob(plan: plan, runner: runner, toolchain: service, outputArea: OutputArea(minimumFreeBytes: 1)), plan, out)
    }

    @Test func a4KConversionKeepsTheAppsMemoryBounded() async throws {
        let scratch = try Scratch()
        let (job, _, out) = try await job(seconds: 20, scratch: scratch)
        let baseline = Self.footprint()
        let peak = Mutex<Int64>(baseline)
        let sampler = Task {
            while !Task.isCancelled {
                let now = Self.footprint()
                peak.withLock { $0 = max($0, now) }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        var progressEvents = 0
        async let collected: Int = { var count = 0; for await event in job.events { if case .progress = event { count += 1 } }; return count }()
        let outcome = await job.run()
        progressEvents = await collected
        sampler.cancel()
        guard case .completed(let output) = outcome else { Issue.record("\(outcome)"); return }
        let growth = peak.withLock { $0 } - baseline
        print("MEASURED 4K conversion: app memory growth \(growth >> 20) MB (baseline \(baseline >> 20) MB), \(progressEvents) progress events")
        #expect(growth < 64 << 20, "the app's memory grew by \(growth >> 20) MB during a 4K conversion (frames stay in FFmpeg)")
        #expect(progressEvents > 5, "progress kept arriving (\(progressEvents) events)")
        #expect(output.size > 0 && ((try? FileManager.default.contentsOfDirectory(atPath: out)) ?? []).count == 1)
        await runner.waitForAll()
    }

    @Test func cancelStopsA4KEncodeWithinTheGracefulBudget() async throws {
        let scratch = try Scratch()
        let (job, _, out) = try await job(seconds: 30, scratch: scratch)
        async let outcome = job.run()
        // Cancel once encoding is under way.
        var encoding = false
        for await event in job.events {
            if case .progress = event { encoding = true; break }
        }
        #expect(encoding)
        let start = ContinuousClock.now
        job.cancel()
        let result = await outcome
        let elapsed = ContinuousClock.now - start
        print("MEASURED 4K cancel: outcome after \(elapsed)")
        guard case .canceled(let report) = result else { Issue.record("\(result)"); return }
        #expect(report.cleanedUp && ((try? FileManager.default.contentsOfDirectory(atPath: out)) ?? []).isEmpty)
        // Interrupt, then terminate after 2 s, then kill after 2 more: 4 s plus scheduling slack.
        #expect(elapsed < .milliseconds(4_500), "canceled in \(elapsed)")
        await runner.waitForAll()
        #expect(runner.liveProcessIDs.isEmpty, "no FFmpeg left running")
    }
}
