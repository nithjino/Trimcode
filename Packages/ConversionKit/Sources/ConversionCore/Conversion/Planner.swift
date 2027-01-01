/// Pure validation and planning (specification sections 5, 6, 7.3). No processes, files, or UI.
///
/// Orientation policy (frozen in M2, spec section 6.2): FFmpeg autorotation is disabled; the
/// planner applies square-pixel normalization, then an explicit transpose for the source display
/// matrix, and neutralizes the input matrix so the output carries no stale rotation (FFmpeg 9
/// copies it otherwise — M2 finding). Mirrored or non-right-angle matrices are rejected.
///
/// Time-origin policy: outputs start at zero on a timeline common to all selected streams.
/// FFmpeg's default input handling subtracts the container start time from every stream, which
/// keeps relative audio/video offsets; `-copyts` is never used. Frame timing is preserved
/// (`-fps_mode passthrough`); constant-frame-rate conversion is a separate explicit choice (M5).
///
/// Edits (M5) compile through `EditCompiler`, which preview uses too, so the edited preview and
/// the export share one timeline and filter plan.
public enum Planner {
    public struct Context: Sendable {
        public var asset: MediaAsset
        /// `nil` when the tools are not ready.
        public var toolchain: ToolchainFingerprint?
        /// `nil` when listings could not be read; encoders are then unconfirmed, not assumed absent.
        public var capabilities: CapabilitySet?
        /// Smoke-test results for hardware encoders on this Mac (M7); absent means unchecked.
        public var hardware: [EncoderID: HardwareStatus]
        /// Most FFmpeg inputs one timeline may open (D22; Settings › General).
        public var maximumTimelineInputs: Int

        public init(asset: MediaAsset, toolchain: ToolchainFingerprint?, capabilities: CapabilitySet?,
                    hardware: [EncoderID: HardwareStatus] = [:],
                    maximumTimelineInputs: Int = EditCompiler.defaultMaximumTimelineInputs) {
            self.asset = asset
            self.toolchain = toolchain
            self.capabilities = capabilities
            self.hardware = hardware
            self.maximumTimelineInputs = maximumTimelineInputs
        }
    }

    public enum Outcome: Sendable, Hashable {
        case planned(ConversionPlan)
        case blocked([ValidationIssue])

        /// Every finding of this planning pass (what `validate` returns), so one pass can serve
        /// both the plan and its issues (code review R14).
        public var issues: [ValidationIssue] {
            switch self {
            case .planned(let plan): plan.notes
            case .blocked(let issues): issues
            }
        }
    }

    /// All findings for a draft: blocking errors plus warnings and information.
    /// Shown wherever converting waits for the tools.
    public static let toolsNeededMessage = "FFmpeg and FFprobe are needed to convert videos."

    public static func validate(_ draft: ConversionDraft, in context: Context) -> [ValidationIssue] {
        plan(draft, in: context, planID: "validation").issues
    }

    /// A frozen plan, or every blocking issue. Invalid combinations cannot produce a plan.
    public static func plan(_ draft: ConversionDraft, in context: Context, planID: String) -> Outcome {
        analyze(draft, in: context, planID: planID).outcome
    }

    /// One planning pass and the compiled edits it used, compiled once (code review H20). The
    /// edits are the preview's too: they are compiled even when the plan copies the video or
    /// is blocked, whenever a video stream is selected.
    public static func analyze(_ draft: ConversionDraft, in context: Context,
                               planID: String) -> (outcome: Outcome, edits: EditCompiler.Outcome?) {
        let edits = compileEdits(draft.settings, asset: context.asset, maximumTimelineInputs: context.maximumTimelineInputs)
        return (build(draft, in: context, planID: planID, edits: edits), edits)
    }

    // MARK: Shared with preview (code review R11)

    /// What the edits are compiled against: the same semantic inputs for export and preview.
    /// Calling the same compiler is not parity if callers assemble different inputs, so both
    /// go through here.
    public struct EditInputs: Sendable, Hashable {
        public var video: VideoProperties
        public var videoStreamIndex: Int
        public var sourceDuration: MediaTime?
        public var alignment: EditCompiler.Alignment
        public var sourceAudio: EditCompiler.SourceAudio?
        /// Attachment streams (fonts) burned-in subtitles may use.
        public var fontAttachments: [Int]
        /// The same admission limit for preview and export (D22).
        public var maximumTimelineInputs: Int
    }

    /// `nil` without a usable video stream. For a stream copy (no encoder profile) the
    /// alignment is the preview's explicit even-size choice; export plans copies without edits.
    public static func editInputs(_ settings: ConversionDraft.Settings, asset: MediaAsset,
                                  maximumTimelineInputs: Int = EditCompiler.defaultMaximumTimelineInputs) -> EditInputs? {
        guard let (stream, video) = settings.selectedVideo(in: asset) else { return nil }
        let alignment = ProfileRegistry.videoEncoders[settings.video.encoder].map {
            EditCompiler.Alignment(width: $0.widthAlignment, height: $0.heightAlignment, codecName: $0.codec.displayName)
        } ?? EditCompiler.Alignment(width: 2, height: 2, codecName: "this codec")
        let sourceAudio = settings.selectedAudio(in: asset).map { EditCompiler.SourceAudio(streamIndex: $0.index, properties: $0.audio) }
        return EditInputs(video: video, videoStreamIndex: stream.index, sourceDuration: asset.duration, alignment: alignment,
                          sourceAudio: sourceAudio, fontAttachments: asset.streams.filter { $0.kind == .attachment }.map(\.index),
                          maximumTimelineInputs: maximumTimelineInputs)
    }

    /// The draft's timeline and filters exactly as export compiles them.
    public static func compileEdits(_ settings: ConversionDraft.Settings, asset: MediaAsset,
                                    maximumTimelineInputs: Int = EditCompiler.defaultMaximumTimelineInputs) -> EditCompiler.Outcome? {
        editInputs(settings, asset: asset, maximumTimelineInputs: maximumTimelineInputs).map { compileEdits(settings.edits, $0) }
    }

    static func compileEdits(_ edits: EditRecipe, _ inputs: EditInputs) -> EditCompiler.Outcome {
        EditCompiler.compile(edits, video: inputs.video, sourceDuration: inputs.sourceDuration, alignment: inputs.alignment,
                             audio: inputs.sourceAudio, fontAttachments: inputs.fontAttachments,
                             maximumTimelineInputs: inputs.maximumTimelineInputs)
    }

    /// The output channel count export plans for the draft's audio, or `nil` without audio: the
    /// chosen Original / Stereo / Mono applied to the replacement audio or the selected track
    /// (a copied track keeps its own). Preview samples use the same count.
    public static func plannedChannels(_ settings: ConversionDraft.Settings, asset: MediaAsset) -> Int? {
        if let replacement = settings.edits.replacementAudio { return outputChannels(settings, source: replacement.channels) }
        guard let stream = settings.selectedAudio(in: asset) else { return nil }
        return outputChannels(settings, source: stream.audio?.channels)
    }

    /// Output channels for audio with `source` channels under the draft's encoder and choice.
    static func outputChannels(_ settings: ConversionDraft.Settings, source: Int?) -> Int {
        if settings.audioEncoding.encoder == .copy { return source ?? 2 }
        let maximum = ProfileRegistry.audioEncoders[settings.audioEncoding.encoder]?.maximumChannels ?? 2
        return settings.audioEncoding.channels.count(source: source, maximum: maximum)
    }

    // MARK: Building

    /// `edits` is `compileEdits` of the draft's settings for the context's asset and input limit.
    static func build(_ draft: ConversionDraft, in context: Context, planID: String, edits: EditCompiler.Outcome?) -> Outcome {
        let asset = context.asset
        let settings = draft.settings
        var issues: [ValidationIssue] = []

        // Asset-level findings carry over; the selected-stream checks below decide what blocks.
        issues += asset.notes.filter { [.durationUnknown, .bitmapSubtitlesPresent, .attachedPictureIgnored, .interlacedSource, .frameRateUnverified].contains($0.code) }
        if asset.videoStreams.isEmpty { issues += asset.notes.filter { $0.code == .noVideoStream } }

        guard draft.sourceAssetID == asset.id else {
            issues.block(.sourceChanged, "source", "The draft belongs to a different file.", "Inspect the file again.")
            return .blocked(issues.blocking)
        }
        let toolchain = context.toolchain
        if toolchain == nil {
            issues.block(.toolsUnavailable, "tools", toolsNeededMessage, "Install FFmpeg or choose Locate Tools.")
        }
        // Stream copy (M7) is not an encoder profile: it keeps the source stream as it is.
        let copiesAudio = settings.audioEncoding.encoder == .copy
        let audioProfile = ProfileRegistry.audioEncoders[settings.audioEncoding.encoder]
        guard let container = ProfileRegistry.containers[settings.container],
              settings.video.encoder == .copy || ProfileRegistry.videoEncoders[settings.video.encoder] != nil,
              copiesAudio || audioProfile != nil else {
            issues.block(.profileUnknown, "output.format", "These format settings are not available in this version.", "Choose a preset.")
            return .blocked(issues.blocking)
        }
        // Audio-only formats (D36) leave the picture out: the video settings don't apply.
        let audioOnly = container.audioOnly
        let copiesVideo = !audioOnly && settings.video.encoder == .copy
        let videoProfile = audioOnly ? nil : ProfileRegistry.videoEncoders[settings.video.encoder]
        if let videoProfile {
            // Curated combinations only (section 5.2): invalid ones can never reach execution.
            if !container.videoEncoders.contains(videoProfile.encoder) {
                issues.block(.combinationUnsupported, "output.video.encoder",
                             "\(container.displayName) files can't hold \(videoProfile.displayName) video.", "Choose another video codec or format.")
            }
            if !videoProfile.supports(settings.video.rateControl) {
                issues.block(.rateControlInvalid, "output.video.quality",
                             "This quality setting isn't available for \(videoProfile.displayName).", "Choose a quality within the allowed range.")
            }
            if !videoProfile.speeds.contains(where: { $0.value == settings.video.speed }) {
                issues.block(.rateControlInvalid, "output.video.speed",
                             "This speed setting isn't available for \(videoProfile.displayName).", "Choose another speed.")
            }
            checkHardware(videoProfile, status: context.hardware[videoProfile.encoder], issues: &issues)
        }

        checkCapabilities(context.capabilities, encoder: videoProfile?.encoder, muxer: container.muxer, issues: &issues)

        // Video stream
        guard let (stream, video) = settings.selectedVideo(in: asset) else {
            if !asset.videoStreams.isEmpty {
                issues.block(.videoStreamInvalid, "source.video", "Choose a video track to convert.")
            }
            return .blocked(issues.blocking)
        }
        let videoIndex = stream.index
        let field = "source.streams[\(videoIndex)]"
        if !audioOnly {
            HDRPolicy.check(stream, video, settings: settings, container: container, profile: videoProfile, issues: &issues)
        }
        if !audioOnly, video.hasAlpha {
            issues.block(.alphaUnsupported, field, "This video has transparency, which this version cannot preserve.",
                         "Choose a version of the video without transparency.")
        }
        if !audioOnly, case .unsupported(let description) = video.orientation {
            issues.block(.orientationUnsupported, field, description, "Choose a version of the video saved without that transform.")
        }

        // Timeline and geometry (section 6.3), shared with preview through EditCompiler.
        var compiled: CompiledEdits?
        if videoProfile != nil || audioOnly, let edits {
            switch edits {
            case .compiled(let compiledEdits, let notes):
                compiled = compiledEdits
                issues += notes
            case .blocked(let blocking):
                issues += blocking
            }
            if audioOnly {
                if settings.edits.changesPicture {
                    issues.block(.combinationUnsupported, "edits",
                                 "\(container.displayName) files hold only sound, so picture edits (crop, rotation, size, frame rate, filters, subtitles, captions, images, and blurs) can't be made.",
                                 "Remove the picture edits, or choose a video format.")
                }
            } else if video.sampleAspectRatio != .one {
                issues.note(.squarePixelsApplied, "output.video.size",
                            "The video uses non-square pixels; it will be converted to square pixels with the same shape.")
            }
            if !audioOnly, case .rotatedClockwise(let degrees) = video.orientation {
                issues.note(.orientationApplied, "output.video.orientation", "The picture will be turned \(degrees)° so it displays upright everywhere.")
            }
        } else {
            // Copy: no filters, timing changes, or pixel conversion of any kind (section 5.4). A soft
            // subtitle track is a stream choice, not an edit, so it may accompany a copy.
            var picture = settings.edits
            if picture.subtitles?.mode == .softTrack { picture.subtitles = nil }
            if !picture.isEmpty {
                issues.block(.copyUnsupported, "output.video.encoder",
                             "Keeping the original video can't be combined with trimming, cropping, resizing, rotating, flipping, a frame rate change, converting HDR to SDR, or other edits.",
                             "Remove the edits, or choose a video codec to convert the video.")
            }
            if !StreamCopy.canCopyVideo(stream.codecName, into: container.id) {
                issues.block(.copyUnsupported, "output.video.encoder",
                             "\(container.displayName) files can't hold this video's \(stream.codecDisplayName) stream as it is.",
                             "Choose another format, or a video codec to convert the video.")
            }
            if video.pixelFormat == nil {
                issues.block(.copyUnsupported, "output.video.encoder", "The video's pixel format is unknown, so a copy can't be checked.",
                             "Choose a video codec to convert the video.")
            }
            compiled = CompiledEdits(trim: nil, filters: [], clearsDisplayMatrix: false, referenceWidth: video.width,
                                     referenceHeight: video.height, width: video.width, height: video.height, duration: asset.duration)
        }

        // Audio stream
        let (plannedAudio, expectedAudio) = planAudio(settings, asset: asset, container: container, audioProfile: audioProfile,
                                                      timeline: compiled?.timeline, capabilities: context.capabilities, issues: &issues)
        if audioOnly, plannedAudio == nil, !issues.contains(.audioStreamInvalid) {
            issues.block(.audioStreamInvalid, "source.audio", "\(container.displayName) files hold only sound, and this conversion has none.",
                         "Choose an audio track, keep the sound under speed and reverse changes, or choose a video format.")
        }
        if let capabilities = context.capabilities, let compiled {
            // The subtitles filter (libass) has its own explanation above.
            for filter in compiled.requiredFilters.sorted() where filter != "subtitles" && !capabilities.listsFilter(filter) {
                issues.block(.filterUnavailable, "edits", "This FFmpeg installation does not include the \(filter) filter these edits need.",
                             "Remove that edit, or install an FFmpeg build that includes it.")
            }
        }

        // Target size (M7): a two-pass bitrate budget from the known edited duration.
        var budget: SizeBudget?
        if case .targetSize(let bytes) = settings.video.rateControl, let videoProfile, videoProfile.supportsTwoPass, let compiled {
            let audioBits: Int? = switch plannedAudio {
            case nil: 0
            case let audio? where audio.isCopy: nil
            case let audio?: audio.bitrate
            }
            switch TargetSizeBudget.budget(targetBytes: bytes, duration: compiled.knownDuration(sourceDuration: asset.duration), audioBitsPerSecond: audioBits,
                                           videoRange: videoProfile.bitrateRange, reserve: videoProfile.targetSizeReserve) {
            case .success(let planned):
                budget = planned
                issues.note(.twoPassPlanned, "output.video.quality",
                            "Two passes at about \(planned.videoBitsPerSecond / 1000) kb/s video aim for \(TargetSizeBudget.describe(bytes)); the result is checked, and a larger file is never saved without asking.")
            case .failure(.durationUnknown):
                issues.block(.targetSizeInvalid, "output.video.quality", "Target size needs the video's length, which is unknown.",
                             "Choose Quality or Average bitrate instead.")
            case .failure(.audioNotBudgetable):
                issues.block(.targetSizeInvalid, "output.video.quality", "Target size can't be planned with uncompressed, lossless, or kept audio.",
                             "Choose AAC or Opus audio, or no audio.")
            case .failure(.tooSmall(let minimum)):
                issues.block(.targetSizeInvalid, "output.video.quality",
                             "\(TargetSizeBudget.describe(bytes)) is too small for this video's length. The smallest practical size is about \(TargetSizeBudget.describe(minimum)).",
                             "Choose a larger size, trim the video, or lower the audio bitrate.")
            case .failure(.tooLarge(let maximum)):
                issues.block(.targetSizeInvalid, "output.video.quality",
                             "\(TargetSizeBudget.describe(bytes)) is more than this video needs (at most about \(TargetSizeBudget.describe(maximum))).",
                             "Choose a smaller size, or use Quality.")
            }
        }

        let plannedSubtitle = planSubtitles(settings.edits, asset: asset, container: container, capabilities: context.capabilities, issues: &issues)

        // Omitted streams are listed, never dropped silently (section 3, "Delivery boundaries").
        let sourceAudioKept: [Int] = if case .replacement? = compiled?.timeline?.audio { [] } else { plannedAudio.map { [$0.streamIndex] } ?? [] }
        var subtitleKept: [Int] = []
        if case .embedded(let index, _)? = settings.edits.subtitles?.source { subtitleKept = [index] }
        let kept = Set([videoIndex] + sourceAudioKept + subtitleKept)
        let omitted = asset.streams.filter { !kept.contains($0.index) }.map { stream in
            OmittedStream(index: stream.index, kind: stream.kind, reason: omissionReason(stream))
        }
        if !omitted.isEmpty {
            issues.note(.streamsOmitted, "output.streams", "\(omitted.count) other track\(omitted.count == 1 ? "" : "s") will be left out: "
                        + omitted.map { "track \($0.index) (\($0.reason))" }.joined(separator: ", ") + ".")
        }

        // Output name
        let fileName = OutputNaming.normalizedFileName(settings.outputFileName, fileExtension: container.fileExtension)
        switch fileName {
        case .invalid(let reason):
            issues.block(.outputNameInvalid, "output.fileName", reason, "Choose a different file name.")
        case .adjusted(let name):
            issues.note(.outputExtensionAdjusted, "output.fileName", "The file will be saved as “\(name)” to match the \(container.displayName) format.")
        case .valid:
            break
        }
        if !settings.outputDirectory.hasPrefix("/") {
            issues.block(.outputNameInvalid, "output.directory", "Choose a destination folder.")
        }

        // GIF delays are whole hundredths of a second, and players (FFmpeg's included) treat a
        // delay under 0.02 s as 0.1 s: faster animations would play slowly (D35).
        if videoProfile?.family == .gif, let rate = outputFrameRate(settings.edits, video), Rational(50, 1)! < rate {
            issues.block(.frameRateInvalid, "edits.frameRate", "GIF animations can't play faster than 50 frames per second.",
                         "Choose a frame rate of 50 fps or less in Edits.")
        }
        if let videoProfile, !issues.contains(.rateControlInvalid), !issues.contains(.targetSizeInvalid),
           videoProfile.arguments(rateControl: settings.video.rateControl, speed: settings.video.speed, container: container.id, budget: budget) == nil {
            issues.block(.rateControlInvalid, "output.video", "These video settings are not supported by \(videoProfile.displayName).")
        }
        guard !issues.hasBlockingIssue, let toolchain, let outputFileName = fileName.name, let compiled else {
            return .blocked(issues.blocking)
        }
        let (width, height) = (compiled.width, compiled.height)
        // GIF (D35): the quality number is the palette's color count.
        let palette: [VideoFilter] = if videoProfile?.family == .gif, case .quality(let colors) = settings.video.rateControl {
            [.palette(colors: Int(colors))]
        } else { [] }
        let videoCodec = videoProfile?.codec ?? CodecID(rawValue: stream.codecName ?? "unknown")
        // HDR stays HDR unless it is tone-mapped; a copy also keeps Dolby Vision on an SDR picture (D51).
        let hdr: PlannedHDR? = (video.isHDR && !settings.edits.toneMapHDR) || (copiesVideo && video.dolbyVision != nil)
            ? PlannedHDR(transfer: video.colorTransfer ?? (copiesVideo ? nil : video.dynamicRange == .hdrHLG ? "arib-std-b67" : "smpte2084"),
                         dolbyVisionProfile: video.dolbyVision?.profile) : nil
        let pixelFormat = (hdr == nil ? nil : videoProfile?.hdrPixelFormat) ?? videoProfile?.pixelFormat ?? video.pixelFormat ?? ""
        // What FFprobe reads back: GIF decodes to RGB (D35), and p010 is an input layout of 10-bit 4:2:0.
        let probedFormat = videoCodec == .gif ? "bgra" : pixelFormat == "p010le" ? "yuv420p10le" : pixelFormat
        let plan = ConversionPlan(
            id: planID,
            draftRevision: draft.revision,
            sourceAssetID: asset.id,
            source: asset.source,
            toolchain: toolchain,
            presetID: settings.matchesPreset ? settings.presetID : nil,
            container: container,
            video: audioOnly ? nil : PlannedVideo(
                streamIndex: videoIndex, encoder: videoProfile?.encoder ?? .copy, codec: videoCodec,
                rateControl: copiesVideo ? .copy : settings.video.rateControl, speed: settings.video.speed, pixelFormat: pixelFormat,
                filters: compiled.filters + palette, clearsDisplayMatrix: compiled.clearsDisplayMatrix, width: width, height: height,
                budget: budget, colorRange: compiled.colorRange, hdr: hdr
            ),
            audio: plannedAudio,
            omitted: omitted,
            edits: settings.edits,
            trim: compiled.trim,
            timeline: compiled.timeline,
            subtitle: plannedSubtitle,
            outputDirectory: settings.outputDirectory,
            outputFileName: outputFileName,
            title: settings.title.flatMap { $0.trimmingSpaces().isEmpty ? nil : $0.trimmingSpaces() },
            creationTime: asset.container.creationTime,
            expected: ExpectedOutput(
                container: container.id,
                probeFormatName: container.probeFormatName,
                video: audioOnly ? nil : ExpectedOutput.Video(codec: videoCodec, width: width, height: height, pixelFormat: probedFormat,
                                            copiedGeometry: copiesVideo ? ExpectedOutput.CopiedGeometry(sampleAspectRatio: video.sampleAspectRatio,
                                                                                                        orientation: video.orientation) : nil,
                                            colorRange: compiled.colorRange, hdr: hdr),
                audio: expectedAudio,
                duration: compiled.knownDuration(sourceDuration: asset.duration),
                durationTolerance: durationTolerance(frameRate: outputFrameRate(settings.edits, video),
                                                     segments: compiled.timeline?.readInputs ?? 1),
                sizeLimitBytes: budget?.targetBytes,
                subtitle: plannedSubtitle?.codec
            ),
            notes: issues
        )
        return .planned(plan)
    }

    /// A hardware encoder is offered only after its smoke test passed on this Mac (section 8.2).
    static func checkHardware(_ profile: VideoEncoderProfile, status: HardwareStatus?, issues: inout [ValidationIssue]) {
        guard profile.isHardware else { return }
        let software = profile.softwareEquivalent.flatMap { ProfileRegistry.videoEncoders[$0]?.displayName } ?? "a software encoder"
        switch status ?? .unchecked {
        case .usable:
            break
        case .unchecked:
            issues.block(.hardwareUnchecked, "output.video.encoder", "Checking whether this \(PlatformText.computer) can use \(profile.displayName)…",
                         "Wait a moment, or choose \(software).")
        case .unusable(let reason):
            issues.block(.hardwareUnusable, "output.video.encoder",
                         "This FFmpeg lists \(profile.displayName), but it can't encode on this \(PlatformText.computer): \(reason)", "Choose \(software) instead.")
        }
    }

    // MARK: Stages

    /// Audio stage (sections 5.4, 6.3): which audio the output carries — none, the selected
    /// track (encoded or copied), or the replacement — and what verification expects of it.
    /// Appends its findings to `issues`; pure, like the rest of planning.
    static func planAudio(_ settings: ConversionDraft.Settings, asset: MediaAsset, container: ContainerProfile,
                          audioProfile: AudioEncoderProfile?, timeline: TimelinePlan?, capabilities: CapabilitySet?,
                          issues: inout [ValidationIssue]) -> (planned: PlannedAudio?, expected: ExpectedOutput.Audio?) {
        let copiesAudio = settings.audioEncoding.encoder == .copy
        var plannedAudio: PlannedAudio?
        var expectedAudio: ExpectedOutput.Audio?
        // The timeline decides what audio exists (M8): left out, the source, or a replacement.
        let timelineAudio = timeline?.audio
        if timeline != nil, copiesAudio, !container.audioEncoders.isEmpty {
            issues.block(.copyUnsupported, "output.audio.encoder", "Audio can be kept as it is only without segments, speed, reverse, fades, replacement audio, captions, images, blurs, or loudness changes.",
                         "Choose an audio codec to convert the audio.")
        }
        // A format without sound (GIF) leaves the audio out, and says so.
        let silentFormat = container.audioEncoders.isEmpty
        if silentFormat, settings.audio != .none || settings.edits.replacementAudio != nil {
            issues.note(.audioLeftOut, "output.audio", "\(container.displayName) files have no sound, so the audio is left out.")
        }
        let audioSelection: AudioChoice = if silentFormat {
            .none
        } else {
            switch timelineAudio {
            case .none?: .none
            case .replacement?: .none // Planned below from the replacement file.
            default: settings.audio
            }
        }
        func plan(_ streamIndex: Int, _ encoder: EncoderID, _ codec: CodecID, bitrate: Int?, channels: Int) {
            plannedAudio = PlannedAudio(streamIndex: streamIndex, encoder: encoder, codec: codec, bitrate: bitrate, channels: channels)
            expectedAudio = ExpectedOutput.Audio(codec: codec, channels: channels)
        }
        // The replacement and the selected track are encoded alike: the container must hold the
        // encoder, and the encoder must accept the bitrate and channel count.
        func checkContainer(_ profile: AudioEncoderProfile) {
            if !container.audioEncoders.contains(profile.encoder) {
                issues.block(.combinationUnsupported, "output.audio.encoder",
                             "\(container.displayName) files can't hold \(profile.displayName) audio.", "Choose another audio codec or format.")
            }
        }
        func encode(_ streamIndex: Int, with profile: AudioEncoderProfile, channels: Int) {
            if profile.arguments(bitrate: settings.audioEncoding.bitrate, channels: channels) == nil {
                issues.block(.audioStreamUnsupported, "output.audio", "The audio settings are not supported by \(profile.displayName).",
                             "Choose another audio bitrate.")
            }
            plan(streamIndex, profile.encoder, profile.codec, bitrate: settings.audioEncoding.bitrate, channels: channels)
        }
        if case .replacement(let replacement)? = timelineAudio, let audioProfile, !silentFormat {
            checkContainer(audioProfile)
            encode(replacement.streamIndex, with: audioProfile, channels: outputChannels(settings, source: settings.edits.replacementAudio?.channels))
        }
        let selected = settings.selectedAudio(in: asset)
        switch audioSelection {
        case .none:
            break
        case .stream:
            if copiesAudio, let audioStream = selected {
                // Audio is copied only when unchanged and allowed in the container (section 5.4).
                if !StreamCopy.canCopyAudio(audioStream.codecName, into: container.id) {
                    issues.block(.copyUnsupported, "output.audio.encoder",
                                 "\(container.displayName) files can't hold this audio's \(audioStream.codecDisplayName) stream as it is.",
                                 "Choose an audio codec to convert the audio.")
                }
                if settings.edits.trim != nil {
                    issues.block(.copyUnsupported, "output.audio.encoder", "Audio can be kept as it is only when the video isn't trimmed.",
                                 "Choose an audio codec to convert the audio, or remove the trim.")
                }
                plan(audioStream.index, .copy, CodecID(rawValue: audioStream.codecName ?? "unknown"), bitrate: nil,
                     channels: outputChannels(settings, source: audioStream.audio?.channels))
            } else if let audioProfile, let audioStream = selected {
                checkContainer(audioProfile)
                let sourceChannels = audioStream.audio?.channels
                let channels = outputChannels(settings, source: sourceChannels)
                // An automatic mix-down is worth a warning; a chosen Mono or Stereo is not.
                if settings.audioEncoding.channels == .original, let sourceChannels, sourceChannels > channels {
                    issues.note(.audioDownmixed, "output.audio",
                                "The audio has \(sourceChannels) channels and will be mixed down to \(channels == 1 ? "mono" : "stereo").",
                                severity: .warning)
                }
                encode(audioStream.index, with: audioProfile, channels: channels)
            } else {
                issues.block(.audioStreamInvalid, "source.audio", "The selected audio track does not exist in this file.", "Choose another audio track or None.")
            }
        }
        if plannedAudio != nil, let audioProfile, !copiesAudio {
            checkCapabilities(capabilities, encoder: audioProfile.encoder, muxer: nil, issues: &issues)
        }
        return (plannedAudio, expectedAudio)
    }

    /// Subtitle stage (M9): explicit choice only; soft tracks need unchanged timing and a format
    /// that holds them; burn-in, which is part of the timeline, needs libass.
    static func planSubtitles(_ edits: EditRecipe, asset: MediaAsset, container: ContainerProfile, capabilities: CapabilitySet?,
                              issues: inout [ValidationIssue]) -> PlannedSubtitle? {
        guard let choice = edits.subtitles else { return nil }
        let field = "edits.subtitles"
        if case .embedded(let index, _) = choice.source {
            guard let stream = asset.stream(at: index), stream.kind == .subtitle else {
                issues.block(.subtitleInvalid, field, "The selected subtitle track does not exist in this file.", "Choose another subtitle track or None.")
                return nil
            }
            guard stream.subtitle?.isBitmap != true else {
                issues.block(.subtitleInvalid, field, "Picture-based subtitles can't be converted or burned in by this version.",
                             "Choose a text subtitle track or file, or None.")
                return nil
            }
        }
        guard SubtitleChoice.textCodecs.contains(choice.source.codecName) else {
            issues.block(.subtitleInvalid, field, "These subtitles (\(choice.source.codecName)) are not a supported text format.",
                         "Choose SRT, ASS, or WebVTT subtitles.")
            return nil
        }
        if choice.mode == .burnIn {
            if let capabilities, !capabilities.listsFilter("subtitles") {
                issues.block(.libassMissing, field,
                             "Burning in subtitles needs FFmpeg's subtitles filter (libass), which this installation lacks. Subtitle tracks and every other feature still work.",
                             SubtitleChoice.defaultMode(for: container.id) == .softTrack
                                 ? "Choose Subtitle Track instead, or install an FFmpeg build with libass."
                                 : "\(container.displayName) files can't hold a subtitle track. Install an FFmpeg build with libass, or choose another format or None.")
            }
            return nil
        }
        if edits.changesTiming {
            issues.block(.softSubtitlesNeedUnchangedTiming, field,
                         "A subtitle track can be added only when the video's timing is unchanged (no trim, segments, speed, reverse, or replacement audio).",
                         "Choose Burn In, or remove the timing edits.")
        }
        guard let codec = SubtitleChoice.softTrackCodec(for: container.id, from: choice.source.codecName) else {
            if !container.audioOnly { // Audio-only formats already refuse every picture edit.
                issues.block(.subtitleInvalid, field, "\(container.displayName) files can't hold a subtitle track.", "Choose Burn In, or another format.")
            }
            return nil
        }
        let encoder = codec.subtitleEncoderName
        if let capabilities, !capabilities.listsEncoder(encoder) {
            issues.block(.encoderUnavailable, field, "This FFmpeg installation can't write \(encoder) subtitles.",
                         "Choose Burn In, or another format.")
        }
        if codec.rawValue == "webvtt" {
            // M9 finding: FFmpeg 9 escapes "{" and "\" in its internal subtitle text and its
            // WebVTT writer leaves the escapes in (MP4 and MKV tracks are exact).
            issues.note(.subtitleStylingLost, field, "In WebM subtitle tracks, curly braces and backslashes in the text appear with extra marks (an FFmpeg limitation). Other text is kept exactly.",
                        severity: .warning)
        }
        if SubtitleChoice.losesStyling(from: choice.source.codecName, to: codec) {
            issues.note(.subtitleStylingLost, field, "\(container.displayName) subtitle tracks are plain text: the ASS styling (fonts, colors, positions) is lost.",
                        severity: .warning)
        }
        return PlannedSubtitle(source: choice.source, codec: codec)
    }

    static func checkCapabilities(_ capabilities: CapabilitySet?, encoder: EncoderID?, muxer: String?, issues: inout [ValidationIssue]) {
        guard let capabilities else {
            if !issues.contains(.capabilitiesUnconfirmed) {
                issues.note(.capabilitiesUnconfirmed, "tools",
                            "Trimcode could not read which components this FFmpeg includes. The conversion will show whether it works.",
                            severity: .warning)
            }
            return
        }
        if let encoder, !capabilities.listsEncoder(encoder.rawValue) {
            issues.block(.encoderUnavailable, "output.encoder", "This FFmpeg installation does not include the \(encoder.rawValue) encoder.",
                         encoder == .libvorbis
                                    ? "Choose Opus audio instead, or install an FFmpeg build that includes libvorbis."
                                    : "Choose another preset, or install an FFmpeg build that includes it.")
        }
        if let muxer, !capabilities.listsMuxer(muxer) {
            issues.block(.muxerUnavailable, "output.container", "This FFmpeg installation cannot write \(muxer) files.",
                         "Choose another format, or install an FFmpeg build that supports it.")
        }
    }

    static func outputFrameRate(_ edits: EditRecipe, _ video: VideoProperties) -> Rational? {
        if case .constant(let rate) = edits.frameRate { return rate }
        return video.frameTiming.nominalRate
    }

    /// max(2 frame durations, 100 ms) — the starting ceiling from specification section 9.1 —
    /// plus one frame for each additional joined segment (M8: each boundary may round by a frame).
    static func durationTolerance(frameRate: Rational?, segments: Int = 1) -> MediaTime {
        let floor = MediaTime.tenthOfASecond
        guard let rate = frameRate, rate.isPositive, rate.numerator <= Int64(Int32.max),
              let frames = MediaTime(value: Int64(1 + max(segments, 1)) * rate.denominator, timescale: rate.numerator) else { return floor }
        return max(frames, floor)
    }

    static func omissionReason(_ stream: MediaStream) -> String {
        if stream.isAttachedPicture { return "cover artwork" }
        switch stream.kind {
        case .video: return "additional video"
        case .audio: return "additional audio" + (stream.language.map { ", \($0)" } ?? "")
        case .subtitle: return stream.subtitle?.isBitmap == true ? "picture-based subtitles" : "subtitles"
        case .data: return "data"
        case .attachment: return "attachment"
        case .unknown: return "unrecognized"
        }
    }
}
