/// The timeline and video filter chain for one draft, shared by export and preview
/// (specification sections 6.3, 10: "Preview and export share timeline/filter planning").
public struct CompiledEdits: Sendable, Hashable, Codable {
    /// Source range to read, or `nil` for the whole source.
    public var trim: TimeRange?
    /// Video filters in canonical order (section 6.3 steps 1, 6, 10).
    public var filters: [VideoFilter]
    /// Neutralize the source display matrix (orientation is applied by `filters` instead).
    public var clearsDisplayMatrix: Bool
    /// Upright, square-pixel source size: the space crop coordinates refer to.
    public var referenceWidth: Int
    public var referenceHeight: Int
    /// Final picture size, aligned for the encoder.
    public var width: Int
    public var height: Int
    /// Output duration when known: the trim length, else the source duration (or, with a
    /// timeline, its final length).
    public var duration: MediaTime?
    /// The M8 timeline, or `nil` for the simple single-range path (`trim` + `filters`).
    public var timeline: TimelinePlan? = nil
    /// Range tag the output must carry after an explicit range conversion.
    public var colorRange: String? = nil
    /// FFmpeg filters beyond the basic set that this plan needs (checked against listings).
    public var requiredFilters: Set<String> = []

    /// Spatial and per-frame filters without the final frame-rate conversion (the timeline
    /// applies fades between them and `fps`).
    public var frameRateFilter: VideoFilter? { filters.frameRate }

    /// The output length export plans and verifies against: unknown for a trim of a source whose
    /// own length is unknown, whatever the trim says.
    func knownDuration(sourceDuration: MediaTime?) -> MediaTime? {
        trim != nil && sourceDuration == nil ? nil : duration
    }
}

/// Compiles an `EditRecipe` against one inspected video stream. Pure: no processes or UI.
///
/// Canonical order (section 6.3):
/// 1. Normalize: square pixels, then the source display matrix as an explicit transpose
///    (autorotation is disabled; the input matrix is neutralized so it is not applied twice).
/// 4. Trim: the input is read over the half-open source range `[start, end)`. Every selected
///    stream is trimmed against the same presentation origin, so relative audio/video offsets
///    are kept (no per-stream timestamp reset).
/// 6. Crop (in upright, square-pixel source coordinates), user rotation, flips, resize.
/// 10. Explicit constant frame rate, if chosen.
///
/// Scaling happens once where possible: the square-pixel correction is folded into the final
/// scale unless a crop needs square-pixel coordinates first. Every scale is followed by
/// `setsar=1` (M2 finding: `scale` alone keeps the display aspect by changing the SAR).
public enum EditCompiler {
    public struct Alignment: Sendable, Hashable {
        public var width: Int
        public var height: Int
        public var codecName: String

        public init(width: Int, height: Int, codecName: String) {
            self.width = max(width, 1)
            self.height = max(height, 1)
            self.codecName = codecName
        }

        /// No alignment: the reference picture for stills and crop editing.
        public static let none = Alignment(width: 1, height: 1, codecName: "")

        var requirement: String {
            switch (width, height) {
            case (2, 2): "even dimensions"
            case (2, 1): "an even width"
            case (1, 2): "an even height"
            default: "a width in multiples of \(width) and a height in multiples of \(height)"
            }
        }
    }

    public enum Outcome: Sendable, Hashable {
        case compiled(CompiledEdits, notes: [ValidationIssue])
        case blocked([ValidationIssue])

        /// The compiled edits, or `nil` when blocked.
        public var edits: CompiledEdits? { if case .compiled(let edits, _) = self { edits } else { nil } }
    }

    /// The selected source audio, for the timeline (reverse memory estimate, speed, mute).
    public struct SourceAudio: Sendable, Hashable {
        public var streamIndex: Int
        public var properties: AudioProperties?

        public init(streamIndex: Int, properties: AudioProperties?) {
            self.streamIndex = streamIndex
            self.properties = properties
        }
    }

    /// Conservative memory budget for reverse, which buffers every decoded frame (section 6.3).
    public static let reverseMemoryBudget: Int64 = 1 << 30
    public static let maximumSegments = 20
    public static let maximumLoops = 50
    /// FFmpeg inputs one timeline may open by default (decision D22, code review R09): every
    /// expanded segment (after Loop Video to Audio) is its own demuxer and decoder, plus the
    /// replacement audio and one input per caption or image. Admission counts what FFmpeg will
    /// open, not each limit separately (20 segments × 50 repeats would be 1,001 inputs). The
    /// person can change it in Settings › General within `timelineInputRange`.
    public static let defaultMaximumTimelineInputs = 64
    /// Accepted values for the limit; anything else is clamped into it.
    public static let timelineInputRange = 8...1024

    public static func compile(_ edits: EditRecipe, video: VideoProperties, sourceDuration: MediaTime?,
                               alignment: Alignment, audio: SourceAudio? = nil, fontAttachments: [Int] = [],
                               maximumTimelineInputs: Int = defaultMaximumTimelineInputs) -> Outcome {
        let maximumTimelineInputs = min(max(maximumTimelineInputs, timelineInputRange.lowerBound), timelineInputRange.upperBound)
        var issues: [ValidationIssue] = []

        // Timeline
        let trim = normalizedTrim(edits.trim, sourceDuration: sourceDuration)
        if !edits.segments.isEmpty, edits.trim != nil {
            issues.block(.trimInvalid, "edits.segments", "A trim and a list of segments can't be used together.", "Remove the trim or the segments.")
        }
        if let trim, edits.segments.isEmpty {
            if trim.start.isNegative {
                issues.block(.trimInvalid, "edits.trim.start", "The start time is before the beginning of the video.", "Choose a start time of 0 or later.")
            }
            if let sourceDuration, trim.end > sourceDuration {
                issues.block(.trimInvalid, "edits.trim.end", "The end time is after the end of the video.",
                             "Choose an end time no later than \(Timecode.format(sourceDuration)).")
            }
            let minimum = minimumTrimDuration(frameRate: video.frameTiming.nominalRate)
            if trim.duration < minimum {
                issues.block(.trimInvalid, "edits.trim", "The selected range is too short to convert.",
                             "Choose a range of at least \(Timecode.format(minimum)).")
            }
            if sourceDuration == nil {
                issues.note(.trimUnverified, "edits.trim", "The video's length is unknown, so the result may be shorter than the selected range.")
            }
        }

        // Per-frame effects first (section 6.3 step 2).
        var filters: [VideoFilter] = []
        var colorRange: String?
        var requiredFilters: Set<String> = []
        if edits.deinterlace { filters.append(.deinterlace) }
        if edits.toneMapHDR, video.isHDR {
            filters.append(.toneMapToSDR(hlg: video.dynamicRange == .hdrHLG))
            requiredFilters.formUnion(["zscale", "tonemap"])
        } else if video.isHDR, video.isMissingHDRTags, video.hasStandardHDRColor {
            filters.append(.tagHDR(hlg: video.dynamicRange == .hdrHLG))
        }
        switch edits.rangeConversion {
        case .keep:
            break
        case .fullToLimited, .limitedToFull:
            let from = edits.rangeConversion == .fullToLimited ? "pc" : "tv"
            if video.colorRange == from {
                filters.append(.rangeConversion(edits.rangeConversion))
                colorRange = from == "pc" ? "tv" : "pc"
            } else {
                issues.block(.rangeConversionInvalid, "edits.rangeConversion",
                             video.colorRange == nil
                                 ? "The video doesn't say whether it is full or limited range, so it can't be converted."
                                 : "The video is already \(video.colorRange == "pc" ? "full" : "limited") range.",
                             "Choose Keep for the color range.")
            }
        }

        // Geometry
        let needsSquarePixels = video.sampleAspectRatio != .one
        let reference = video.displaySize
        var current = reference
        var squarePending = needsSquarePixels

        let crop = edits.crop.flatMap { $0.isFullFrame(width: reference.width, height: reference.height) ? nil : $0 }
        if crop != nil, needsSquarePixels {
            // Crop coordinates are square-pixel coordinates, so square pixels come first here.
            let square = video.squarePixelSize
            filters += [.scale(width: square.width, height: square.height), .setSampleAspectRatioToSquare]
            squarePending = false
        }
        switch video.orientation {
        case .rotatedClockwise(90): filters.append(.transposeClockwise)
        case .rotatedClockwise(180): filters.append(.rotate180)
        case .rotatedClockwise(270): filters.append(.transposeCounterClockwise)
        default: break
        }
        // Burned-in subtitles are drawn here, on the upright picture (M9).
        let normalizationCount = filters.count
        if let crop {
            if crop.fits(width: reference.width, height: reference.height) {
                filters.append(.crop(x: crop.x, y: crop.y, width: crop.width, height: crop.height))
                current = (crop.width, crop.height)
            } else {
                issues.block(.cropInvalid, "edits.crop",
                             "The crop must lie inside the \(reference.width) × \(reference.height) picture and be at least \(CropRect.minimumSide) pixels on each side.",
                             "Adjust the crop or choose Reset.")
            }
        }
        switch edits.rotation {
        case .none: break
        case .clockwise90: filters.append(.transposeClockwise)
        case .upsideDown: filters.append(.rotate180)
        case .counterClockwise90: filters.append(.transposeCounterClockwise)
        }
        if edits.rotation.swapsDimensions { current = (current.1, current.0) }
        if edits.flipHorizontal { filters.append(.flipHorizontal) }
        if edits.flipVertical { filters.append(.flipVertical) }

        let requested = edits.resize.size(forWidth: current.0, height: current.1)
        let sizeValid = (2...ResizeChoice.maximumSide).contains(requested.width) && (2...ResizeChoice.maximumSide).contains(requested.height)
        if !sizeValid {
            issues.block(.sizeInvalid, "edits.resize", "The picture size must be between 2 and \(ResizeChoice.maximumSide) pixels on each side.",
                         "Choose another size.")
        }
        let aligned = (width: requested.width / alignment.width * alignment.width,
                       height: requested.height / alignment.height * alignment.height)
        if sizeValid, aligned.width < 2 || aligned.height < 2 {
            issues.block(.videoStreamInvalid, "edits.resize", "The picture is too small to convert.", "Choose a larger size.")
        }
        if squarePending || aligned != current {
            filters += [.scale(width: aligned.width, height: aligned.height), .setSampleAspectRatioToSquare]
        }
        if sizeValid, aligned != requested {
            issues.note(.dimensionsRounded, "output.video.size",
                        "The picture size will be \(aligned.width) × \(aligned.height) (from \(requested.width) × \(requested.height)) because \(alignment.codecName) needs \(alignment.requirement).")
        }

        if edits.denoise != .off { filters.append(.denoise(edits.denoise)) }
        requiredFilters.formUnion(filters.compactMap(\.requiredFilter))

        if case .constant(let rate) = edits.frameRate {
            if FrameRateChoice.offered.contains(rate) {
                filters.append(.frameRate(rate))
                issues.note(.frameRateConverted, "edits.frameRate",
                            "The video will be converted to a constant \(FrameRateChoice.label(rate)); frames may be repeated or dropped.")
            } else {
                issues.block(.frameRateInvalid, "edits.frameRate", "This frame rate isn't offered.", "Choose another frame rate or Same as Source.")
            }
        }

        var timeline: TimelinePlan?
        if edits.changesTimeline {
            timeline = compileTimeline(edits, video: video, sourceDuration: sourceDuration, trim: trim, audio: audio,
                                       frame: aligned, issues: &issues, requiredFilters: &requiredFilters)
            if var planned = timeline {
                compileLayers(edits, frame: aligned, duration: planned.duration, normalizationCount: normalizationCount,
                              fontAttachments: fontAttachments, into: &planned, issues: &issues, requiredFilters: &requiredFilters)
                if video.isHDR, !edits.toneMapHDR { planned.keepsHDR = true }
                timeline = planned
                if planned.nextInput > maximumTimelineInputs {
                    issues.block(.timelineInvalid, "edits",
                                 "These edits would read \(planned.nextInput) inputs at once (\(planned.segments.count) segment reads after repeats, plus joined videos, audio, captions, and images); at most \(maximumTimelineInputs) are allowed.",
                                 "Use fewer segments or repeats (Fit to Video, or a shorter audio file) or fewer captions and images, or raise the limit in Settings › General.")
                }
            }
        }

        if issues.hasBlockingIssue { return .blocked(issues.blocking) }
        return .compiled(CompiledEdits(
            trim: timeline == nil ? trim : nil, filters: filters, clearsDisplayMatrix: video.hasDisplayMatrix,
            referenceWidth: reference.width, referenceHeight: reference.height,
            width: aligned.width, height: aligned.height,
            duration: timeline?.duration ?? trim.map(\.duration) ?? sourceDuration,
            timeline: timeline, colorRange: colorRange, requiredFilters: requiredFilters
        ), notes: issues)
    }

    /// Segments, speed, reverse, fades, and replacement audio (section 6.3). Every operation
    /// here needs a finite, measured length: none is enabled from a guessed duration.
    static func compileTimeline(_ edits: EditRecipe, video: VideoProperties, sourceDuration: MediaTime?, trim: TimeRange?,
                                audio: SourceAudio?, frame: (width: Int, height: Int),
                                issues: inout [ValidationIssue], requiredFilters: inout Set<String>) -> TimelinePlan? {
        guard let sourceDuration else {
            issues.block(.timelineInvalid, "edits", "Segments, speed, reverse, fades, and replacement audio need the video's length, which is unknown.",
                         "Remove these edits, or use a video whose length can be read.")
            return nil
        }

        // Segments: the user's order, repeats allowed.
        var segments = edits.segments.isEmpty ? [trim ?? TimeRange(start: .zero, end: sourceDuration)!] : edits.segments
        if edits.segments.count > maximumSegments {
            issues.block(.timelineInvalid, "edits.segments", "Up to \(maximumSegments) segments can be joined.", "Remove some segments.")
        }
        let minimum = minimumTrimDuration(frameRate: video.frameTiming.nominalRate)
        for (index, segment) in edits.segments.enumerated() {
            if segment.start.isNegative || segment.end > sourceDuration || segment.duration < minimum {
                issues.block(.trimInvalid, "edits.segments[\(index)]",
                             "Segment \(index + 1) must lie within the video (0:00.000–\(Timecode.format(sourceDuration))) and be at least \(Timecode.format(minimum)) long.",
                             "Adjust segment \(index + 1).")
            }
        }
        if edits.segments.count >= 2 {
            issues.note(.segmentsJoined, "edits.segments", "\(edits.segments.count) segments will be joined in the order listed.")
        }

        // Joined videos (D34): concat needs the same picture, and the edits after it apply to all.
        // shortcut: no scale or pad for a different size; add it if mixed sources are ever joined.
        for (index, clip) in edits.joinedClips.enumerated() {
            let other = clip.video
            if other.width != video.width || other.height != video.height || other.sampleAspectRatio != video.sampleAspectRatio
                || other.orientation != video.orientation {
                issues.block(.timelineInvalid, "edits.joinedClips[\(index)]",
                             "“\(clip.source.fileName)” is \(other.displaySize.width) × \(other.displaySize.height), not \(video.displaySize.width) × \(video.displaySize.height) like this video, so they can't be joined.",
                             "Remove it, or join only videos of the same size and rotation.")
            }
            // One HDR or SDR treatment applies to the whole joined picture (D51).
            if other.isHDR != video.isHDR || (video.isHDR && other.dynamicRange != video.dynamicRange) || other.lacksUsableBaseLayer
                || (video.isHDR && other.hasStandardHDRColor != video.hasStandardHDRColor) {
                issues.block(.timelineInvalid, "edits.joinedClips[\(index)]",
                             "“\(clip.source.fileName)” is \(other.hdrName ?? "SDR") and this video is \(video.hdrName ?? "SDR"), so joining them would give one of them wrong colors.",
                             "Remove it, or convert the videos to the same HDR or SDR format first.")
            }
        }
        if edits.subtitles?.mode == .burnIn, !edits.joinedClips.isEmpty {
            issues.block(.timelineInvalid, "edits.subtitles", "Subtitles can't be burned into joined videos.",
                         "Choose no subtitles, or remove the joined videos.")
        }
        if !edits.joinedClips.isEmpty {
            issues.note(.segmentsJoined, "edits.joinedClips", "\(edits.joinedClips.count + 1) videos will be joined in the order listed.")
        }

        // Speed.
        guard PlaybackSpeed.offered.contains(edits.speed), let inverse = Rational(edits.speed.rate.denominator, edits.speed.rate.numerator) else {
            issues.block(.timelineInvalid, "edits.speed", "This speed isn't offered.", "Choose another speed.")
            return nil
        }
        var total = MediaTime.zero
        for segment in segments { total = total.adding(segment.duration) ?? total }
        for clip in edits.joinedClips { total = total.adding(clip.duration) ?? total }
        guard let edited = total.multiplied(by: inverse), edited.isPositive else {
            issues.block(.timelineInvalid, "edits", "The edited video has no length.", "Check the segments.")
            return nil
        }

        // Audio.
        var timelineAudio: TimelinePlan.Audio = .none
        if let audio {
            if edits.speed != .normal, edits.speedAudio == .mute {
                issues.note(.audioLeftOut, "edits.speed", "The audio is left out at this speed, as chosen.", severity: .warning)
            } else if edits.reverse, !edits.reverseAudio {
                issues.note(.audioLeftOut, "edits.reverse", "The audio is left out of the reversed video, as chosen.", severity: .warning)
            } else {
                timelineAudio = .source(streamIndex: audio.streamIndex)
            }
        }
        if edits.speed != .normal, case .source = timelineAudio { requiredFilters.insert("atempo") }

        // Replacement audio and its duration policy (section 6.3).
        var duration = edited
        var hold: MediaTime?
        var trimsVideo = false
        if let replacement = edits.replacementAudio {
            guard replacement.duration.isPositive else {
                issues.block(.timelineInvalid, "edits.replacementAudio", "The replacement audio's length is unknown.", "Choose another audio file.")
                return nil
            }
            timelineAudio = .replacement(.init(source: replacement.source, streamIndex: replacement.streamIndex,
                                               policy: replacement.policy, duration: replacement.duration))
            switch replacement.policy {
            case .fitToVideo:
                duration = edited
            case .loopVideo:
                duration = replacement.duration
                if !edits.joinedClips.isEmpty {
                    issues.block(.timelineInvalid, "edits.replacementAudio", "Loop Video to Audio can't repeat joined videos.",
                                 "Choose Fit to Video or Keep Audio Length.")
                }
                // Exact ceiling of audio ÷ video in Int128 (a Double ratio could exceed Int and trap).
                let numerator = Int128(replacement.duration.value) * Int128(edited.timescale)
                let denominator = Int128(edited.value) * Int128(replacement.duration.timescale)
                let loops = Int(clamping: (numerator + denominator - 1) / denominator)
                if loops > maximumLoops {
                    issues.block(.timelineInvalid, "edits.replacementAudio",
                                 "The audio is \(loops) times longer than the video; at most \(maximumLoops) repeats are allowed.",
                                 "Choose Fit to Video or a shorter audio file.")
                } else if loops > 1 {
                    segments = Array(repeating: segments, count: loops).flatMap { $0 }
                }
                trimsVideo = true
            case .keepAudioLength:
                duration = replacement.duration
                if replacement.duration > edited {
                    hold = replacement.duration.subtracting(edited)
                } else if replacement.duration < edited {
                    trimsVideo = true
                }
            }
            issues.note(.replacementAudioPlanned, "edits.replacementAudio",
                        "The output will be \(Timecode.format(duration)) long with the replacement audio.")
        }

        // Reverse buffers every decoded frame: admit it only within a conservative budget.
        if edits.reverse {
            requiredFilters.insert("reverse")
            if case .source = timelineAudio { requiredFilters.insert("areverse") }
            guard let rate = video.frameTiming.nominalRate, rate.isPositive else {
                issues.block(.reverseTooLong, "edits.reverse", "Reverse needs the video's frame rate, which is unknown.", "Turn off Reverse.")
                return nil
            }
            var sourceTotal = MediaTime.zero
            for segment in segments { sourceTotal = sourceTotal.adding(segment.duration) ?? sourceTotal }
            for clip in edits.joinedClips { sourceTotal = sourceTotal.adding(clip.duration) ?? sourceTotal }
            let frames = (sourceTotal.seconds * Double(rate.numerator) / Double(rate.denominator)).rounded(.up)
            let frameBytes = Double(frame.width * frame.height) * bytesPerPixel(video.pixelFormat)
            var bytes = frames * frameBytes
            if case .source = timelineAudio {
                let sampleRate = Double(audio?.properties?.sampleRate ?? 48_000)
                bytes += edited.seconds * sampleRate * Double(max(audio?.properties?.channels ?? 2, 1)) * 4
            }
            if bytes > Double(reverseMemoryBudget) {
                let perSecond = bytes / max(sourceTotal.seconds, 0.001)
                let allowed = Double(reverseMemoryBudget) / perSecond
                issues.block(.reverseTooLong, "edits.reverse",
                             "Reversing this much video needs about \(Int((bytes / Double(1 << 20)).rounded())) MB of memory, more than the \(reverseMemoryBudget >> 20) MB allowed.",
                             "Reverse a shorter part: at most about \(Int(allowed.rounded(.down))) seconds at this size, or make the picture smaller.")
            }
        }

        // Fades stay inside the output.
        for (fade, name) in [(edits.fadeIn, "fadeIn"), (edits.fadeOut, "fadeOut")] {
            if let fade, !fade.isPositive {
                issues.block(.fadeInvalid, "edits.\(name)", "A fade must be longer than zero.", "Choose a longer fade or turn it off.")
            }
        }
        let fades = (edits.fadeIn ?? .zero).adding(edits.fadeOut ?? .zero) ?? .zero
        if fades > duration {
            issues.block(.fadeInvalid, "edits.fadeOut", "The fades are longer than the \(Timecode.format(duration)) output.",
                         "Shorten the fades; they never make the video longer.")
        }
        if edits.fadeIn != nil || edits.fadeOut != nil {
            requiredFilters.insert("fade")
            if edits.fadeAudio, timelineAudio != .none { requiredFilters.insert("afade") }
        }
        let normalizesLoudness = edits.normalizeLoudness && timelineAudio != .none
        if normalizesLoudness { requiredFilters.formUnion(["loudnorm", "aresample"]) }
        var plan = TimelinePlan(segments: segments, speed: edits.speed.rate, reverse: edits.reverse, audio: timelineAudio,
                                fadeIn: edits.fadeIn, fadeOut: edits.fadeOut, fadeAudio: edits.fadeAudio,
                                editedDuration: edited, duration: duration, holdLastFrame: hold, trimsVideo: trimsVideo)
        plan.normalizeLoudness = normalizesLoudness
        plan.joined = edits.joinedClips
        if edits.reverse, let rate = video.frameTiming.nominalRate {
            plan.sourceFrameDuration = MediaTime(value: rate.denominator, timescale: rate.numerator)
        }
        return plan
    }

    /// Blurs, captions, image overlays, and burned-in subtitles (M9, D29). Values only: the
    /// caption text and file paths never enter the graph.
    static func compileLayers(_ edits: EditRecipe, frame: (width: Int, height: Int), duration: MediaTime, normalizationCount: Int,
                              fontAttachments: [Int], into timeline: inout TimelinePlan,
                              issues: inout [ValidationIssue], requiredFilters: inout Set<String>) {
        func checkInterval(_ interval: TimeRange?, _ field: String, _ name: String) {
            guard let interval else { return }
            if interval.start.isNegative || interval.end > duration {
                issues.block(.overlayInvalid, field, "\(name) must appear within the \(Timecode.format(duration)) output.", "Adjust its start and end times.")
            }
        }
        func checkKeys(_ keys: [LayerKey], _ field: String, _ name: String) {
            if keys.count > LayerKey.limit {
                issues.block(.overlayInvalid, field, "\(name) allows up to \(LayerKey.limit) position keys.", "Remove a key before adding another.")
            } else if !LayerKey.valid(keys) {
                issues.block(.overlayInvalid, field, "\(name) needs distinct, ordered position key times.", "Remove the overlapping position keys.")
            }
        }
        var layers: [OverlayLayer] = []
        for (index, caption) in edits.captions.enumerated() {
            let field = "edits.captions[\(index)]"
            if caption.text.allSatisfy(\.isWhitespace) { issues.block(.overlayInvalid, field, "Caption \(index + 1) has no text.", "Type the caption or remove it.") }
            if !Caption.sizeRange.contains(caption.size) { issues.block(.overlayInvalid, field, "Caption \(index + 1)'s size is out of range.", "Choose another size.") }
            checkInterval(caption.interval, field, "Caption \(index + 1)")
            // Rendered at the final output size, so it is placed at the origin unscaled.
            layers.append(OverlayLayer(content: .caption(index: index), x: 0, y: 0, width: frame.width, height: frame.height,
                                       opacity: 1, interval: caption.interval))
        }
        for (index, overlay) in edits.overlays.enumerated() {
            let field = "edits.overlays[\(index)]"
            if !(1...ResizeChoice.maximumSide).contains(overlay.width) || overlay.imageWidth < 1 || overlay.imageHeight < 1 {
                issues.block(.overlayInvalid, field, "Image \(index + 1) needs a width between 1 and \(ResizeChoice.maximumSide) pixels.", "Choose another width.")
            }
            if overlay.keyframes.isEmpty, overlay.x < 0 || overlay.y < 0 || overlay.x >= frame.width || overlay.y >= frame.height {
                issues.block(.overlayInvalid, field, "Image \(index + 1) must start inside the \(frame.width) × \(frame.height) picture.", "Move it inside the picture.")
            }
            if !(0...1).contains(overlay.opacity) { issues.block(.overlayInvalid, field, "Image \(index + 1)'s opacity must be between 0 and 100%.", "Choose another opacity.") }
            checkInterval(overlay.interval, field, "Image \(index + 1)")
            checkKeys(overlay.keyframes, field, "Image \(index + 1)")
            layers.append(OverlayLayer(content: .image(source: overlay.source), x: overlay.x, y: overlay.y, width: overlay.width,
                                       height: overlay.height, opacity: overlay.opacity, interval: overlay.interval,
                                       keyframes: overlay.keyframes.isEmpty ? nil : overlay.keyframes))
        }
        for (index, blur) in edits.blurs.enumerated() {
            let field = "edits.blurs[\(index)]"
            if blur.width < BlurRegion.minimumSide || blur.height < BlurRegion.minimumSide {
                issues.block(.overlayInvalid, field, "Blur \(index + 1) must be at least \(BlurRegion.minimumSide) × \(BlurRegion.minimumSide) pixels.", "Make it larger.")
            } else if blur.width > frame.width || blur.height > frame.height
                        || (blur.keyframes.isEmpty && (blur.x < 0 || blur.y < 0 || blur.x > frame.width - blur.width || blur.y > frame.height - blur.height)) {
                issues.block(.overlayInvalid, field, "Blur \(index + 1) must lie inside the \(frame.width) × \(frame.height) picture.", "Move or resize it.")
            }
            if !BlurRegion.strengthRange.contains(blur.strength) { issues.block(.overlayInvalid, field, "Blur \(index + 1)'s strength isn't offered.", "Choose another strength.") }
            checkInterval(blur.interval, field, "Blur \(index + 1)")
            checkKeys(blur.keyframes, field, "Blur \(index + 1)")
        }
        if !edits.blurs.isEmpty { requiredFilters.formUnion(["split", "crop", "boxblur", "overlay"]) }
        timeline.blurs = edits.blurs
        if !layers.isEmpty { requiredFilters.insert("overlay") }
        if edits.overlays.contains(where: { $0.opacity < 1 }) { requiredFilters.insert("colorchannelmixer") }
        timeline.overlays = layers

        if let subtitles = edits.subtitles, subtitles.mode == .burnIn {
            requiredFilters.insert("subtitles")
            let format = BurnInPlan.Format(codec: subtitles.source.codecName)
            var fonts: [Int] = []
            if case .embedded = subtitles.source { fonts = fontAttachments }
            timeline.burnIn = BurnInPlan(source: subtitles.source, stagedName: "subtitles." + format.fileExtension, fontAttachments: fonts,
                                         normalizationFilterCount: normalizationCount)
        }
    }

    /// Decoded size per pixel for a pixel format (conservative for unknown formats).
    static func bytesPerPixel(_ format: String?) -> Double {
        guard let format else { return 4 }
        let deep = format.contains("10") || format.contains("12") || format.contains("16")
        let base: Double = if format.contains("444") || format.hasPrefix("rgb") || format.hasPrefix("bgr") || format.hasPrefix("gbr") { 3 }
            else if format.contains("422") { 2 } else if format.contains("420") || format == "nv12" { 1.5 } else { 4 }
        return deep ? base * 2 : base
    }

    /// A trim covering the whole known source is no trim.
    static func normalizedTrim(_ trim: TimeRange?, sourceDuration: MediaTime?) -> TimeRange? {
        guard let trim else { return nil }
        if let sourceDuration, trim.start == .zero, trim.end == sourceDuration { return nil }
        return trim
    }

    /// Twice the verification tolerance (max(2 frames, 100 ms)), so a nearly empty result can
    /// never pass the duration check.
    public static func minimumTrimDuration(frameRate: Rational?) -> MediaTime {
        let tolerance = Planner.durationTolerance(frameRate: frameRate)
        return tolerance.multiplied(by: Rational(2, 1)!) ?? tolerance
    }
}
