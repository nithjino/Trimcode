import ConversionCore
import Foundation
import Testing
@testable import ConversionRuntime

@Suite("Toolchain service", .timeLimit(.minutes(1)))
struct ToolchainServiceTests {
    let runner = ProcessRunner()

    func service(known: [String], store: ToolConfigurationStore? = nil) -> ToolchainService {
        ToolchainService(
            runner: runner,
            discovery: ToolDiscovery(runner: runner, policy: ToolSearchPolicy(knownDirectories: known), environmentPATH: nil),
            store: store
        )
    }

    /// A Homebrew-like layout: bin/ffmpeg and bin/ffprobe symlink into a versioned Cellar.
    func installCellar(_ scratch: Scratch, version: String, encoders: [String]) throws {
        let ffmpeg = try scratch.fakeFFmpeg("Cellar/ffmpeg/\(version)/bin/ffmpeg", version: version, encoders: encoders)
        let ffprobe = try scratch.fakeFFmpeg("Cellar/ffmpeg/\(version)/bin/ffprobe", kind: .ffprobe, version: version)
        try scratch.symlink("bin/ffmpeg", to: ffmpeg)
        try scratch.symlink("bin/ffprobe", to: ffprobe)
    }

    @Test func homebrewSymlinkChangeInvalidatesCapabilities() async throws {
        let scratch = try Scratch()
        try installCellar(scratch, version: "9.0.2", encoders: ["libx264"])
        let service = service(known: [scratch.path("bin")])

        let first = await service.refresh()
        #expect(first.capabilities?.capabilities?.listsEncoder("libx264") == true)
        #expect(await service.capabilityCollections == 1)

        // Unchanged tools: Check Again and the pre-attempt check reuse the cached inventory.
        _ = await service.refresh()
        let unchanged = await service.validatedSnapshot()
        #expect(unchanged.fingerprint == first.fingerprint)
        #expect(await service.capabilityCollections == 1)

        // `brew upgrade`: the symlinks now point at a new Cellar version with different encoders.
        try installCellar(scratch, version: "9.1.0", encoders: ["libx265"])
        let upgraded = await service.validatedSnapshot()
        #expect(await service.capabilityCollections == 2)
        #expect(upgraded.fingerprint != first.fingerprint)
        #expect(upgraded.discovery.ffmpeg.resolved?.version.versionText == "9.1.0")
        #expect(upgraded.capabilities?.capabilities?.listsEncoder("libx265") == true)
        #expect(upgraded.capabilities?.capabilities?.listsEncoder("libx264") == false)
    }

    @Test func inPlaceReplacementIsDetected() async throws {
        let scratch = try Scratch()
        try scratch.fakeFFmpeg("bin/ffmpeg", version: "9.0.2")
        try scratch.fakeFFmpeg("bin/ffprobe", kind: .ffprobe, version: "9.0.2")
        let service = service(known: [scratch.path("bin")])
        let first = await service.refresh()
        try scratch.fakeFFmpeg("bin/ffmpeg", version: "9.0.3", encoders: ["libx264", "libx265"])
        let second = await service.validatedSnapshot()
        #expect(second.fingerprint != first.fingerprint)
        #expect(await service.capabilityCollections == 2)
    }

    @Test func unparseableListingsLeaveToolsReady() async throws {
        let scratch = try Scratch()
        try scratch.fakeFFmpeg("bin/ffmpeg", version: "9.0.2", garbageListings: true)
        try scratch.fakeFFmpeg("bin/ffprobe", kind: .ffprobe, version: "9.0.2")
        let service = service(known: [scratch.path("bin")])
        let snapshot = await service.refresh()
        #expect(snapshot.isReady)
        _ = await service.refresh()
        #expect(await service.capabilityCollections == 2, "Check Again tries a failed listing again")
        guard case .unavailable(let reason)? = snapshot.capabilities else {
            Issue.record("expected unavailable capabilities, got \(String(describing: snapshot.capabilities))"); return
        }
        #expect(reason.contains("missingHeader"))
    }

    @Test func missingToolsHaveNoCapabilities() async {
        let snapshot = await service(known: []).refresh()
        #expect(!snapshot.isReady)
        #expect(snapshot.capabilities == nil)
        #expect(snapshot.fingerprint == nil)
    }

    @Test func explicitSelectionPersistsAndBrokenSelectionDoesNotFallBack() async throws {
        let scratch = try Scratch()
        try installCellar(scratch, version: "9.0.2", encoders: ["libx264"])
        let custom = try scratch.fakeFFmpeg("Custom/ffmpeg", version: "7.1")
        let customProbe = try scratch.fakeFFmpeg("Custom/ffprobe", kind: .ffprobe, version: "7.1")
        let store = ToolConfigurationStore(suiteName: "VCTests-\(UUID().uuidString)")

        let service = service(known: [scratch.path("bin")], store: store)
        let explicit = await service.setExplicitSelection(ToolSelection(ffmpegPath: custom, ffprobePath: customProbe))
        #expect(explicit.discovery.pairing == .explicit)
        #expect(explicit.discovery.ffmpeg.resolved?.versionSupport == .untested(reason: "FFmpeg 7 has not been tested with Trimcode."))

        // A new launch reads the persisted preference.
        let relaunched = self.service(known: [scratch.path("bin")], store: store)
        #expect(await relaunched.configuration.explicitSelection?.ffmpegPath == custom)

        // The chosen file disappears: report it; never switch to the Homebrew pair silently.
        try FileManager.default.removeItem(atPath: custom)
        let broken = await relaunched.refresh()
        #expect(!broken.isReady)
        #expect(broken.discovery.usedExplicitSelection)
        #expect(broken.discovery.ffmpeg == .problem(.notExecutable(path: custom)))

        // Reset to automatic discovery finds the Homebrew pair again.
        let automatic = await relaunched.setExplicitSelection(nil)
        #expect(automatic.isReady && automatic.discovery.pairing == .sibling)
    }

    @Test func configurationOverrideNeverTouchesTheSavedPreference() async throws {
        let store = ToolConfigurationStore(suiteName: "VCTests-\(UUID().uuidString)")
        let saved = ToolConfiguration(explicitSelection: ToolSelection(ffmpegPath: "/saved/ffmpeg", ffprobePath: "/saved/ffprobe"))
        store.save(saved)
        let service = ToolchainService(
            runner: runner,
            discovery: ToolDiscovery(runner: runner, policy: .none, environmentPATH: nil),
            store: store,
            configurationOverride: ToolConfiguration()
        )
        #expect(await service.configuration.explicitSelection == nil)
        await service.setExplicitSelection(ToolSelection(ffmpegPath: "/other/ffmpeg", ffprobePath: "/other/ffprobe"))
        #expect(store.load().configuration == saved)
    }

    // MARK: Freshness (code review R12)

    /// A pair whose every run takes `delay` seconds before behaving like `fast`.
    func slowPair(_ scratch: Scratch, _ directory: String, delay: String, wrapping ffmpeg: String, _ ffprobe: String) throws -> ToolSelection {
        let slowFFmpeg = try scratch.script("\(directory)/ffmpeg", "sleep \(delay)\nexec '\(ffmpeg)' \"$@\"")
        let slowFFprobe = try scratch.script("\(directory)/ffprobe", "sleep \(delay)\nexec '\(ffprobe)' \"$@\"")
        return ToolSelection(ffmpegPath: slowFFmpeg, ffprobePath: slowFFprobe)
    }

    @Test func aSlowRefreshForAnOlderSelectionNeverReplacesTheNewerOne() async throws {
        let scratch = try Scratch()
        let ffmpegA = try scratch.fakeFFmpeg("A/ffmpeg", version: "9.0.1", encoders: ["libx264"])
        let ffprobeA = try scratch.fakeFFmpeg("A/ffprobe", kind: .ffprobe, version: "9.0.1")
        let ffmpegB = try scratch.fakeFFmpeg("B/ffmpeg", version: "9.0.2", encoders: ["libx265"])
        let ffprobeB = try scratch.fakeFFmpeg("B/ffprobe", kind: .ffprobe, version: "9.0.2")
        let slowA = try slowPair(scratch, "SlowA", delay: "0.5", wrapping: ffmpegA, ffprobeA)
        let fastB = ToolSelection(ffmpegPath: ffmpegB, ffprobePath: ffprobeB)
        let service = service(known: [])

        async let a = service.setExplicitSelection(slowA)
        try await Task.sleep(for: .milliseconds(150)) // A's discovery is running.
        let b = await service.setExplicitSelection(fastB)
        let afterA = await a
        let current = await service.snapshot
        let selection = await service.configuration.explicitSelection
        #expect(selection == fastB)
        #expect(b.discovery.ffmpeg.resolved?.path == ffmpegB)
        #expect(current?.discovery.ffmpeg.resolved?.path == ffmpegB, "B stays installed")
        #expect(afterA.fingerprint == b.fingerprint, "A's caller is answered for the current configuration")
        #expect(current?.capabilities?.capabilities?.listsEncoder("libx265") == true)
        #expect(await service.snapshot?.fingerprint == b.fingerprint)
    }

    @Test func concurrentRefreshesShareOneDiscoveryAndInventory() async throws {
        let scratch = try Scratch()
        let ffmpeg = try scratch.fakeFFmpeg("Fast/ffmpeg", version: "9.0.2")
        let ffprobe = try scratch.fakeFFmpeg("Fast/ffprobe", kind: .ffprobe, version: "9.0.2")
        _ = try slowPair(scratch, "bin", delay: "0.3", wrapping: ffmpeg, ffprobe) // Found by automatic discovery.
        let service = service(known: [scratch.path("bin")])
        async let one = service.refresh()
        async let two = service.refresh()
        async let three = service.validatedSnapshot()
        let results = await [one, two, three]
        #expect(Set(results.map(\.fingerprint)).count == 1 && results[0].isReady)
        #expect(await service.discoveries == 1, "one discovery for three concurrent callers")
        #expect(await service.capabilityCollections == 1)
        _ = await service.refresh()
        #expect(await service.discoveries == 2, "a later Check Again still rediscovers")
    }
}

@Suite("Tool configuration store")
struct ToolConfigurationStoreTests {
    func freshStore() -> (ToolConfigurationStore, UserDefaults) {
        let suite = "VCTests-\(UUID().uuidString)"
        return (ToolConfigurationStore(suiteName: suite), UserDefaults(suiteName: suite)!)
    }

    @Test func roundTrips() {
        let (store, _) = freshStore()
        #expect(store.load().configuration.explicitSelection == nil)
        let chosen = ToolConfiguration(explicitSelection: ToolSelection(ffmpegPath: "/opt/x/ffmpeg", ffprobePath: "/opt/x/ffprobe"))
        store.save(chosen)
        let loaded = store.load()
        #expect(loaded.configuration == chosen && loaded.issue == nil)
    }

    @Test func corruptAndNewerSchemaAreReportedNotReplaced() {
        let (store, defaults) = freshStore()
        defaults.set(Data("not json".utf8), forKey: ToolConfigurationStore.key)
        #expect(store.load().issue == .unreadable("The saved tool preference could not be read."))
        #expect(defaults.data(forKey: ToolConfigurationStore.key) == Data("not json".utf8))
        defaults.set(Data(#"{"schemaVersion": 99}"#.utf8), forKey: ToolConfigurationStore.key)
        #expect(store.load().issue == .unsupportedSchema(99))
        #expect(store.load().configuration.explicitSelection == nil)
    }
}
