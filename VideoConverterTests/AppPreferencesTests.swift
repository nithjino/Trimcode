import ConversionCore
import Foundation
import Testing
#if os(Linux)
@testable import Trimcode
#endif

/// Settings › General › Most inputs per timeline (decision D22): 64 by default, clamped to the
/// accepted range, and remembered.
@Suite("App preferences")
@MainActor
struct AppPreferencesTests {
    func suite() -> (UserDefaults, String) {
        let name = "VCAppTests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test func timelineInputLimitDefaultsClampsAndPersists() {
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = AppPreferences(defaults: defaults)
        #expect(preferences.maximumTimelineInputs == EditCompiler.defaultMaximumTimelineInputs)

        preferences.maximumTimelineInputs = 128
        #expect(AppPreferences(defaults: defaults).maximumTimelineInputs == 128, "remembered")

        preferences.maximumTimelineInputs = 5000
        #expect(preferences.maximumTimelineInputs == EditCompiler.timelineInputRange.upperBound)
        #expect(AppPreferences(defaults: defaults).maximumTimelineInputs == EditCompiler.timelineInputRange.upperBound)

        preferences.maximumTimelineInputs = 1
        #expect(preferences.maximumTimelineInputs == EditCompiler.timelineInputRange.lowerBound)

        defaults.set(-7, forKey: "MaximumTimelineInputs") // A hand-edited value is clamped on load.
        #expect(AppPreferences(defaults: defaults).maximumTimelineInputs == EditCompiler.timelineInputRange.lowerBound)
    }

    /// D56: nothing is downloaded or offered until the person turns it on.
    @Test func automaticSubtitlesAreOffUntilChosen() {
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = AppPreferences(defaults: defaults)
        #expect(!preferences.automaticSubtitles)
        preferences.automaticSubtitles = true
        #expect(AppPreferences(defaults: defaults).automaticSubtitles)
    }

    /// D38: half the performance cores and one per 4 GiB of memory, between 1 and 4.
    @Test func concurrencyCapFollowsCoresAndMemory() {
        let gib: UInt64 = 1 << 30
        #expect(AppPreferences.concurrencyCap(performanceCores: 4, memoryBytes: 8 * gib) == 2, "M1 with 8 GB")
        #expect(AppPreferences.concurrencyCap(performanceCores: 4, memoryBytes: 16 * gib) == 2, "base M4: cores limit")
        #expect(AppPreferences.concurrencyCap(performanceCores: 12, memoryBytes: 16 * gib) == 4, "memory limit")
        #expect(AppPreferences.concurrencyCap(performanceCores: 16, memoryBytes: 128 * gib) == 4, "never above 4")
        #expect(AppPreferences.concurrencyCap(performanceCores: 2, memoryBytes: 4 * gib) == 1, "never below 1")
    }

    @Test func concurrentConversionsDefaultToOneAndClamp() {
        let (defaults, name) = suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = AppPreferences(defaults: defaults)
        #expect(preferences.concurrentConversions == 1)
        preferences.concurrentConversions = 99
        #expect(preferences.concurrentConversions == AppPreferences.maximumConcurrentConversions)
        #expect(AppPreferences(defaults: defaults).concurrentConversions == AppPreferences.maximumConcurrentConversions, "remembered")
        preferences.concurrentConversions = 0
        #expect(preferences.concurrentConversions == 1)
    }

    @Test func inMemoryPreferencesUseTheDefault() {
        #expect(AppPreferences(defaults: nil).maximumTimelineInputs == EditCompiler.defaultMaximumTimelineInputs)
    }
}
