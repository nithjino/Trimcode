import Testing
@testable import ConversionCore

/// D52–D56: pasted settings, suggested cuts, the quality search, and speech arguments.
@Suite("Batch and analysis")
struct SourceAnalysisTests {
    // Lines FFmpeg 9.1 printed for a black, silent, then moving picture.
    let log = """
        Input #0, mov, from 'a.mov':
          title : silence_start: 7
        [Parsed_silencedetect_0 @ 0x1] silence_start: 0
        [Parsed_blackdetect_1 @ 0x2] black_start:4 black_end:5.5 black_duration:1.5
        [Parsed_scdet_2 @ 0x3] lavfi.scd.score: 42.606, lavfi.scd.time: 5.5
        [Parsed_silencedetect_0 @ 0x1] silence_end: 2 | silence_duration: 2
        [Parsed_silencedetect_0 @ 0x1] silence_start: 8
        """

    @Test func findingsComeFromFilterLinesOnly() {
        let findings = CutFindings(log: log, duration: .seconds(10))
        #expect(findings.silences == [range("0", "2"), range("8", "10")], "the open silence lasts to the end; metadata is ignored")
        #expect(findings.blacks == [range("4", "5.5")] && findings.scenes == [time("5.5")])
    }

    @Test func silencePartsLeaveRoomAroundWords() {
        let findings = CutFindings(log: log, duration: .seconds(10))
        let parts = SuggestedCuts.parts(findings, kind: .silence, minimum: .seconds(1), duration: .seconds(10))
        #expect(parts.map(\.range) == [range("0", "1.8"), range("1.8", "8.2"), range("8.2", "10")])
        #expect(parts.map(\.isFound) == [true, false, true])
        #expect(SuggestedCuts.kept(parts) { !parts[$0].isFound } == [range("1.8", "8.2")])
        #expect(SuggestedCuts.kept(parts) { _ in true } == [range("0", "10")], "neighbours join into the whole video")
        #expect(SuggestedCuts.parts(findings, kind: .silence, minimum: .seconds(3), duration: .seconds(10)).count == 1)
    }

    @Test func scenesShorterThanTheMinimumAreNotSplit() {
        var findings = CutFindings(log: "", duration: .seconds(10))
        findings.scenes = [time("0.5"), time("3"), time("3.4"), time("9.8")]
        let parts = SuggestedCuts.parts(findings, kind: .scenes, minimum: .seconds(1), duration: .seconds(10))
        #expect(parts.map(\.range) == [range("0", "3"), range("3", "10")])
    }

    @Test func qualitySearchFindsTheHighestPassingCRF() throws {
        var search = try #require(QualitySearch(encoder: .libx264))
        var tries = 0
        while let crf = search.next {
            tries += 1
            search.record(crf, score: crf <= 24 ? 96 : 90)
        }
        #expect(search.best == 24 && tries <= 5)

        var hopeless = try #require(QualitySearch(encoder: .libx264))
        while let crf = hopeless.next { hopeless.record(crf, score: 10) }
        #expect(hopeless.best == nil)
        #expect(QualitySearch(encoder: .hevcVideoToolbox) == nil && QualitySearch(encoder: .proresKS) == nil)
        #expect(QualitySearch.score(log: "x\n[Parsed_libvmaf_6 @ 0x7] VMAF score: 99.742836\nframe= 10") == 99.742836)
        #expect(QualitySearch.score(log: "nothing") == nil)
    }

    @Test func qualityReferenceIsTheSamePictureStoredLosslessly() throws {
        let plan = try planned(try plan("av-basic", edit: { $0.edits.resize = .width(160) }).0)
        let window = range("0", "1")
        let reference = try #require(plan.losslessReference)
        let lossless = try #require(FFmpegArguments.encode(reference, inputPath: "/in", outputPath: "/ref", sample: window, lossless: true))
        let candidate = try #require(plan.atQuality(30))
        let test = try #require(FFmpegArguments.encode(candidate, inputPath: "/in", outputPath: "/test", sample: window))
        #expect(lossless.adjacent("-c:v", "ffv1") && lossless.adjacent("-pix_fmt", "yuv420p") && lossless.contains("-an"))
        #expect(test.adjacent("-crf", "30"))
        func filters(_ arguments: [String]) -> String? { arguments.firstIndex(of: "-filter:v").map { arguments[$0 + 1] } }
        #expect(filters(lossless) != nil && filters(lossless) == filters(test))
        #expect(QualitySearch.blockedReason(plan, capabilities: capabilities())?.contains("VMAF") == true, "libvmaf is not listed")
    }

    @Test func pastedSettingsKeepWhatBelongsToTheVideo() throws {
        let from = try asset("av-basic"), onto = try asset("odd-dimensions")
        var source = ConversionDraft.make(for: from, outputDirectory: "/a").settings
        source = FormatChanges.changeContainer(source, to: .webm).settings
        source.edits.trim = range("0", "1")
        source.edits.speed = PlaybackSpeed.offered.first { $0 != .normal }!
        source.edits.crop = CropRect(x: 0, y: 0, width: 100, height: 100)
        source.edits.toneMapHDR = true
        source.edits.captions = [Caption(text: "Always"), Caption(text: "Timed", interval: range("0", "1"))]
        var target = ConversionDraft.make(for: onto, outputDirectory: "/b").settings
        target.edits.trim = range("0", "0.5")

        let pasted = FormatChanges.paste(.init(settings: source, asset: from), onto: target, asset: onto)
        #expect(pasted.container == .webm && pasted.video == source.video && pasted.outputFileName == "odd-dimensions-converted.webm")
        #expect(pasted.edits.speed == source.edits.speed && pasted.edits.captions.map(\.text) == ["Always"])
        #expect(pasted.edits.trim == target.edits.trim && pasted.outputDirectory == "/b" && pasted.videoStreamIndex == target.videoStreamIndex)
        #expect(pasted.edits.crop == nil, "a crop needs the same picture size")
        #expect(!pasted.edits.toneMapHDR, "the target isn't HDR")
    }

    @Test func speechFilterUsesPlainNamesOnly() {
        let arguments = SourceAnalysis.transcribe(sourcePath: "/Movies/it's [a]:b.mov", audioStreamIndex: 1, language: .automatic,
                                                  model: "speech.bin", voiceModel: "voice.bin", outputName: "speech.srt")
        #expect(arguments.contains("file:/Movies/it's [a]:b.mov") && arguments.adjacent("-map", "0:1"))
        let filter = arguments.firstIndex(of: "-filter:a").map { arguments[$0 + 1] }
        #expect(filter?.contains("/") == false && filter?.contains("language=auto:") == true)
        #expect(OutputNaming.subtitleFileName(sourceFileName: "clip.mov") == "clip.srt")
    }
}
