/// FFmpeg arguments for edited previews (specification section 10). They reuse the export's
/// compiled timeline and filters (`CompiledEdits`) and the same input handling
/// (`FFmpegArguments.input`), so a preview cannot drift from what the export does. Only the
/// encoder differs: stills are PNG, samples are a playable H.264/AAC MP4 proxy.
///
/// Time origins: an *edited* time `t` is measured on the output timeline (0 = first output
/// frame). It maps to source time `trim.start + t`. A sample covering edited `[t, t + d)`
/// therefore starts at `origin = t`; the caller displays sample times as `origin + playerTime`.
public enum PreviewArguments {
    /// Longest side of a still; larger pictures are scaled down (shape preserved).
    public static let maximumStillSide = 1920
    /// Longest side of a motion sample.
    public static let maximumSampleSide = 1280
    /// Sample length (default and accepted range, seconds).
    public static let defaultSampleSeconds: Int64 = 5
    public static let sampleSecondsRange: ClosedRange<Int64> = 2...10
    /// Encoders a motion sample needs; without them only stills are offered.
    public static let sampleEncoders = ["libx264", "aac"]

    /// The source time shown at edited time `t`, if the frame comes from this source.
    public static func sourceTime(forEdited time: MediaTime, edits: CompiledEdits) -> MediaTime? {
        guard isWithinOutput(time, edits: edits) else { return nil }
        if let timeline = edits.timeline { return timeline.sourceTime(forEdited: time) }
        guard let trim = edits.trim else { return time }
        return trim.start.adding(time)
    }

    /// The same source still can serve Edited when both use identical picture processing.
    public static func unchangedSourceTime(forEdited time: MediaTime, edits: CompiledEdits, video: VideoProperties) -> MediaTime? {
        guard edits.timeline == nil, let time = sourceTime(forEdited: time, edits: edits),
              let source = EditCompiler.compile(.none, video: video, sourceDuration: nil, alignment: .none).edits,
              source.filters == edits.filters, source.clearsDisplayMatrix == edits.clearsDisplayMatrix,
              source.width == edits.width, source.height == edits.height else { return nil }
        return time
    }

    public static func editedTime(forSource time: MediaTime, edits: CompiledEdits, snappingTo step: MediaTime? = nil) -> MediaTime {
        let position: MediaTime
        if let timeline = edits.timeline {
            position = timeline.editedTime(forSource: time, snappingTo: step)
        } else {
            let offset = max(.zero, time.subtracting(edits.trim?.start ?? .zero) ?? .zero)
            position = min(offset, edits.duration ?? offset)
        }
        guard let step else { return position }
        // A timeline snaps within its segment so a cut can't snap back into the previous read.
        if position == edits.duration { return position.roundedDown(to: step, excludingSelf: true) ?? position }
        return edits.timeline == nil ? position.roundedDown(to: step) ?? position : position
    }

    /// Whether edited time `t` lies inside the output.
    public static func isWithinOutput(_ time: MediaTime, edits: CompiledEdits) -> Bool {
        guard !time.isNegative else { return false }
        if let duration = edits.duration, time >= duration { return false }
        return true
    }

    /// The edited window a sample starting at edited time `start` covers, clamped to the output.
    public static func sampleWindow(startingAt start: MediaTime, seconds: Int64 = defaultSampleSeconds,
                                    edits: CompiledEdits) -> TimeRange? {
        let length = MediaTime.seconds(min(max(seconds, sampleSecondsRange.lowerBound), sampleSecondsRange.upperBound))
        guard !start.isNegative, var end = start.adding(length) else { return nil }
        if let duration = edits.duration {
            end = min(end, duration)
        }
        return TimeRange(start: start, end: end)
    }

    /// One PNG frame: the first frame at or after edited time `time` (the frame the export's
    /// output would begin with if it started there). `maximumSide` `nil` keeps the output size
    /// (Save Frame, D33).
    public static func still(sourcePath: String, videoStreamIndex: Int, edits: CompiledEdits,
                             at time: MediaTime, outputPath: String, assets: AuxiliaryAssets = .none,
                             maximumSide: Int? = maximumStillSide) -> [String]? {
        if let timeline = edits.timeline {
            // The export's graph, cut at `time` on the output side: exactly the export's frames
            // (fades, speed, layers included). A forward timeline starts reading at the segment
            // under `time`, shifted to its output time; reverse, the held last frame, and joined
            // videos decode the whole output up to `time`.
            guard isWithinOutput(time, edits: edits) else { return nil }
            let start = timeline.read(startingAtEdited: time)
            guard let (inputs, graph) = timelineInputs(start?.plan ?? timeline, edits: edits, sourcePath: sourcePath,
                                                       videoStreamIndex: videoStreamIndex, includeAudio: false, maximumSide: maximumSide,
                                                       even: false, assets: assets, readOffset: start?.readOffset) else {
                return nil
            }
            return header + inputs
                + ["-filter_complex", graph.text, "-map", graph.videoLabel, "-map_metadata", "-1", "-ss", Timecode.ffmpegSeconds(time)]
                + png(outputPath, fast: maximumSide != nil)
        }
        // Reading is bounded to one second after the requested time.
        guard let sourceTime = sourceTime(forEdited: time, edits: edits), let limit = sourceTime.adding(.seconds(1)),
              let window = TimeRange(start: sourceTime, end: limit) else { return nil }
        var arguments = header
        arguments += FFmpegArguments.input(sourcePath, videoStreamIndex: videoStreamIndex,
                                           clearsDisplayMatrix: edits.clearsDisplayMatrix, window: window)
        arguments += ["-map", "0:\(videoStreamIndex)", "-map_metadata", "-1"]
        let filters = edits.filters + fit(width: edits.width, height: edits.height, maximum: maximumSide, even: false)
        if !filters.isEmpty { arguments += ["-filter:v", VideoFilter.chain(filters)] }
        return arguments + png(outputPath, fast: maximumSide != nil)
    }

    /// A short playable proxy of the edited timeline over edited `window`, with the selected
    /// audio (stereo at most) trimmed by the same input window as the video. `hdr`: the picture
    /// stays HDR (not tone-mapped), so it is encoded as 10-bit HEVC that keeps its PQ/HLG tags (D43).
    public static func sample(sourcePath: String, videoStreamIndex: Int, audioStreamIndex: Int?, audioChannels: Int,
                              edits: CompiledEdits, window: TimeRange, outputPath: String, assets: AuxiliaryAssets = .none,
                              hdr: Bool = false) -> [String]? {
        if let timeline = edits.timeline {
            // Same graph as the export (audio included), cut to `window` on the output side, so the
            // sample's origin is `window.start` on the edited timeline.
            guard isWithinOutput(window.start, edits: edits) else { return nil }
            guard let (inputs, graph) = timelineInputs(timeline, edits: edits, sourcePath: sourcePath, videoStreamIndex: videoStreamIndex,
                                                       includeAudio: true, maximumSide: maximumSampleSide, even: true, assets: assets) else {
                return nil
            }
            var arguments = header + inputs
            arguments += ["-filter_complex", graph.text, "-map", graph.videoLabel]
            if let label = graph.audioLabel { arguments += ["-map", label] }
            arguments += ["-map_metadata", "-1", "-map_chapters", "-1",
                          "-ss", Timecode.ffmpegSeconds(window.start), "-t", Timecode.ffmpegSeconds(window.duration),
                          "-fps_mode", "passthrough", "-enc_time_base:v", "filter"]
            return arguments + mp4(audioChannels: graph.audioLabel != nil ? audioChannels : nil, hdr: hdr, outputPath)
        }
        guard let start = sourceTime(forEdited: window.start, edits: edits),
              let end = start.adding(window.duration),
              let sourceWindow = TimeRange(start: start, end: end) else { return nil }
        var arguments = header
        arguments += FFmpegArguments.input(sourcePath, videoStreamIndex: videoStreamIndex,
                                           clearsDisplayMatrix: edits.clearsDisplayMatrix, window: sourceWindow)
        arguments += ["-map", "0:\(videoStreamIndex)"]
        if let audioStreamIndex { arguments += ["-map", "0:\(audioStreamIndex)"] }
        arguments += ["-map_metadata", "-1", "-map_chapters", "-1"]
        let filters = edits.filters + fit(width: edits.width, height: edits.height, maximum: maximumSampleSide, even: true)
        if !filters.isEmpty { arguments += ["-filter:v", VideoFilter.chain(filters)] }
        arguments += ["-fps_mode", "passthrough", "-enc_time_base:v", "filter"] // As the export does.
        return arguments + mp4(audioChannels: audioStreamIndex != nil ? audioChannels : nil, hdr: hdr, outputPath)
    }

    /// Unedited, upright, square-pixel source frame at source time `time`: the reference
    /// picture for Source mode stills and crop editing.
    public static func sourceStill(sourcePath: String, videoStreamIndex: Int, video: VideoProperties,
                                   at time: MediaTime, outputPath: String, maximumSide: Int? = maximumStillSide) -> [String]? {
        // HDR stays HDR: the PNG is 16-bit with its PQ/HLG tag, shown as HDR where the screen can (D42).
        guard let reference = EditCompiler.compile(.none, video: video, sourceDuration: nil, alignment: .none).edits else { return nil }
        return still(sourcePath: sourcePath, videoStreamIndex: videoStreamIndex, edits: reference, at: time, outputPath: outputPath,
                     maximumSide: maximumSide)
    }

    static let header = FFmpegArguments.quietHeader + ["-n"]

    /// The export's timeline inputs and graph, downscaled to fit `maximumSide` at the very end.
    private static func timelineInputs(_ timeline: TimelinePlan, edits: CompiledEdits, sourcePath: String, videoStreamIndex: Int,
                                       includeAudio: Bool, maximumSide: Int?, even: Bool, assets: AuxiliaryAssets,
                                       readOffset: MediaTime? = nil) -> (inputs: [String], graph: TimelineGraph.Graph)? {
        FFmpegArguments.timeline(timeline, path: sourcePath, videoStreamIndex: videoStreamIndex, clearsDisplayMatrix: edits.clearsDisplayMatrix,
                                 filters: edits.filters, includeAudio: includeAudio,
                                 extraVideo: fit(width: edits.width, height: edits.height, maximum: maximumSide, even: even), assets: assets,
                                 readOffset: readOffset)
    }

    /// One PNG frame into `outputPath`. `fast` (a downscaled on-screen still, not a saved full-size
    /// frame) trades a somewhat larger cache file for a much quicker zlib pass.
    private static func png(_ outputPath: String, fast: Bool) -> [String] {
        ["-frames:v", "1", "-an", "-sn", "-dn", "-c:v", "png"] + (fast ? ["-compression_level", "1"] : [])
            + ["-f", "image2", "-update", "1", "file:" + outputPath]
    }

    /// The sample's H.264 video (HDR: Apple's 10-bit HEVC, tagged `hvc1` so AVPlayer plays it), AAC
    /// audio (stereo at most; none when `audioChannels` is `nil`), and fast-start MP4.
    private static func mp4(audioChannels: Int?, hdr: Bool, _ outputPath: String) -> [String] {
        var arguments = hdr
            ? ["-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-pix_fmt", "p010le", "-q:v", "65", "-tag:v", "hvc1"]
            : ["-c:v", "libx264", "-preset", "veryfast", "-crf", "23", "-pix_fmt", "yuv420p"]
        if let audioChannels {
            arguments += ["-c:a", "aac", "-b:a", "128k", "-ac", String(min(max(audioChannels, 1), 2))]
        } else {
            arguments += ["-an"]
        }
        return arguments + ["-sn", "-dn", "-movflags", "+faststart", "-f", "mp4", "file:" + outputPath]
    }

    /// A scale that fits `width × height` within `maximum` (and makes sides even when asked),
    /// or nothing when the picture already fits or there is no maximum.
    static func fit(width: Int, height: Int, maximum: Int?, even: Bool) -> [VideoFilter] {
        guard let maximum else { return [] }
        let longest = max(width, height)
        let fitsAlready = longest <= maximum && (!even || (width % 2 == 0 && height % 2 == 0))
        guard !fitsAlready, width > 0, height > 0 else { return [] }
        var w = width, h = height
        if longest > maximum {
            w = ResizeChoice.scaled(width, by: maximum, over: longest)
            h = ResizeChoice.scaled(height, by: maximum, over: longest)
        }
        if even { w -= w % 2; h -= h % 2 }
        return [.scale(width: max(w, 2), height: max(h, 2)), .setSampleAspectRatioToSquare]
    }
}
