import Foundation
import Testing
@testable import ConversionCore

/// Loads a probe JSON fixture (real FFprobe 9.0.2 output for the synthetic fixtures in
/// Tests/Fixtures/fixtures.json, plus hand-written edge cases) and normalizes it.
func asset(_ name: String, path: String? = nil) throws -> MediaAsset {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/probes"))
    let document = try JSONDecoder().decode(ProbeDocument.self, from: Data(contentsOf: url))
    let source = SourceIdentity(path: path ?? "/Users/test/Movies/\(name).mov", resolvedPath: path ?? "/Users/test/Movies/\(name).mov",
                                device: 1, inode: UInt64(abs(name.hashValue % 100_000)), size: 1000, modificationTimeNanoseconds: 1)
    return try ProbeNormalizer.normalize(document, id: "asset-\(name)", source: source)
}

@Suite("Probe normalization")
struct ProbeNormalizationTests {
    @Test func basicAudioVideo() throws {
        let media = try asset("av-basic")
        #expect(media.container.formatNames.contains("mp4"))
        #expect(media.duration == .seconds(2))
        let video = try #require(StreamSelection.defaultVideo(in: media)?.video)
        #expect(video.width == 320 && video.height == 240)
        #expect(video.frameTiming == .constant(Rational(30, 1)!))
        #expect(video.orientation == .upright && !video.hasDisplayMatrix)
        #expect(video.dynamicRange == .unspecified)
        let audio = try #require(StreamSelection.defaultAudio(in: media))
        #expect(audio.index == 1 && audio.audio?.channels == 1 && audio.audio?.sampleRate == 48000)
        #expect(audio.language == nil, "'und' is unknown, not a language")
        #expect(media.notes.isEmpty)
    }

    @Test func audioLessInput() throws {
        let media = try asset("video-only")
        #expect(StreamSelection.defaultAudio(in: media) == nil)
        #expect(media.videoStreams.count == 1)
    }

    @Test func multipleAudioStreamsSelectTheDefault() throws {
        let media = try asset("multi-audio")
        #expect(StreamSelection.defaultVideo(in: media)?.index == 0, "no default flag: first eligible video")
        let audio = try #require(StreamSelection.defaultAudio(in: media))
        #expect(audio.index == 1 && audio.language == "eng")
        #expect(media.stream(at: 2)?.language == "fra")
        #expect(media.duration == MediaTime.parse("2.021"))
        #expect(media.stream(at: 1)?.duration == MediaTime.parse("2.021"), "Matroska DURATION tag")
        if case .unverified(let nominal) = media.stream(at: 0)?.video?.frameTiming {
            #expect(nominal == Rational(30, 1))
        } else {
            Issue.record("Matroska without frame count must not be called constant frame rate")
        }
    }

    @Test func attachedArtworkIsNeverTheVideo() throws {
        let media = try asset("attached-artwork")
        #expect(media.videoStreams.map(\.index) == [0])
        #expect(StreamSelection.defaultVideo(in: media)?.index == 0)
        #expect(media.notes.contains(.attachedPictureIgnored))
    }

    @Test func displayMatrixRotation() throws {
        let video = try #require(try asset("portrait-rotation").stream(at: 0)?.video)
        // FFprobe reports +90 (counter-clockwise); upright display needs a 270° clockwise turn.
        #expect(video.orientation == .rotatedClockwise(degrees: 270))
        #expect(video.hasDisplayMatrix)
        #expect(video.displaySize == (240, 320))
    }

    /// Code review R10: hostile numbers in probe output are rejected or clamped, never trapped on.
    @Test func outOfRangeProbeNumbersDoNotTrap() throws {
        let json = #"""
        {"format": {"duration": "999999999999.999999999999", "start_time": "-999999999999.999999999999"},
         "streams": [{"index": 0, "codec_type": "video", "codec_name": "h264", "width": 320, "height": 240,
                      "sample_aspect_ratio": "9223372036854775807:1", "duration": "999999999999.999999999999",
                      "tags": {"DURATION": "3000000000000000:00:00.000000000"},
                      "side_data_list": [{"side_data_type": "Display Matrix", "rotation": 1e300,
                                          "displaymatrix": "00000000: 9223372036854775807 9223372036854775807 0\n00000001: 9223372036854775807 -9223372036854775807 0\n00000002: 0 0 1073741824\n"}]},
                     {"index": 1, "codec_type": "audio", "codec_name": "aac", "tags": {"DURATION": "1:00:00.5"}}]}
        """#
        let document = try JSONDecoder().decode(ProbeDocument.self, from: Data(json.utf8))
        let source = SourceIdentity(path: "/x.mkv", resolvedPath: "/x.mkv", device: 1, inode: 1, size: 1, modificationTimeNanoseconds: 1)
        let normalized = try ProbeNormalizer.normalize(document, id: "hostile", source: source)
        #expect(normalized.container.duration == nil && normalized.container.startTime == nil)
        let video = try #require(normalized.stream(at: 0)?.video)
        #expect(normalized.stream(at: 0)?.duration == nil, "neither the decimal nor the Matroska tag fits")
        #expect(video.orientation != .upright, "a mirrored or non-right-angle matrix is reported, not trapped on")
        #expect(video.squarePixelSize.width == Int.max, "clamped; the planner's size limits reject it")
        #expect(normalized.stream(at: 1)?.duration == MediaTime(value: 7201, timescale: 2), "a normal Matroska tag still parses")
        #expect(ProbeNormalizer.clockwise(fromCounterClockwise: .infinity) != .upright)
        #expect(ProbeNormalizer.clockwise(fromCounterClockwise: -.nan) != .upright)
        #expect(ProbeNormalizer.clockwise(fromCounterClockwise: 1e19) != .upright)
        #expect(ProbeNormalizer.clockwise(fromCounterClockwise: -90) == .rotatedClockwise(degrees: 90))
    }

    @Test func nonSquarePixels() throws {
        let video = try #require(try asset("anamorphic-sar").stream(at: 0)?.video)
        #expect(video.sampleAspectRatio == Rational(4, 3))
        #expect(video.squarePixelSize == (427, 240))
    }

    @Test func variableAndUnknownTiming() throws {
        let vfr = try asset("vfr")
        #expect(vfr.stream(at: 0)?.video?.frameTiming == .unverified(nominal: Rational(30, 1)))
        let raw = try asset("raw-h264")
        #expect(raw.duration == nil)
        #expect(raw.container.startTime == nil)
        #expect(raw.notes.contains(.durationUnknown))
        // r_frame_rate 60 vs avg 25 for a 30 fps source: rates disagree, so nothing is claimed.
        if case .constant = raw.stream(at: 0)?.video?.frameTiming { Issue.record("raw H.264 timing must not be constant") }
    }

    @Test func nonzeroStartKeepsPerStreamOffsets() throws {
        let media = try asset("nonzero-start")
        #expect(media.container.startTime == MediaTime.parse("9.978667"))
        #expect(media.stream(at: 0)?.startTime == .seconds(10))
        #expect(media.stream(at: 1)?.startTime == MediaTime.parse("9.978667"))
    }

    @Test func hdrAndAlphaAreDetected() throws {
        let hdr = try asset("hdr-tagged")
        #expect(hdr.stream(at: 0)?.video?.dynamicRange == .hdrPQ)
        #expect(hdr.notes.contains(.hdrUnsupported))
        let alpha = try asset("alpha-prores")
        #expect(alpha.stream(at: 0)?.video?.hasAlpha == true)
        #expect(alpha.notes.contains(.alphaUnsupported))
    }

    @Test func oddDimensions() throws {
        let video = try #require(try asset("odd-dimensions").stream(at: 0)?.video)
        #expect(video.width == 321 && video.height == 241)
    }

    @Test func edgeCasesStayUnknownInsteadOfBecomingZero() throws {
        let media = try asset("edge-cases")
        #expect(media.streams.map(\.index) == [0, 1, 2, 3, 4, 5, 6, 7], "index-less and malformed entries are dropped")
        #expect(media.container.duration == nil && media.container.bitRate == nil)
        #expect(media.container.startTime == MediaTime.parse("-0.5"))
        #expect(media.container.title == "Edge cases")
        #expect(media.chapters.first?.end == MediaTime.parse("12.5"))

        let first = try #require(media.stream(at: 0)?.video)
        #expect(first.sampleAspectRatio == Rational(1, 1), "0:1 means unknown, treated as square")
        #expect(first.frameTiming == .unverified(nominal: nil))
        #expect(first.dynamicRange == .hdrHLG)
        #expect(first.colorSpace == nil, "'unknown' stays unknown")
        #expect(first.isInterlaced)
        if case .unsupported(let description) = first.orientation {
            #expect(description.contains("mirrored"))
        } else {
            Issue.record("mirrored display matrix must be unsupported")
        }
        #expect(media.stream(at: 0)?.duration == nil && media.stream(at: 0)?.startTime == nil)

        #expect(media.stream(at: 1)?.video == nil, "unreadable width")
        #expect(media.notes.contains(.videoStreamInvalid))
        #expect(media.stream(at: 2)?.audio?.channels == 6)
        #expect(media.stream(at: 2)?.title == "Surround")
        #expect(media.stream(at: 3)?.subtitle?.isBitmap == true && media.stream(at: 3)?.isForced == true)
        #expect(media.stream(at: 4)?.subtitle?.isBitmap == false && media.stream(at: 4)?.language == "deu")
        #expect(media.stream(at: 5)?.kind == .data)
        #expect(media.stream(at: 6)?.video?.orientation == .rotatedClockwise(degrees: 90), "legacy rotate tag is clockwise")
        #expect(media.stream(at: 6)?.video?.frameTiming == .unverified(nominal: Rational(30000, 1001)))
        if case .unsupported = media.stream(at: 7)?.video?.orientation {} else { Issue.record("45.5° must be unsupported") }
        for code in [ValidationIssue.Code.durationUnknown, .hdrUnsupported, .orientationUnsupported, .interlacedSource,
                     .frameRateUnverified, .bitmapSubtitlesPresent] {
            #expect(media.notes.contains(code), "\(code)")
        }
    }

    @Test func notMediaAndNoStreamsAreErrors() throws {
        let source = SourceIdentity(path: "/x", resolvedPath: "/x", device: 0, inode: 0, size: 0, modificationTimeNanoseconds: 0)
        for (name, expected) in [("empty", ProbeNormalizationError.notMedia), ("no-streams", .noStreams)] {
            let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/probes"))
            let document = try JSONDecoder().decode(ProbeDocument.self, from: Data(contentsOf: url))
            #expect(throws: expected) { try ProbeNormalizer.normalize(document, id: "x", source: source) }
        }
    }

    @Test func audioOnlyFileHasNoVideoError() throws {
        let json = #"{"format":{"format_name":"mp3","duration":"3.0"},"streams":[{"index":0,"codec_type":"audio","codec_name":"mp3","channels":2}]}"#
        let document = try JSONDecoder().decode(ProbeDocument.self, from: Data(json.utf8))
        let source = SourceIdentity(path: "/a.mp3", resolvedPath: "/a.mp3", device: 0, inode: 0, size: 0, modificationTimeNanoseconds: 0)
        let media = try ProbeNormalizer.normalize(document, id: "a", source: source)
        #expect(media.notes.first { $0.code == .noVideoStream }?.severity == .error)
    }
}
