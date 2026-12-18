import ConversionCore
import CoreGraphics
import Testing

/// Decision D40: stills are read in the color space AVPlayer uses for the source's tags.
@Suite("Preview still color")
struct StillColorTests {
    let asset = AppTestSupport.asset(path: "/Users/test/Movies/two-tracks.mkv", id: "two")

    /// The fixture's untagged 640×480 (index 0) or 2560×1440 (index 1) track, with `tags` applied.
    func video(_ index: Int, primaries: String? = nil, transfer: String? = nil, matrix: String? = nil,
               range: VideoProperties.DynamicRange = .unspecified) throws -> VideoProperties {
        var video = try #require(asset.stream(at: index)?.video)
        video.colorPrimaries = primaries
        video.colorTransfer = transfer
        video.colorSpace = matrix
        video.dynamicRange = range
        return video
    }

    @Test func bt709IsCoreMediasVideoSpace() throws {
        let space = PreviewModel.displayColorSpace(try video(1, primaries: "bt709", transfer: "bt709", matrix: "bt709", range: .sdr))
        #expect(space?.name == CGColorSpace.coreMedia709)
    }

    @Test func untaggedHDIsGuessedAsBT709() throws {
        #expect(PreviewModel.displayColorSpace(try video(1))?.name == CGColorSpace.coreMedia709)
    }

    @Test func untaggedSDIsGuessedAsBT601() throws {
        let guessed = try #require(PreviewModel.displayColorSpace(try video(0)))
        let tagged = PreviewModel.displayColorSpace(try video(0, primaries: "smpte170m", transfer: "smpte170m", matrix: "smpte170m", range: .sdr))
        #expect(guessed.name != CGColorSpace.coreMedia709)
        #expect(guessed.copyICCData() == tagged?.copyICCData())
    }

    @Test func hdrAndUnknownTagsKeepImageIOsReading() throws {
        #expect(PreviewModel.displayColorSpace(try video(1, primaries: "bt2020", transfer: "smpte2084", matrix: "bt2020nc", range: .hdrPQ)) == nil)
        #expect(PreviewModel.displayColorSpace(try video(1, primaries: "film", transfer: "bt709", matrix: "bt709", range: .sdr)) == nil)
    }
}
