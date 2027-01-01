import Testing
@testable import ConversionCore

@Suite("Tool search policy")
struct ToolSearchPolicyTests {
    @Test func knownLocationsPrecedeInheritedPATH() {
        let dirs = ToolSearchPolicy().candidateDirectories(environmentPATH: "/custom/bin:/bin")
        #expect(dirs == ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin", "/custom/bin", "/bin"])
    }

    @Test func ignoresEmptyRelativeAndCurrentDirectoryEntries() {
        let dirs = ToolSearchPolicy(knownDirectories: []).candidateDirectories(environmentPATH: "::.:bin:./tools:/usr/bin:")
        #expect(dirs == ["/usr/bin"])
    }

    @Test func deduplicatesAfterLexicalNormalization() {
        let dirs = ToolSearchPolicy().candidateDirectories(environmentPATH: "/opt/homebrew/bin/:/opt//homebrew/./bin:/usr/local/lib/../bin")
        #expect(dirs == ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"])
    }

    @Test func sparseLaunchdPATHStillFindsKnownLocations() {
        // launchd's default PATH for GUI apps omits Homebrew.
        let dirs = ToolSearchPolicy().candidateDirectories(environmentPATH: "/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(dirs.first == "/opt/homebrew/bin")
        #expect(dirs.contains("/usr/local/bin"))
    }

    @Test func nilPATHAndNonePolicySearchNothing() {
        #expect(ToolSearchPolicy.none.candidateDirectories(environmentPATH: nil).isEmpty)
    }

    @Test func pathsWithSpacesAndUnicodeArePreserved() {
        let dirs = ToolSearchPolicy(knownDirectories: []).candidateDirectories(environmentPATH: "/Users/Zoë Q/My Tools/bin")
        #expect(dirs == ["/Users/Zoë Q/My Tools/bin"])
    }
}

@Suite("Tool version parsing")
struct ToolVersionInfoTests {
    @Test func parsesReleaseVersion() throws {
        let output = """
        ffmpeg version 9.0.2 Copyright (c) 2000-2026 the FFmpeg developers
        built with Apple clang version 21.0.0 (clang-2100.3.34.2)
        configuration: --prefix=/opt/homebrew/Cellar/ffmpeg/9.0.2_1 --enable-gpl --enable-libx264
        libavutil      60.  8.100 / 60.  8.100
        """
        let info = try #require(ToolVersionInfo.parse(versionOutput: output, expected: .ffmpeg))
        #expect(info.versionText == "9.0.2")
        #expect(info.configuration == "--prefix=/opt/homebrew/Cellar/ffmpeg/9.0.2_1 --enable-gpl --enable-libx264")
    }

    @Test func parsesGitSnapshotAndCRLF() throws {
        let output = "ffprobe version N-117000-g1234abcd Copyright (c) 2007-2026\r\nbuilt with clang\r\n"
        let info = try #require(ToolVersionInfo.parse(versionOutput: output, expected: .ffprobe))
        #expect(info.versionText == "N-117000-g1234abcd")
        #expect(info.configuration == nil)
    }

    @Test func rejectsWrongToolAndNonFFmpegOutput() {
        #expect(ToolVersionInfo.parse(versionOutput: "ffmpeg version 9.0.2", expected: .ffprobe) == nil)
        #expect(ToolVersionInfo.parse(versionOutput: "usage: foo [-v]", expected: .ffmpeg) == nil)
        #expect(ToolVersionInfo.parse(versionOutput: "", expected: .ffmpeg) == nil)
        #expect(ToolVersionInfo.parse(versionOutput: "ffmpeg version", expected: .ffmpeg) == nil)
    }

    @Test func boundsVeryLongFirstLine() throws {
        let output = "ffmpeg version 1.0 " + String(repeating: "x", count: 100_000)
        let info = try #require(ToolVersionInfo.parse(versionOutput: output, expected: .ffmpeg))
        #expect(info.firstLine.count == ToolVersionInfo.maximumLineLength)
    }
}
