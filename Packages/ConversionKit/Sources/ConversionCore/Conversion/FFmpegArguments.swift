/// Turns a frozen plan into FFmpeg argument tokens (specification section 8.3). Each token is a
/// separate array element passed to the process directly; nothing is ever joined into a shell
/// string. Paths use the explicit `file:` protocol so names beginning with `-` or containing
/// `:` are never read as options or protocols. This builds only from typed plan values; there
/// is no free-form option passthrough.
public enum FFmpegArguments {
    /// Leading options of every helper FFmpeg run: no banner, no keyboard, no stats, errors only.
    public static let quietHeader = ["-hide_banner", "-nostdin", "-nostats", "-v", "error"]

    static let preserveVideoTimestamps = ["-fps_mode", "passthrough", "-enc_time_base:v", "filter"]

    /// A local file input: only the file and pipe protocols, and the explicit `file:` prefix.
    public static func fileInput(_ path: String) -> [String] {
        ["-protocol_whitelist", "file,pipe", "-i", "file:" + path]
    }

    /// One pass of a two-pass encode (section 5.4). Pass 1 analyses video only into the null
    /// muxer; pass 2 writes the staged output. Both share every video edit and encoder setting
    /// and a log prefix inside the attempt's private staging directory, so a retry never sees
    /// another attempt's statistics.
    public struct Pass: Sendable, Hashable {
        public var number: Int
        public var logPrefix: String

        public init(number: Int, logPrefix: String) {
            self.number = number
            self.logPrefix = logPrefix
        }

        /// Files FFmpeg writes for `logPrefix` (x264 adds the macroblock-tree file; both write
        /// temporary names while a pass runs). The attempt owns and removes exactly these.
        public static func files(logPrefix: String) -> [String] {
            ["-0.log", "-0.log.temp", "-0.log.mbtree", "-0.log.mbtree.temp"].map { logPrefix + $0 }
        }
    }

    /// Encode `inputPath` into `outputPath` (an attempt's private staging file, never the final path).
    /// Returns `nil` if the plan names a profile or setting the registry cannot express, which a
    /// plan produced by `Planner` never does; callers treat it as an internal error, not a fallback.
    /// A two-pass plan needs `pass`; a single-pass plan must not get one.
    /// `assets` holds the attempt's rendered captions (M9); a plan with captions needs them.
    /// `sample` encodes only that window of the output, for a size estimate (`SizeEstimate`).
    /// `lossless` stores the edited picture exactly instead, as `QualitySearch`'s reference.
    public static func encode(_ plan: ConversionPlan, inputPath: String, outputPath: String, pass: Pass? = nil,
                              assets: AuxiliaryAssets = .none, sample: TimeRange? = nil, lossless: Bool = false) -> [String]? {
        // `nil` for audio-only formats (D36): the picture is left out.
        let video = plan.video
        guard ((video?.passCount ?? 1) == 2) == (pass != nil), pass.map({ (1...2).contains($0.number) }) ?? true else { return nil }
        let analysis = pass?.number == 1
        var arguments = [
            "-hide_banner", "-nostdin", "-nostats",
            "-progress", "pipe:1", "-stats_period", "0.5",
            "-v", "error",
            "-n", // Never overwrite, even inside staging.
        ]
        let encoderProfile = lossless ? nil : video.flatMap { ProfileRegistry.videoEncoders[$0.encoder] }
        arguments += encoderProfile?.deviceArguments ?? []
        let upload = encoderProfile?.uploadFilter(hdr: video?.hdr != nil).map { [$0] } ?? []

        let graph: TimelineGraph.Graph?
        if let timeline = plan.timeline {
            // M8: one input per segment, then one typed filtergraph (see `TimelineGraph`).
            guard video?.isCopy != true, plan.trim == nil else { return nil }
            guard let (inputs, built) = self.timeline(timeline, path: inputPath, videoStreamIndex: video?.streamIndex ?? 0,
                                                      clearsDisplayMatrix: video?.clearsDisplayMatrix ?? false, filters: video?.filters ?? [],
                                                      includeAudio: !analysis && plan.audio != nil, includeVideo: video != nil,
                                                      extraVideo: upload, assets: assets) else { return nil }
            arguments += inputs
            graph = built
            arguments += ["-filter_complex", built.text]
            if video != nil { arguments += ["-map", built.videoLabel] }
            if let label = built.audioLabel { arguments += ["-map", label] }
        } else {
            graph = nil
            var window = plan.trim
            if let sample {
                let offset = plan.trim?.start ?? .zero
                guard let start = offset.adding(sample.start), let end = offset.adding(sample.end) else { return nil }
                window = TimeRange(start: start, end: end)
            }
            arguments += input(inputPath, videoStreamIndex: video?.streamIndex ?? 0, clearsDisplayMatrix: video?.clearsDisplayMatrix ?? false,
                               window: window)
            // Explicit mapping: never FFmpeg's automatic stream selection.
            if let video { arguments += ["-map", "0:\(video.streamIndex)"] }
            if let audio = plan.audio, !analysis { arguments += ["-map", "0:\(audio.streamIndex)"] }
        }
        // A soft subtitle track (M9): the chosen stream, or the external file as the last input.
        if let subtitle = plan.subtitle, !analysis {
            switch subtitle.source {
            case .embedded(let index, _):
                arguments += ["-map", "0:\(index)"]
            case .external(let source, let index, _):
                let input = plan.timeline?.nextInput ?? 1
                // Inputs must precede every output option, so the file is inserted before the mapping.
                let position = arguments.firstIndex(of: "-filter_complex") ?? arguments.firstIndex(of: "-map") ?? arguments.endIndex
                arguments.insert(contentsOf: fileInput(source.path), at: position)
                arguments += ["-map", "\(input):\(index)"]
            }
        }
        // Metadata policy: strip source metadata; write only an explicit title and the recording
        // date (spec section 5.3, D32). Chapters stay stripped: MP4/MOV write them as an extra text
        // track, which the output check would rightly reject as an unexpected stream.
        arguments += ["-map_metadata", "-1", "-map_chapters", "-1"]
        if let title = plan.title { arguments += ["-metadata", "title=" + title] }
        if let creationTime = plan.creationTime { arguments += ["-metadata", "creation_time=" + creationTime] }

        // Video
        if let video, video.isCopy {
            // Stream copy: no filters, timing changes, or pixel conversion (section 5.4).
            guard video.filters.isEmpty, plan.trim == nil, !video.clearsDisplayMatrix else { return nil }
            arguments += ["-c:v", "copy"]
            // Dolby Vision profile 5 has its own sample entry: `hvc1` would promise a plain HEVC picture.
            if video.codec == .hevc, plan.container.id.tagsHEVCAsHVC1 { arguments += ["-tag:v", video.hdr?.dolbyVisionProfile == 5 ? "dvh1" : "hvc1"] }
            // FFmpeg's MP4/MOV writer leaves the Dolby Vision record out unless asked.
            if video.hdr?.dolbyVisionProfile != nil, plan.container.fastStart { arguments += ["-strict", "unofficial"] }
        } else if let video {
            let filters = video.filters + upload
            if graph == nil, !filters.isEmpty {
                arguments += ["-filter:v", VideoFilter.chain(filters)]
            }
            // The encoder uses the filter's time base, not FFmpeg's default 1/(guessed frame rate).
            // That default merged frames 2× apart into duplicate timestamps in a timeline (M8
            // finding), and does the same to variable-frame-rate sources without one: a dashcam
            // clip with a 1/10000 time base and an average of 36 fps lost frames to collisions,
            // FFmpeg only logged it and exited 0, and the final check rejected the file.
            arguments += preserveVideoTimestamps
            if let range = video.colorRange { arguments += ["-color_range", range] }
            guard let videoProfile = ProfileRegistry.videoEncoders[video.encoder],
                  let videoEncoder = lossless ? ["-c:v", "ffv1", "-pix_fmt", video.pixelFormat] : videoProfile.arguments(rateControl: video.rateControl, speed: video.speed,
                                                            container: plan.container.id, budget: video.budget, hdr: video.hdr) else {
                return nil
            }
            arguments += videoEncoder
            if let pass { arguments += ["-pass", String(pass.number), "-passlogfile", pass.logPrefix] }
        } else {
            arguments += ["-vn"]
        }

        // Audio
        if let audio = plan.audio, !analysis, graph == nil || graph?.audioLabel != nil {
            if audio.isCopy {
                arguments += ["-c:a", "copy"]
            } else {
                guard let profile = ProfileRegistry.audioEncoders[audio.encoder],
                      let audioEncoder = profile.arguments(bitrate: audio.bitrate, channels: audio.channels) else {
                    return nil
                }
                arguments += audioEncoder
            }
        } else {
            arguments += ["-an"]
        }
        if let subtitle = plan.subtitle, !analysis {
            arguments += ["-c:s", subtitle.codec.subtitleEncoderName, "-dn"]
        } else {
            arguments += ["-sn", "-dn"]
        }

        // Muxer: the analysis pass discards its output.
        if analysis {
            arguments += ["-f", "null", "-"]
            return arguments
        }
        // MP4/MOV carry a limited-range tag only in a `colr` atom (x264 writes no VUI flag for the
        // default range — M8 finding), so an explicit range conversion writes it.
        // A timeline's inputs are its segments, so its sample is cut on the output side.
        if let sample, graph != nil {
            if sample.start != .zero { arguments += ["-ss", Timecode.ffmpegSeconds(sample.start)] }
            arguments += ["-t", Timecode.ffmpegSeconds(sample.end, minus: sample.start)]
        }
        let colr = video?.colorRange != nil && plan.container.fastStart
        if plan.container.fastStart { arguments += ["-movflags", colr ? "+faststart+write_colr" : "+faststart"] }
        arguments += ["-f", plan.container.muxer, "file:" + outputPath]
        return arguments
    }

    /// Input options shared by export and preview: no autorotation (the planner's filters apply
    /// orientation), a neutralized display matrix, and an optional source window.
    ///
    /// The window uses input `-ss`/`-t` with FFmpeg's default accurate seeking: decoding starts
    /// at the keyframe before `start`, and decoded frames and audio samples outside
    /// `[start, end)` are discarded. Timestamps of every selected stream are shifted by the same
    /// amount, so the output starts at zero and relative audio/video offsets are kept. Both
    /// bounds are passed in whole microseconds, rounded down (see `Timecode.ffmpegSeconds`).
    static func input(_ path: String, videoStreamIndex: Int, clearsDisplayMatrix: Bool, window: TimeRange?) -> [String] {
        var arguments = ["-protocol_whitelist", "file,pipe", "-noautorotate"]
        if clearsDisplayMatrix {
            arguments += ["-display_rotation:\(videoStreamIndex)", "0"]
        }
        if let window {
            if window.start != .zero { arguments += ["-ss", Timecode.ffmpegSeconds(window.start)] }
            arguments += ["-t", Timecode.ffmpegSeconds(window.end, minus: window.start)]
        }
        arguments += ["-i", "file:" + path]
        return arguments
    }

    /// A timeline's inputs and its filtergraph, built the same way for export and preview.
    /// `filters` are the compiled video filters; the graph applies the frame-rate one last.
    /// `nil` when a caption has not been rendered.
    static func timeline(_ timeline: TimelinePlan, path: String, videoStreamIndex: Int, clearsDisplayMatrix: Bool,
                         filters: [VideoFilter], includeAudio: Bool, includeVideo: Bool = true, extraVideo: [VideoFilter] = [],
                         assets: AuxiliaryAssets, readOffset: MediaTime? = nil) -> (inputs: [String], graph: TimelineGraph.Graph)? {
        guard let inputs = timelineInputs(timeline, path: path, videoStreamIndex: videoStreamIndex,
                                          clearsDisplayMatrix: clearsDisplayMatrix, assets: assets) else { return nil }
        let graph = TimelineGraph.build(timeline, videoStreamIndex: videoStreamIndex, spatial: filters.spatial,
                                        frameRate: filters.frameRate, includeAudio: includeAudio, includeVideo: includeVideo,
                                        extraVideo: extraVideo + (filters.palette.map { [$0] } ?? []), readOffset: readOffset)
        return (inputs, graph)
    }

    /// The inputs of a timeline: every segment of the source read with the same accurate seek
    /// as a single trim, then the replacement audio file, if any.
    /// Then the overlay layers in order: images by path, captions as their rendered PNGs.
    /// `nil` when a caption has not been rendered.
    static func timelineInputs(_ timeline: TimelinePlan, path: String, videoStreamIndex: Int, clearsDisplayMatrix: Bool,
                               assets: AuxiliaryAssets) -> [String]? {
        var arguments: [String] = []
        for segment in timeline.segments {
            arguments += input(path, videoStreamIndex: videoStreamIndex, clearsDisplayMatrix: clearsDisplayMatrix, window: segment)
        }
        for clip in timeline.joined {
            arguments += input(clip.source.path, videoStreamIndex: clip.videoStreamIndex, clearsDisplayMatrix: clip.video.hasDisplayMatrix,
                               window: nil)
        }
        if case .replacement(let replacement) = timeline.audio {
            arguments += fileInput(replacement.source.path)
        }
        for layer in timeline.overlays {
            switch layer.content {
            case .image(let source):
                arguments += fileInput(source.path)
            case .caption(let index):
                guard let rendered = assets.captions[index] else { return nil }
                arguments += fileInput(rendered)
            }
        }
        return arguments
    }

    /// Inspect a file with FFprobe (local files only; remote playlist entries are refused).
    public static func probe(path: String) -> [String] {
        ["-hide_banner", "-v", "error", "-protocol_whitelist", "file",
         "-show_format", "-show_streams", "-show_chapters", "-of", "json", "file:" + path]
    }

    /// Side data types of one video stream's first frame: HDR10+ and unlabeled Dolby Vision are
    /// only visible there.
    public static func firstFrameSideData(path: String, streamIndex: Int) -> [String] {
        ["-hide_banner", "-v", "error", "-protocol_whitelist", "file", "-select_streams", String(streamIndex), "-read_intervals", "%+#1",
         "-show_frames", "-show_entries", "frame_side_data=side_data_type", "-of", "json", "file:" + path]
    }

    /// The first video stream's packet times, one `pts,duration` line each (see `OutputVerifier.packetEnd`).
    public static func videoPackets(path: String) -> [String] {
        ["-hide_banner", "-v", "error", "-protocol_whitelist", "file", "-select_streams", "v:0",
         "-show_entries", "packet=pts_time,duration_time", "-of", "csv=p=0", "file:" + path]
    }
}
