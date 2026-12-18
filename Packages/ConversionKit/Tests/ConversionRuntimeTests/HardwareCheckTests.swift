import Foundation
import Testing
@testable import ConversionCore
@testable import ConversionRuntime

/// M7: a hardware encoder that FFmpeg lists but that cannot encode on this Mac is detected by
/// the smoke test and explained, never silently replaced (specification section 8.2). Real
/// VideoToolbox runs are in `AdvancedEncodingIntegrationTests`.
@Suite("Hardware encoder check")
struct HardwareCheckTests {
    let runner = ProcessRunner()
    let toolchain = QueueFixtures.toolchain

    func listing(_ encoders: [String]) -> CapabilitySet {
        CapabilitySet(encoders: Dictionary(uniqueKeysWithValues: encoders.map {
            ($0, CapabilitySet.CodecEntry(name: $0, mediaType: .video, isExperimental: false, codec: "h264", description: ""))
        }), muxers: ["mp4"], filters: [])
    }

    @Test func listedButUnusableHardwareIsActionable() async throws {
        let scratch = try Scratch()
        let ffmpeg = try scratch.script("ffmpeg", """
            echo "[h264_videotoolbox @ 0x600] Error: cannot create compression session: -12902" >&2
            echo "Error while opening encoder - maybe incorrect parameters such as bit_rate, rate, width or height" >&2
            exit 187
            """)
        let check = HardwareEncoderCheck(runner: runner)
        let statuses = await check.check(ffmpegPath: ffmpeg, toolchain: toolchain, capabilities: listing(["h264_videotoolbox", "libx264"]))
        #expect(statuses.keys.sorted { $0.rawValue < $1.rawValue } == [.h264VideoToolbox], "only listed hardware encoders are tested")
        guard case .unusable(let reason)? = statuses[.h264VideoToolbox] else {
            Issue.record("expected unusable, got \(String(describing: statuses[.h264VideoToolbox]))")
            return
        }
        #expect(reason.contains("Error while opening encoder"), "FFmpeg's last line explains it: \(reason)")

        // The planner turns it into a blocked choice with a software alternative.
        let source = scratch.path("s.mp4")
        try Data("v".utf8).write(to: URL(filePath: source))
        let job = try QueueFixtures.job(source: source, destination: scratch.directory)
        var draft = ConversionDraft(sourceAssetID: job.asset.id, settings: job.settings)
        draft.edit { $0 = FormatChanges.apply(PresetRegistry.fastMP4, to: $0) }
        let outcome = Planner.plan(draft, in: Planner.Context(asset: job.asset, toolchain: toolchain, capabilities: nil, hardware: statuses), planID: "p")
        guard case .blocked(let issues) = outcome, let issue = issues.first(where: { $0.code == .hardwareUnusable }) else {
            Issue.record("unusable hardware blocks: \(outcome)")
            return
        }
        #expect(issue.recovery == "Choose H.264 (x264) instead.")
        #expect(FormatChanges.softwareFallback(draft.settings)?.settings.video.encoder == .libx264)
    }

    @Test func resultsAreCachedPerToolIdentityAndAHungEncoderTimesOut() async throws {
        let scratch = try Scratch()
        let log = scratch.path("runs")
        let ffmpeg = try scratch.script("ffmpeg", """
            echo run >> '\(log)'
            sleep 5 & wait $!
            """)
        let check = HardwareEncoderCheck(runner: runner, timeout: .milliseconds(300))
        let caps = listing(["hevc_videotoolbox"])
        let first = await check.check(ffmpegPath: ffmpeg, toolchain: toolchain, capabilities: caps)
        guard case .unusable(let reason)? = first[.hevcVideoToolbox] else { Issue.record("a hung test encode is unusable"); return }
        #expect(reason.contains("did not finish"))
        _ = await check.check(ffmpegPath: ffmpeg, toolchain: toolchain, capabilities: caps)
        #expect(try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").count == 1, "cached for the same tools")
        var other = toolchain
        other.ffmpeg.versionText = "9.1"
        _ = await check.check(ffmpegPath: ffmpeg, toolchain: other, capabilities: caps)
        #expect(try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").count == 2, "new tools are tested again")
        await runner.waitForAll()
        #expect(runner.liveProcessIDs.isEmpty)
    }

    /// M9: fonts an ASS file asks for that this Mac lacks are reported for substitution.
    @Test func missingSubtitleFontsAreReported() {
        let ass = """
            [V4+ Styles]
            Format: Name, Fontname, Fontsize, PrimaryColour
            Style: Default,Helvetica,40,&H00FFFFFF
            Style: Sign,VCNoSuchFont Regular,30,&H00FFFFFF
            Style: Again,Helvetica,20,&H00FFFFFF
            """
        #expect(SubtitleFonts.requested(inASS: ass) == ["Helvetica", "VCNoSuchFont Regular"])
        #expect(SubtitleFonts.missing(inASS: ass) == ["VCNoSuchFont Regular"])
    }

    /// Code review R06: the file is read once, bounded, and only while it is the chosen file;
    /// a huge events section is never read, and styles after [Events] are not styles.
    @Test func subtitleFontInspectionIsBoundedAndIdentityChecked() async throws {
        let scratch = try Scratch()
        let path = scratch.path("big.ass")
        var text = """
            [Script Info]
            ScriptType: v4.00+

            [V4+ Styles]
            Format: Name, Fontname, Fontsize, PrimaryColour
            Style: Sign,VCNoSuchFont Regular,30,&H00FFFFFF

            [Events]
            Format: Layer, Start, End, Style, Text
            Style: NotAStyle,VCAfterEventsFont,30,&H00FFFFFF

            """
        let line = "Dialogue: 0,0:00:00.00,0:00:01.00,Sign,Hello\n"
        text += String(repeating: line, count: (3 << 20) / line.utf8.count) // ~3 MB, beyond the read limit.
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        let source = try MediaInspector.identity(of: path)
        #expect(await SubtitleFonts.missing(inASSFile: source) == ["VCNoSuchFont Regular"])

        // A style beyond the limit is not found: the read is bounded.
        #expect(await SubtitleFonts.missing(inASSFile: source, limit: 40) == [])

        // Replaced after it was chosen: nothing is reported for the old identity.
        try "[V4+ Styles]\nFormat: Name, Fontname\nStyle: X,Other\n".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(await SubtitleFonts.missing(inASSFile: source) == nil)
    }
}
