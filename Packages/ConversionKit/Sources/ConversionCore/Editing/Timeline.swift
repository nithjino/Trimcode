/// The M8 timeline: ordered source segments, speed, reverse, fades, and replacement audio,
/// compiled once and shared by export and preview (specification section 6.3).
///
/// Graph order (one `-filter_complex`, every value numeric or a fixed keyword, labels generated):
/// 1. One input per segment, each read with the same accurate input seek as a single trim, so
///    every segment starts at zero with its audio/video offset kept; `concat` joins them in order.
/// 2. Speed: `setpts` for video, a chained `atempo` for audio (pitch kept).
/// 3. Per-frame and geometry filters (`CompiledEdits.filters`: deinterlace, range conversion,
///    orientation, crop, rotation, flips, resize, denoise).
/// 4. Reverse (`reverse`/`areverse`). Reversing after the spatial filters produces the same
///    frames as before them and buffers the smaller, final-size pictures (decision D18).
/// 5. Duration policy for replacement audio (hold the last frame, or trim).
/// 6. Blurs, then captions and image overlays, in output coordinates and time.
/// 7. Fades inside the final duration; loudness normalization comes just before the audio fades.
/// 8. Explicit frame-rate conversion last.
public struct TimelinePlan: Sendable, Hashable, Codable {
    public enum Audio: Sendable, Hashable, Codable {
        /// No audio in the output.
        case none
        /// The selected source audio, through speed, reverse, and fades.
        case source(streamIndex: Int)
        case replacement(ReplacementPlan)
    }

    public struct ReplacementPlan: Sendable, Hashable, Codable {
        public var source: SourceIdentity
        public var streamIndex: Int
        public var policy: AudioDurationPolicy
        public var duration: MediaTime
    }

    /// Source ranges read in order (already repeated for Loop Video to Audio).
    public var segments: [TimeRange]
    public var speed: Rational
    public var reverse: Bool
    public var audio: Audio
    public var fadeIn: MediaTime?
    public var fadeOut: MediaTime?
    public var fadeAudio: Bool
    /// Edited video length: one pass over the segments, after speed.
    public var editedDuration: MediaTime
    /// Final output length (after the replacement audio policy).
    public var duration: MediaTime
    /// Keep Audio Length with longer audio: the last frame is held this long.
    public var holdLastFrame: MediaTime?
    /// Loop Video to Audio, or Keep Audio Length with shorter audio: the video is cut at `duration`.
    public var trimsVideo: Bool
    /// Blurred rectangles in final output coordinates and time, under the overlays (step 7, D29).
    public var blurs: [BlurRegion] = []
    /// Captions and image overlays in final output coordinates and time (M9, step 7).
    public var overlays: [OverlayLayer] = []
    /// `loudnorm` on the output audio, before the audio fades (D29).
    public var normalizeLoudness = false
    /// Subtitles drawn at source time on every segment (M9, step 3).
    public var burnIn: BurnInPlan?
    /// Whole videos joined after the segments, one input each (D34).
    public var joined: [JoinedClip] = []
    /// Nominal source frame duration used to locate the first reversed frame.
    public var sourceFrameDuration: MediaTime?
    /// HDR kept as HDR (D51): `overlay` works in 10-bit instead of its 8-bit default.
    public var keepsHDR: Bool?

    /// Inputs read into the concat: the segments, then the joined videos.
    public var readInputs: Int { segments.count + joined.count }

    /// The input index of the replacement audio (after every segment and joined input).
    public var replacementInput: Int { readInputs }

    /// Input index of overlay image `layer`: after the reads and the replacement audio.
    /// Caption layers use their rendered PNG as an input at the same position.
    public func overlayInput(_ layer: Int) -> Int {
        readInputs + (hasReplacement ? 1 : 0) + layer
    }

    /// The input after every timeline input (an external soft subtitle file).
    public var nextInput: Int { readInputs + (hasReplacement ? 1 : 0) + overlays.count }

    var hasReplacement: Bool {
        if case .replacement = audio { true } else { false }
    }

    /// The single segment read that starts at edited `time`, and the concat time it starts at
    /// (pass it to `TimelineGraph.build` as `readOffset`), so a still need not decode the output
    /// before it. `nil` when the frame there needs earlier frames (reverse), lies in the held last
    /// frame, or lies in a joined video. `preroll` starts the read up to that much edited time
    /// earlier, within the same segment, for filters that need earlier frames.
    public func read(startingAtEdited time: MediaTime, preroll: MediaTime = .zero) -> (plan: TimelinePlan, readOffset: MediaTime)? {
        guard !reverse, let concat = time.multiplied(by: speed), let back = preroll.multiplied(by: speed) else { return nil }
        var start = MediaTime.zero
        for segment in segments {
            guard let end = start.adding(segment.duration) else { return nil }
            if concat < end {
                guard let wanted = concat.subtracting(start)?.subtracting(back) else { return nil }
                let offset = max(.zero, wanted)
                guard let from = segment.start.adding(offset), let readStart = start.adding(offset),
                      let read = TimeRange(start: from, end: segment.end) else { return nil }
                var plan = self
                plan.segments = [read]
                plan.joined = []
                return (plan, readStart)
            }
            start = end
        }
        return nil
    }

    public func sourceTime(forEdited time: MediaTime) -> MediaTime? {
        guard time >= .zero, time < duration, holdLastFrame == nil || time < editedDuration,
              let concat = time.multiplied(by: speed) else { return nil }
        var offset = concat
        if reverse {
            let frame = concat.roundedDown(to: sourceFrameDuration ?? .tenthOfASecond) ?? concat
            offset = max(.zero, reverseOrigin.subtracting(frame) ?? .zero)
        }
        for segment in segments {
            if offset < segment.duration { return segment.start.adding(offset) }
            guard let remaining = offset.subtracting(segment.duration) else { return nil }
            offset = remaining
        }
        return nil // Joined clip.
    }

    public func editedTime(forSource time: MediaTime, snappingTo outputStep: MediaTime? = nil) -> MediaTime {
        guard let inverse = Rational(speed.denominator, speed.numerator) else { return duration }
        let origin = reverse ? reverseOrigin : .zero
        let inputStep = reverse ? (sourceFrameDuration ?? .tenthOfASecond) : outputStep?.multiplied(by: speed)
        func outputTime(_ concat: MediaTime) -> MediaTime? {
            let position = reverse ? max(.zero, origin.subtracting(concat) ?? .zero) : concat
            return position.multiplied(by: inverse)
        }
        var offset = MediaTime.zero
        var first: MediaTime?
        var next: (source: MediaTime, edited: MediaTime)?
        for segment in segments {
            if segment.contains(time), let within = time.subtracting(segment.start),
               let concat = offset.adding(inputStep.flatMap { within.roundedDown(to: $0) } ?? within),
               let edited = outputTime(concat) {
                if !reverse { return min(edited, duration) }
                first = min(first ?? edited, edited)
            } else if time < segment.start, let edited = outputTime(offset) {
                if next.map({ (segment.start, edited) < ($0.source, $0.edited) }) ?? true {
                    next = (segment.start, edited)
                }
            }
            guard let end = offset.adding(segment.duration) else { break }
            offset = end
        }
        return min(first ?? next?.edited ?? duration, duration)
    }

    private var reverseOrigin: MediaTime {
        // Loop Video to Audio has already repeated the reads, and reverse flips all of them.
        let length = (segments.map(\.duration) + joined.map(\.duration)).reduce(MediaTime.zero) { total, part in
            total.adding(part) ?? total
        }
        return max(.zero, length.subtracting(sourceFrameDuration ?? .tenthOfASecond) ?? .zero)
    }

    public init(segments: [TimeRange], speed: Rational, reverse: Bool, audio: Audio, fadeIn: MediaTime?, fadeOut: MediaTime?,
                fadeAudio: Bool, editedDuration: MediaTime, duration: MediaTime, holdLastFrame: MediaTime?, trimsVideo: Bool,
                overlays: [OverlayLayer] = [], burnIn: BurnInPlan? = nil) {
        self.segments = segments
        self.speed = speed
        self.reverse = reverse
        self.audio = audio
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        self.fadeAudio = fadeAudio
        self.editedDuration = editedDuration
        self.duration = duration
        self.holdLastFrame = holdLastFrame
        self.trimsVideo = trimsVideo
        self.overlays = overlays
        self.burnIn = burnIn
    }
}

/// Serializes a `TimelinePlan` into FFmpeg filtergraph syntax. Only typed values reach the
/// text: integers, exact decimals, fixed filter names, and generated labels.
public enum TimelineGraph {
    public struct Graph: Sendable, Hashable {
        public var text: String
        /// Not in `text` when built without video.
        public var videoLabel: String
        /// `nil` when the graph produces no audio.
        public var audioLabel: String?
    }

    /// - Parameters:
    ///   - spatial: per-frame and geometry filters (no frame-rate conversion).
    ///   - frameRate: explicit constant frame rate, applied last.
    ///   - includeAudio: `false` for a two-pass analysis pass and for stills.
    ///   - extraVideo: preview-only downscaling, appended at the very end.
    ///   - includeVideo: `false` for audio-only formats (D36).
    ///   - readOffset: concat time the (single) read starts at, from `TimelinePlan.read(startingAtEdited:)`;
    ///     shifts the video so speed, layers, and fades keep their output times. Stills only (video).
    public static func build(_ timeline: TimelinePlan, videoStreamIndex: Int, spatial: [VideoFilter], frameRate: VideoFilter?,
                             includeAudio: Bool, includeVideo: Bool = true, extraVideo: [VideoFilter] = [],
                             readOffset: MediaTime? = nil) -> Graph {
        var chains: [String] = []
        let count = timeline.segments.count
        let reads = timeline.readInputs
        let sourceAudio: Int? = if case .source(let index) = timeline.audio, includeAudio { index } else { nil }

        // 3. Burn-in: on each segment's upright picture at its source time, before joining.
        var spatial = spatial
        var segmentVideo = (0..<count).map { "[\($0):\(videoStreamIndex)]" }
        if let burnIn = timeline.burnIn {
            let normalization = Array(spatial.prefix(burnIn.normalizationFilterCount))
            spatial = Array(spatial.dropFirst(burnIn.normalizationFilterCount))
            for (index, segment) in timeline.segments.enumerated() {
                var steps = normalization.map(\.graphSyntax)
                if segment.start != .zero { steps.append("setpts=PTS+\(seconds(segment.start))/TB") }
                steps.append("subtitles=filename=\(burnIn.stagedName)" + (burnIn.usesAttachedFonts ? ":fontsdir=." : ""))
                if segment.start != .zero { steps.append("setpts=PTS-STARTPTS") }
                chains.append(segmentVideo[index] + steps.joined(separator: ",") + "[s\(index)]")
                segmentVideo[index] = "[s\(index)]"
            }
        }

        // Joined videos (D34): whole inputs after the segments.
        segmentVideo += timeline.joined.enumerated().map { "[\(count + $0.offset):\($0.element.videoStreamIndex)]" }

        // 1. Segments.
        var videoInput: String
        var audioInput: String?
        if reads > 1, includeVideo || sourceAudio != nil {
            // Each segment's audio is made exactly as long as the segment, starting at its zero with
            // silence where the source's audio starts later than its video (M8 UI finding: concat
            // does not fill that gap, so a joined file came out 0.23 s too long and drifted).
            var segmentAudio: [String] = []
            if let sourceAudio {
                for (index, segment) in timeline.segments.enumerated() {
                    chains.append("[\(index):\(sourceAudio)]aresample=async=1:first_pts=0,apad,atrim=duration=\(seconds(segment.duration))[a\(index)]")
                    segmentAudio.append("[a\(index)]")
                }
                for (offset, clip) in timeline.joined.enumerated() {
                    let input = count + offset
                    // A joined video without sound contributes silence of its length.
                    let head = clip.audioStreamIndex.map { "[\(input):\($0)]aresample=async=1:first_pts=0,apad" } ?? "anullsrc=r=48000:cl=stereo"
                    chains.append(head + ",atrim=duration=\(seconds(clip.duration))[a\(input)]")
                    segmentAudio.append("[a\(input)]")
                }
            }
            let pads = (0..<reads).map { input in (includeVideo ? segmentVideo[input] : "") + (segmentAudio.isEmpty ? "" : segmentAudio[input]) }.joined()
            chains.append(pads + "concat=n=\(reads):v=\(includeVideo ? 1 : 0):a=\(sourceAudio == nil ? 0 : 1)"
                          + (includeVideo ? "[vcat]" : "") + (sourceAudio == nil ? "" : "[acat]"))
            videoInput = "[vcat]"
            audioInput = sourceAudio == nil ? nil : "[acat]"
        } else {
            videoInput = segmentVideo[0]
            audioInput = sourceAudio.map { "[0:\($0)]" }
        }

        // 2–7. Video.
        if includeVideo {
            var video: [String] = []
            if let readOffset { video.append("setpts=PTS+\(seconds(readOffset))/TB") }
            if timeline.speed != .one {
                video.append("setpts=PTS*\(timeline.speed.denominator)/\(timeline.speed.numerator)")
            }
            video += spatial.map(\.graphSyntax)
            if timeline.reverse { video.append("reverse") }
            if let hold = timeline.holdLastFrame { video.append("tpad=stop_mode=clone:stop_duration=\(seconds(hold))") }
            if timeline.trimsVideo { video.append("trim=duration=\(seconds(timeline.duration))") }
            // 7. Blurs, then captions and image overlays, in output coordinates and output time.
            if !timeline.blurs.isEmpty || !timeline.overlays.isEmpty {
                chains.append(videoInput + (video.isEmpty ? "null" : video.joined(separator: ",")) + "[base]")
                var below = "[base]"
                for (index, blur) in timeline.blurs.enumerated() {
                    chains.append(below + "split[bk\(index)][bc\(index)]")
                    let cropX = position(blur.x, keys: blur.keyframes, axis: \.x, limit: "in_w-out_w")
                    let cropY = position(blur.y, keys: blur.keyframes, axis: \.y, limit: "in_h-out_h")
                    chains.append("[bc\(index)]crop=\(blur.width):\(blur.height):\(cropX):\(cropY),boxblur=\(blur.radius):1[bb\(index)]")
                    let x = position(blur.x, keys: blur.keyframes, axis: \.x, limit: "main_w-overlay_w")
                    let y = position(blur.y, keys: blur.keyframes, axis: \.y, limit: "main_h-overlay_h")
                    let overlay = "overlay=x=\(x):y=\(y)" + (timeline.keepsHDR == true ? ":format=yuv420p10" : "") + enable(blur.interval)
                    chains.append("[bk\(index)][bb\(index)]" + overlay + "[bl\(index)]")
                    below = "[bl\(index)]"
                }
                for (index, layer) in timeline.overlays.enumerated() {
                    var prepare = ["format=rgba", "scale=\(layer.width):\(layer.height)"]
                    if layer.opacity < 1 { prepare.append("colorchannelmixer=aa=" + decimal(opacity: layer.opacity)) }
                    chains.append("[\(timeline.overlayInput(index)):v]" + prepare.joined(separator: ",") + "[ov\(index)]")
                    // Keyed images may hang off the right and bottom edges, like unkeyed ones (EditRecipe.Layer.maxPosition).
                    let x = position(layer.x, keys: layer.keyframes ?? [], axis: \.x, limit: "main_w-1")
                    let y = position(layer.y, keys: layer.keyframes ?? [], axis: \.y, limit: "main_h-1")
                    let overlay = "overlay=x=\(x):y=\(y):eof_action=repeat" + enable(layer.interval)
                    chains.append(below + "[ov\(index)]" + overlay + "[lay\(index)]")
                    below = "[lay\(index)]"
                }
                videoInput = below
                video = []
            }
            video += fades(timeline, audio: false)
            if let frameRate { video.append(frameRate.graphSyntax) }
            video += extraVideo.map(\.graphSyntax)
            chains.append(videoInput + (video.isEmpty ? "null" : video.joined(separator: ",")) + "[vout]")
        }

        // Audio.
        var audioLabel: String?
        if includeAudio {
            var audio: [String] = []
            switch timeline.audio {
            case .none:
                audioInput = nil
            case .source:
                if timeline.speed != .one { audio += atempo(timeline.speed) }
                if timeline.reverse { audio.append("areverse") }
            case .replacement(let replacement):
                audioInput = "[\(timeline.replacementInput):\(replacement.streamIndex)]"
                // Fit to Video pads shorter audio with silence; every policy ends exactly at `duration`.
                if replacement.policy == .fitToVideo { audio.append("apad=whole_dur=\(seconds(timeline.duration))") }
                audio.append("atrim=duration=\(seconds(timeline.duration))")
            }
            if let audioInput {
                audio += loudness(timeline)
                if timeline.fadeAudio { audio += fades(timeline, audio: true) }
                chains.append(audioInput + (audio.isEmpty ? "anull" : audio.joined(separator: ",")) + "[aout]")
                audioLabel = "[aout]"
            }
        }
        return Graph(text: chains.joined(separator: ";"), videoLabel: "[vout]", audioLabel: audioLabel)
    }

    /// Single-pass EBU R128 normalization. `loudnorm` works at 192 kHz, so the audio returns to
    /// 48 kHz, which every v1 audio encoder accepts.
    static func loudness(_ timeline: TimelinePlan) -> [String] {
        timeline.normalizeLoudness ? ["loudnorm=I=-16:TP=-1.5:LRA=11", "aresample=48000"] : []
    }

    static func fades(_ timeline: TimelinePlan, audio: Bool) -> [String] {
        let name = audio ? "afade" : "fade"
        var filters: [String] = []
        if let fadeIn = timeline.fadeIn { filters.append("\(name)=t=in:st=0:d=\(seconds(fadeIn))") }
        if let fadeOut = timeline.fadeOut, let start = timeline.duration.subtracting(fadeOut) {
            filters.append("\(name)=t=out:st=\(seconds(start)):d=\(seconds(fadeOut))")
        }
        return filters
    }

    /// `atempo` factors whose product is `speed`, each within the filter's classic 0.5…2 range.
    static func atempo(_ speed: Rational) -> [String] {
        var factors: [String] = []
        var remaining = speed
        let two = Rational(2, 1)!, half = Rational(1, 2)!
        while remaining > two, let next = Rational(remaining.numerator, remaining.denominator * 2) {
            factors.append("atempo=2")
            remaining = next
        }
        while remaining < half, let next = Rational(remaining.numerator * 2, remaining.denominator) {
            factors.append("atempo=0.5")
            remaining = next
        }
        if remaining != .one { factors.append("atempo=" + decimal(remaining)) }
        return factors
    }

    static func seconds(_ time: MediaTime) -> String { Timecode.ffmpegSeconds(time) }

    private static func enable(_ interval: TimeRange?) -> String {
        guard let interval else { return "" }
        let end = seconds(interval.end)
        return ":enable='between(t,\(seconds(interval.start)),\(end))*lt(t,\(end))'"
    }

    static func position(_ base: Int, keys: [LayerKey], axis: KeyPath<LayerKey, Int>, limit: String) -> String {
        guard let first = keys.first, let last = keys.last else { return String(base) }
        var expression = String(last[keyPath: axis])
        for (from, to) in zip(keys, keys.dropFirst()).reversed() {
            let start = seconds(from.time), end = seconds(to.time)
            let a = from[keyPath: axis], b = to[keyPath: axis]
            expression = "if(lt(t,\(end)),\(a)+(\(b)-(\(a)))*(t-\(start))/(\(end)-\(start)),\(expression))"
        }
        return "'clip(round(if(lt(t,\(seconds(first.time))),\(base),\(expression))),0,max(0,\(limit)))'"
    }

    /// Opacity as a decimal with at most three digits (0.000…1.000).
    static func decimal(opacity: Double) -> String {
        let thousandths = Int((min(max(opacity, 0), 1) * 1000).rounded())
        return decimal(Rational(Int64(thousandths), 1000)!)
    }

    /// Exact decimal of a rational with at most six fractional digits (offered speeds are exact).
    static func decimal(_ value: Rational) -> String {
        let whole = value.numerator / value.denominator
        var remainder = value.numerator % value.denominator
        var digits = ""
        for _ in 0..<6 where remainder != 0 {
            remainder *= 10
            digits.append(String(remainder / value.denominator))
            remainder %= value.denominator
        }
        return digits.isEmpty ? String(whole) : "\(whole).\(digits)"
    }
}
