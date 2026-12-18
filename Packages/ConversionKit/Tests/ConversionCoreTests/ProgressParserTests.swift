import Foundation
import Testing
@testable import ConversionCore

@Suite("Progress parser")
struct ProgressParserTests {
    @Test func capturedFFmpeg9OutputIncludingNABlocks() throws {
        let url = try #require(Bundle.module.url(forResource: "progress-encode", withExtension: "txt", subdirectory: "Fixtures/ffmpeg-9.0.2"))
        let bytes = Array(try Data(contentsOf: url))
        var parser = ProgressParser()
        // Feed in awkward 7-byte fragments to exercise reassembly.
        var reports: [EncodeProgress] = []
        for start in stride(from: 0, to: bytes.count, by: 7) {
            reports += parser.append(bytes[start..<min(start + 7, bytes.count)])
        }
        reports += parser.finish()
        #expect(reports.count == 4)
        #expect(reports[0].outTime == MediaTime.parse("0.7"))
        #expect(reports[1].outTime == MediaTime.parse("2.693515"))
        #expect(reports[2].outTime == nil && reports[2].speed == nil, "N/A stays unknown, never zero")
        #expect(reports[2].totalSize == 1_572_912)
        #expect(reports[3].outTime == .seconds(6) && reports[3].isEnd)
        #expect(reports.dropLast().allSatisfy { !$0.isEnd })
        #expect(reports[1].speed == 2.67)
    }

    @Test func fallsBackToClockAndIgnoresMisnamedMilliseconds() {
        var parser = ProgressParser()
        let reports = parser.append(Array("out_time_ms=999\r\nout_time=00:01:02.500000\r\nunknown_key=1\nprogress=continue\n".utf8))
        #expect(reports.first?.outTime == MediaTime.parse("62.5"))
    }

    @Test func oversizedClockFieldsAreUnknownNotATrap() {
        var parser = ProgressParser()
        let reports = parser.append(Array("out_time=9999999999999999:00:00.000000\nprogress=continue\n".utf8))
        #expect(reports.count == 1 && reports.first?.outTime == nil)
        #expect(MediaTime.parseClock("00:\(Int64.max):00") == nil)
        #expect(MediaTime.parseClock("-00:00:01.5") == MediaTime.parse("-1.5"))
    }

    @Test func negativeStartTimesAreUnknownAndFinalLineIsKept() {
        var parser = ProgressParser()
        #expect(parser.append(Array("out_time_us=-21333\nprogress=continue\n".utf8)).first?.outTime == nil)
        #expect(parser.append(Array("out_time_us=1000000\nprogress=end".utf8)).isEmpty)
        #expect(parser.finish().first?.outTime == .seconds(1))
    }

    @Test func estimateNeverReachesCompletionAndWaitsForCredibleSpeed() {
        let almost = ProgressEstimate(position: .seconds(10), duration: .seconds(10), speed: 2, elapsedSeconds: 10)
        #expect(almost.fraction == ProgressEstimate.ceiling)
        #expect(almost.remainingSeconds == nil)
        let early = ProgressEstimate(position: .seconds(1), duration: .seconds(10), speed: 2, elapsedSeconds: 1)
        #expect(early.fraction == 0.1 && early.remainingSeconds == nil)
        let steady = ProgressEstimate(position: .seconds(4), duration: .seconds(10), speed: 2, elapsedSeconds: 4)
        #expect(steady.remainingSeconds == 3)
        let unknown = ProgressEstimate(position: .seconds(4), duration: nil, speed: 2, elapsedSeconds: 4)
        #expect(unknown.fraction == nil, "unknown duration shows indeterminate progress, not a made-up percentage")
    }
}
