import Foundation
import Testing
@testable import ConversionCore

/// D21: Original / Stereo / Mono output channels, settings saved before them, and the per-stream
/// bitrate shown in File Info.
@Suite("Audio options (D21)")
struct AudioOptionsTests {
    private func audio(_ name: String, channels: AudioChannels, edit: (inout ConversionDraft.Settings) -> Void = { _ in }) throws -> (ConversionPlan, [String]) {
        let (outcome, _, _) = try plan(name) {
            $0.audioEncoding.channels = channels
            edit(&$0)
        }
        let plan = try planned(outcome)
        return (plan, try #require(FFmpegArguments.encode(plan, inputPath: "/in", outputPath: "/s/out.mp4")))
    }

    @Test func originalKeepsAMonoSourceMono() throws {
        let (plan, arguments) = try audio("av-basic", channels: .original) // av-basic's AAC track is mono
        #expect(plan.audio?.channels == 1 && arguments.adjacent("-ac", "1"))
        #expect(!plan.notes.contains { $0.code == .audioDownmixed })
    }

    @Test func stereoMakesTwoChannelsFromAMonoSource() throws {
        let (plan, arguments) = try audio("av-basic", channels: .stereo)
        #expect(plan.audio?.channels == 2 && arguments.adjacent("-ac", "2"))
    }

    @Test func monoMixesSurroundDownWithoutAWarning() throws {
        let edge = try asset("edge-cases")
        var draft = ConversionDraft.make(for: edge, outputDirectory: "/tmp")
        draft.edit { $0.videoStreamIndex = 6; $0.audioEncoding.channels = .mono }
        let plan = try planned(Planner.plan(draft, in: Planner.Context(asset: edge, toolchain: testToolchain, capabilities: capabilities()), planID: "p"))
        #expect(plan.audio?.streamIndex == 2 && plan.audio?.channels == 1)
        #expect(!plan.notes.contains { $0.code == .audioDownmixed }, "a chosen mix-down is not a surprise")
    }

    @Test func originalMixesSurroundDownToStereoWithAWarning() throws {
        let edge = try asset("edge-cases")
        var draft = ConversionDraft.make(for: edge, outputDirectory: "/tmp")
        draft.edit { $0.videoStreamIndex = 6 }
        #expect(draft.settings.audioEncoding.channels == .original, "presets start at Original")
        let plan = try planned(Planner.plan(draft, in: Planner.Context(asset: edge, toolchain: testToolchain, capabilities: capabilities()), planID: "p"))
        #expect(plan.audio?.channels == 2)
        #expect(plan.notes.first { $0.code == .audioDownmixed }?.severity == .warning)
    }

    @Test func channelsAreSavedByName() throws {
        for choice in AudioChannels.allCases {
            let data = try JSONEncoder().encode(Preset.Audio(encoder: .aac, bitrate: 160_000, channels: choice))
            #expect(try JSONDecoder().decode(Preset.Audio.self, from: data).channels == choice)
            #expect(String(decoding: data, as: UTF8.self).contains(#""channels":"\#(choice.rawValue)""#))
        }
    }

    @Test func channelCountsForEveryChoice() {
        #expect(AudioChannels.original.count(source: 1, maximum: 2) == 1)
        #expect(AudioChannels.original.count(source: 6, maximum: 2) == 2)
        #expect(AudioChannels.original.count(source: nil, maximum: 2) == 2)
        #expect(AudioChannels.stereo.count(source: 1, maximum: 2) == 2)
        #expect(AudioChannels.stereo.count(source: 6, maximum: 2) == 2)
        #expect(AudioChannels.mono.count(source: 2, maximum: 2) == 1)
    }

    @Test func changingTheAudioEncoderKeepsTheChannelChoice() throws {
        var settings = ConversionDraft.make(for: try asset("av-basic"), outputDirectory: "/tmp").settings
        settings.container = .matroska
        settings.audioEncoding.channels = .mono
        #expect(FormatChanges.changeAudioEncoder(settings, to: .flac).settings.audioEncoding.channels == .mono)
    }

    @Test func streamBitrateComesFromBitRateOrTheMatroskaStatisticsTag() throws {
        let json = #"""
        {"format":{"format_name":"matroska,webm","duration":"3.0","bit_rate":"7900000"},
         "streams":[{"index":0,"codec_type":"video","codec_name":"h264","width":64,"height":64,"bit_rate":"7590000"},
                    {"index":1,"codec_type":"audio","codec_name":"opus","channels":2,"tags":{"BPS":"128000"}},
                    {"index":2,"codec_type":"audio","codec_name":"aac","channels":2,"tags":{"BPS-eng":"320000"}},
                    {"index":3,"codec_type":"audio","codec_name":"aac","channels":2,"bit_rate":"N/A"}]}
        """#
        let source = SourceIdentity(path: "/a.mkv", resolvedPath: "/a.mkv", device: 0, inode: 0, size: 0, modificationTimeNanoseconds: 0)
        let media = try ProbeNormalizer.normalize(JSONDecoder().decode(ProbeDocument.self, from: Data(json.utf8)), id: "a", source: source)
        #expect(media.container.bitRate == 7_900_000)
        #expect(media.streams.map(\.bitRate) == [7_590_000, 128_000, 320_000, nil])
    }

    @Test func assetsSavedWithoutStreamBitratesStillDecode() throws {
        let media = try asset("av-basic")
        #expect(media.streams.first { $0.kind == .audio }?.bitRate == 96_882)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(media)) as! [String: Any]
        json["streams"] = (json["streams"] as! [[String: Any]]).map { $0.filter { $0.key != "bitRate" } }
        let decoded = try JSONDecoder().decode(MediaAsset.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.streams.allSatisfy { $0.bitRate == nil })
    }
}
