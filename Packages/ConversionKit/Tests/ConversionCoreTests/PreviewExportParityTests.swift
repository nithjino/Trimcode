import Foundation
import Testing
@testable import ConversionCore

/// Code review R11: the edited preview compiles from the same semantic inputs as the export
/// (`Planner.compileEdits`, `Planner.plannedChannels` are what the app's preview calls). Compiler
/// tests that pass correct inputs by hand could not catch a caller assembling different ones.
@Suite("Preview and export inputs")
struct PreviewExportParityTests {
    /// Video, stereo audio, an ASS track, an attached font, and a mono audio track.
    static let probe = #"""
    {"format": {"format_name": "matroska,webm", "duration": "10.000000", "start_time": "0.000000"},
     "streams": [
      {"index": 0, "codec_type": "video", "codec_name": "h264", "width": 640, "height": 360, "pix_fmt": "yuv420p",
       "sample_aspect_ratio": "1:1", "r_frame_rate": "30/1", "avg_frame_rate": "30/1", "time_base": "1/1000",
       "start_time": "0.000000", "disposition": {"default": 1}},
      {"index": 1, "codec_type": "audio", "codec_name": "aac", "channels": 2, "channel_layout": "stereo", "sample_rate": "48000",
       "start_time": "0.000000", "disposition": {"default": 1}},
      {"index": 2, "codec_type": "subtitle", "codec_name": "ass", "start_time": "0.000000"},
      {"index": 3, "codec_type": "attachment", "codec_name": "ttf", "tags": {"filename": "Font.ttf", "mimetype": "font/ttf"}},
      {"index": 4, "codec_type": "audio", "codec_name": "aac", "channels": 1, "channel_layout": "mono", "sample_rate": "48000",
       "start_time": "0.000000"}
     ]}
    """#

    static func media() throws -> MediaAsset {
        let document = try JSONDecoder().decode(ProbeDocument.self, from: Data(probe.utf8))
        let source = SourceIdentity(path: "/Users/test/Movies/parity.mkv", resolvedPath: "/Users/test/Movies/parity.mkv",
                                    device: 1, inode: 77, size: 1000, modificationTimeNanoseconds: 1)
        return try ProbeNormalizer.normalize(document, id: "parity", source: source)
    }

    func exported(_ media: MediaAsset, _ edit: (inout ConversionDraft.Settings) -> Void) throws -> (ConversionPlan, ConversionDraft) {
        var draft = ConversionDraft.make(for: media, outputDirectory: "/Users/test/Movies")
        draft.edit(edit)
        let plan = try planned(Planner.plan(draft, in: Planner.Context(asset: media, toolchain: testToolchain, capabilities: nil),
                                            planID: "parity"))
        return (plan, draft)
    }

    @Test func burnedInSubtitlesPreviewWithTheExportsAttachedFonts() throws {
        let media = try Self.media()
        let (plan, draft) = try exported(media) {
            $0.edits.subtitles = SubtitleChoice(source: .embedded(streamIndex: 2, codecName: "ass"), mode: .burnIn)
        }
        guard case .compiled(let preview, _)? = Planner.compileEdits(draft.settings, asset: media) else {
            Issue.record("the preview compiles")
            return
        }
        #expect(plan.timeline?.burnIn?.fontAttachments == [3], "export uses the attached font")
        #expect(preview.timeline == plan.timeline, "the preview runs the export's timeline, fonts included")
        #expect(preview.filters == plan.video!.filters && preview.width == plan.video!.width && preview.height == plan.video!.height)
    }

    @Test(arguments: [(1, AudioChannels.original), (1, .stereo), (1, .mono), (4, .original), (4, .stereo), (4, .mono)])
    func sampleChannelsAreTheExportsChannels(track: Int, choice: AudioChannels) throws {
        let media = try Self.media()
        let (plan, draft) = try exported(media) {
            $0.audio = .stream(index: track)
            $0.audioEncoding.channels = choice
        }
        #expect(Planner.plannedChannels(draft.settings, asset: media) == plan.audio?.channels,
                "track \(track), \(choice): preview \(String(describing: Planner.plannedChannels(draft.settings, asset: media))), export \(String(describing: plan.audio?.channels))")
    }

    @Test(arguments: [AudioChannels.original, .stereo, .mono])
    func replacementAudioPreviewsWithItsOwnChannels(choice: AudioChannels) throws {
        let media = try Self.media()
        let song = SourceIdentity(path: "/Users/test/Music/song.m4a", resolvedPath: "/Users/test/Music/song.m4a",
                                  device: 1, inode: 78, size: 500, modificationTimeNanoseconds: 1)
        let (plan, draft) = try exported(media) {
            $0.audioEncoding.channels = choice
            $0.edits.replacementAudio = ReplacementAudio(source: song, streamIndex: 0, codecName: "aac", channels: 1,
                                                         duration: .seconds(10), policy: .fitToVideo)
        }
        #expect(plan.audio?.channels == (choice == .stereo ? 2 : 1))
        #expect(Planner.plannedChannels(draft.settings, asset: media) == plan.audio?.channels,
                "the mono replacement, not the stereo source track, decides")
        guard case .compiled(let preview, _)? = Planner.compileEdits(draft.settings, asset: media) else {
            Issue.record("the preview compiles")
            return
        }
        #expect(preview.timeline == plan.timeline)
    }

    @Test func mutedAudioHasNoSampleAudio() throws {
        let media = try Self.media()
        let (plan, draft) = try exported(media) { $0.audio = .none }
        #expect(plan.audio == nil && Planner.plannedChannels(draft.settings, asset: media) == nil)
    }
}
