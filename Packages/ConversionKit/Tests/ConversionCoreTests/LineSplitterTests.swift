import Testing
@testable import ConversionCore

@Suite("Line splitter")
struct LineSplitterTests {
    func split(_ chunks: [[UInt8]], maximum: Int = 1024) -> [LineSplitter.Line] {
        var splitter = LineSplitter(maximumLineLength: maximum)
        var lines = chunks.flatMap { splitter.append($0) }
        lines += splitter.finish()
        return lines
    }

    func bytes(_ string: String) -> [UInt8] { Array(string.utf8) }

    @Test func fragmentedLinesAndAllTerminators() {
        let lines = split([bytes("frame=1"), bytes("0\nfps=2"), bytes("9.97\r"), bytes("\nspeed=1x\rprogress=end\n")])
        #expect(lines.map(\.text) == ["frame=10", "fps=29.97", "speed=1x", "progress=end"])
    }

    @Test func crlfSplitAcrossChunksEndsOneLine() {
        #expect(split([bytes("a\r"), bytes("\nb")]).map(\.text) == ["a", "b"])
    }

    @Test func emptyLinesArePreserved() {
        #expect(split([bytes("a\n\nb\n")]).map(\.text) == ["a", "", "b"])
    }

    @Test func finalUnterminatedLineIsReturnedOnce() {
        var splitter = LineSplitter()
        #expect(splitter.append(bytes("out_time=00:00:01")).isEmpty)
        #expect(splitter.finish().map(\.text) == ["out_time=00:00:01"])
        #expect(splitter.finish().isEmpty)
    }

    @Test func utf8SplitAcrossChunksDecodes() {
        let e = bytes("é") // C3 A9
        let emoji = bytes("🎬") // 4 bytes
        let lines = split([[0x63, 0x61, 0x66, e[0]], [e[1], 0x20, emoji[0], emoji[1]], [emoji[2]], [emoji[3], 0x0A]])
        #expect(lines.map(\.text) == ["café 🎬"])
    }

    @Test func longLinesAreTruncatedWithoutReplacementCharacters() {
        let long = String(repeating: "é", count: 10) // 20 bytes
        let lines = split([bytes(long + "\nnext\n")], maximum: 7)
        #expect(lines.count == 2)
        #expect(lines[0].truncated)
        #expect(lines[0].text == "ééé", "7 bytes cut mid-character back off to 6")
        #expect(!lines[0].text.contains("\u{FFFD}"))
        #expect(lines[1] == LineSplitter.Line(text: "next"))
    }

    @Test func invalidBytesInSourceAreRepairedNotDropped() {
        let lines = split([[0x61, 0xFF, 0x62, 0x0A]])
        #expect(lines.map(\.text) == ["a\u{FFFD}b"])
    }
}
