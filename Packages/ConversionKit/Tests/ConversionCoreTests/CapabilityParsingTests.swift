import Foundation
import Testing
@testable import ConversionCore

func fixture(_ directory: String, _ name: String) throws -> String {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "txt", subdirectory: "Fixtures/\(directory)"),
                           "missing fixture \(directory)/\(name).txt")
    return try String(contentsOf: url, encoding: .utf8)
}

/// Captured FFmpeg 9.0.2 listings plus a hand-written pre-7.0 layout (see Fixtures/legacy-layout/README.md).
@Suite("Capability parsing")
struct CapabilityParsingTests {
    @Test func ffmpeg9Encoders() throws {
        let encoders = try CapabilityListParser.parseCodecs(fixture("ffmpeg-9.0.2", "encoders"), header: "Encoders:")
        let x264 = try #require(encoders["libx264"])
        #expect(x264.mediaType == .video && x264.codec == "h264" && !x264.isExperimental)
        #expect(encoders["aac"]?.mediaType == .audio)
        #expect(encoders["libopus"]?.codec == "opus")
        #expect(encoders["h264_videotoolbox"] != nil)
        #expect(encoders["mov_text"]?.mediaType == .subtitle)
        #expect(encoders["libvorbis"] == nil, "this build has no libvorbis")
        #expect(encoders.count > 150)
    }

    @Test func ffmpeg9Decoders() throws {
        let decoders = try CapabilityListParser.parseCodecs(fixture("ffmpeg-9.0.2", "decoders"), header: "Decoders:")
        #expect(decoders["h264"]?.mediaType == .video)
        #expect(decoders["hevc"] != nil && decoders["vp9"] != nil && decoders["opus"] != nil)
    }

    @Test func ffmpeg9Formats() throws {
        let muxers = try CapabilityListParser.parseFormats(fixture("ffmpeg-9.0.2", "muxers"), muxing: true)
        #expect(muxers.isSuperset(of: ["mp4", "mov", "webm", "matroska", "null"]))
        #expect(!muxers.contains("3dostr"), "demux-only formats are not muxers")
        let demuxers = try CapabilityListParser.parseFormats(fixture("ffmpeg-9.0.2", "demuxers"), muxing: false)
        #expect(demuxers.isSuperset(of: ["mov", "mp4", "matroska", "webm", "lavfi"]), "aliases are split")
        #expect(!demuxers.contains("a64"), "mux-only formats are not demuxers")
    }

    @Test func ffmpeg9Filters() throws {
        let filters = try CapabilityListParser.parseFilters(fixture("ffmpeg-9.0.2", "filters"))
        #expect(filters.isSuperset(of: ["scale", "crop", "transpose", "trim", "atrim", "concat", "atempo", "overlay", "aap"]))
        #expect(!filters.contains("subtitles") && !filters.contains("drawtext") && !filters.contains("zscale"),
                "this build lacks libass/drawtext/zscale")
    }

    @Test func legacyLayoutParses() throws {
        let muxers = try CapabilityListParser.parseFormats(fixture("legacy-layout", "muxers"), muxing: true)
        #expect(muxers == ["3g2", "matroska", "mov", "mp4", "webm"])
        let demuxers = try CapabilityListParser.parseFormats(fixture("legacy-layout", "demuxers"), muxing: false)
        #expect(demuxers.isSuperset(of: ["matroska", "webm", "mov", "mp4", "m4a", "mj2", "3dostr"]))
        let filters = try CapabilityListParser.parseFilters(fixture("legacy-layout", "filters"))
        #expect(filters == ["abench", "acompressor", "scale", "subtitles"])
        let encoders = try CapabilityListParser.parseCodecs(fixture("legacy-layout", "encoders"), header: "Encoders:")
        #expect(encoders["libvorbis"]?.codec == "vorbis")
    }

    @Test func unparseableOutputIsAnErrorNotAnEmptyInventory() {
        #expect(throws: CapabilityParseError.missingHeader(expected: "Encoders:")) {
            try CapabilityListParser.parseCodecs("ffmpeg: unrecognized option '-encoders'", header: "Encoders:")
        }
        #expect(throws: CapabilityParseError.noEntries(listing: "Encoders:")) {
            try CapabilityListParser.parseCodecs("Encoders:\n V..... = Video\n ------\n", header: "Encoders:")
        }
        #expect(throws: CapabilityParseError.self) {
            try CapabilityListParser.parseFilters("Filters:\n" + String(repeating: "garbage row without arrow\n", count: 40) + " .. scale V->V Scale\n")
        }
        #expect(throws: CapabilityParseError.self) {
            try CapabilityListParser.parseFormats("", muxing: true)
        }
    }

    @Test func encoderHelp() throws {
        let x264 = try #require(EncoderHelp.parse(fixture("ffmpeg-9.0.2", "help-encoder-libx264"), encoder: "libx264"))
        #expect(x264.pixelFormats.first == "yuv420p" && x264.pixelFormats.contains("yuv444p10le"))
        #expect(x264.optionNames.isSuperset(of: ["crf", "preset", "tune", "profile", "passlogfile", "x264-params"]))
        #expect(!x264.optionNames.contains("variance"), "enum values are not options")
        let aac = try #require(EncoderHelp.parse(fixture("ffmpeg-9.0.2", "help-encoder-aac"), encoder: "aac"))
        #expect(aac.sampleFormats == ["fltp"] && aac.sampleRates.contains(48000))
        let opus = try #require(EncoderHelp.parse(fixture("ffmpeg-9.0.2", "help-encoder-libopus"), encoder: "libopus"))
        #expect(opus.sampleRates.contains(48000))
        #expect(EncoderHelp.parse(try fixture("ffmpeg-9.0.2", "help-encoder-unknown"), encoder: "nonexistent_encoder") == nil)
    }

    @Test func capturedVersionOutputParses() throws {
        let info = try #require(ToolVersionInfo.parse(versionOutput: fixture("ffmpeg-9.0.2", "version"), expected: .ffmpeg))
        #expect(info.versionText == "9.0.2")
        #expect(info.configuration?.contains("--enable-libx264") == true)
    }
}

@Suite("Tool version support")
struct ToolVersionSupportTests {
    @Test func majorVersions() {
        #expect(ToolVersionSupport.majorVersion("9.0.2") == 9)
        #expect(ToolVersionSupport.majorVersion("n7.1-12-gabc") == 7)
        #expect(ToolVersionSupport.majorVersion("7.1.1-tessus") == 7)
        #expect(ToolVersionSupport.majorVersion("10") == 10)
        #expect(ToolVersionSupport.majorVersion("N-117000-g1234") == nil)
        #expect(ToolVersionSupport.majorVersion("git-2024") == nil)
    }

    @Test func classification() {
        #expect(ToolVersionSupport.classify("9.0.2") == .tested(major: 9))
        #expect(ToolVersionSupport.classify("7.1") == .untested(reason: "FFmpeg 7 has not been tested with VideoConverter."))
        #expect(ToolVersionSupport.classify("N-1-gabc") == .untested(reason: "Version \"N-1-gabc\" is a development snapshot or unrecognized."))
    }

    @Test func fingerprintIdentityIgnoresVersionText() {
        let a = ToolFingerprint(kind: .ffmpeg, resolvedPath: "/a", device: 1, inode: 2, size: 3, modificationTimeNanoseconds: 4, versionText: "9.0.2")
        var b = a
        b.versionText = "unknown"
        #expect(a.sameFile(as: b))
        b.resolvedPath = "/Cellar/9.1/ffmpeg"
        #expect(!a.sameFile(as: b))
    }
}
