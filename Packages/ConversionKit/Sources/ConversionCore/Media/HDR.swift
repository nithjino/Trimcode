/// Dolby Vision as the container describes it (FFprobe's "DOVI configuration record").
public struct DolbyVision: Sendable, Hashable, Codable {
    public var profile: Int
    /// `dv_bl_signal_compatibility_id`: what a player without Dolby Vision may show instead.
    public var compatibilityID: Int

    public init(profile: Int, compatibilityID: Int) {
        self.profile = profile
        self.compatibilityID = compatibilityID
    }

    /// What the picture is without Dolby Vision's own processing.
    public enum BaseLayer: Sendable, Hashable {
        case hdr10, hlg, sdr
        /// Dolby's private color encoding (IPT-PQ-C2, profile 5) or an unknown one: read as
        /// ordinary video it turns green and purple, whether kept as HDR or tone-mapped.
        case incompatible
    }

    public var baseLayer: BaseLayer {
        switch (profile, compatibilityID) {
        case (7, _): .hdr10 // Always an HDR10 disc layer; older files leave the ID at 0.
        case (_, 1), (_, 6): .hdr10
        case (_, 2): .sdr
        case (_, 4): .hlg
        default: .incompatible
        }
    }

    /// "Dolby Vision 8.1", as profiles are usually written; just the profile for 5 and 7.
    public var name: String {
        "Dolby Vision profile \(profile)" + ([8, 9, 10].contains(profile) ? ".\(compatibilityID)" : "")
    }
}

extension VideoProperties {
    /// The HDR standard for people: "Dolby Vision profile 8.1", "HDR10+", "HDR10", "HLG"; `nil` for SDR.
    public var hdrName: String? {
        if let dolbyVision { return dolbyVision.name }
        return switch dynamicRange {
        case .hdrPQ: hasHDR10Plus == true ? "HDR10+" : "HDR10"
        case .hdrHLG: "HLG"
        case .sdr, .unspecified: nil
        }
    }

    /// Whether the picture decodes to something other than ordinary SDR, HDR10, or HLG.
    public var lacksUsableBaseLayer: Bool { dolbyVision?.baseLayer == .incompatible }

    /// BT.2020 primaries and matrix, or not stated (then BT.2020 is assumed, as HDR10 and HLG require).
    var hasStandardHDRColor: Bool {
        [nil, "bt2020"].contains(colorPrimaries) && [nil, "bt2020nc"].contains(colorSpace)
    }

    var isMissingHDRTags: Bool { colorPrimaries == nil || colorSpace == nil || colorTransfer == nil }

    /// Wide color and 10-bit without a transfer tag: most likely HDR that lost its label.
    var mayBeUntaggedHDR: Bool {
        dynamicRange == .unspecified && dolbyVision == nil && colorPrimaries == "bt2020"
    }
}

/// What happens to an HDR source (decision D51), decided in one place for the planner and the
/// inspector: every standard is either converted as described here or refused with the reason.
public enum HDRPolicy {
    /// The software encoder that keeps HDR in `container`, or `nil` when none can.
    public static func encoder(keepingHDRIn container: ContainerID) -> EncoderID? {
        [.libx265, .libsvtav1, .libvpxVP9].first { ProfileRegistry.containers[container]?.videoEncoders.contains($0) == true }
    }

    /// One sentence on what the current choice does to an HDR (or Dolby Vision) source.
    public static func outcome(_ video: VideoProperties, settings: ConversionDraft.Settings) -> String? {
        guard let name = video.hdrName else { return nil }
        if settings.video.encoder == .copy {
            return "Kept exactly as it is, including all \(name) data."
        }
        if video.lacksUsableBaseLayer {
            return "Can't be converted with correct colors, as HDR or as SDR."
        }
        if video.dolbyVision?.baseLayer == .sdr {
            return "The standard (SDR) picture in this file is converted. The Dolby Vision layer is left out."
        }
        let base = video.dynamicRange == .hdrHLG ? "HLG" : "HDR10"
        if settings.edits.toneMapHDR {
            return "Brightness and colors are remapped to standard range (BT.709), so it looks right on any screen."
        }
        return "Saved as 10-bit \(base)" + (video.hasDynamicMetadata ? ", without the \(video.dynamicMetadataName) scene-by-scene data." : ", with the original brightness and colors.")
    }

    /// Findings for an export: blocks what would come out wrong, and says what is lost.
    static func check(_ stream: MediaStream, _ video: VideoProperties, settings: ConversionDraft.Settings, container: ContainerProfile,
                      profile: VideoEncoderProfile?, issues: inout [ValidationIssue]) {
        let field = "source.streams[\(stream.index)]"
        guard let profile else {
            // Stream copy keeps every kind of HDR; the exception is a disc's second layer.
            if video.dolbyVision?.profile == 7, container.id.tagsHEVCAsHVC1 {
                issues.block(.hdrUnsupported, field,
                             "\(container.displayName) files can't hold Dolby Vision profile 7, which has a second video layer.",
                             "Choose MKV to keep it, or choose HEVC to convert its HDR10 picture.")
            }
            return
        }
        if video.lacksUsableBaseLayer, let dolbyVision = video.dolbyVision {
            issues.block(.hdrUnsupported, field,
                         "This video is \(dolbyVision.name), which stores color in a private Dolby format with no HDR10, HLG, or SDR picture to fall back on. FFmpeg would read it wrong: the result would be green and purple, both as HDR and when converted to SDR.",
                         "Choose Keep Original in MP4, MOV, or MKV to change only the container, or use a version of the video in HDR10, HLG, or SDR.")
            return
        }
        if video.mayBeUntaggedHDR {
            issues.note(.hdrUntagged, field,
                        "This video uses wide color (BT.2020) but doesn't say whether it is HDR. It is converted as SDR; if it is really HDR, it will look gray and washed out.",
                        severity: .warning)
        }
        guard video.isHDR else {
            if let dolbyVision = video.dolbyVision {
                issues.note(.dynamicMetadataDropped, field, "\(dolbyVision.name): the standard (SDR) picture is converted and the Dolby Vision layer is left out.",
                            severity: .warning)
            }
            return
        }
        let base = video.dynamicRange == .hdrHLG ? "HLG" : "HDR10"
        if video.hasStandardHDRColor, video.colorPrimaries == nil || video.colorSpace == nil {
            issues.note(.hdrColorAssumed, field, "This HDR video doesn't say which colors it uses. BT.2020, the \(base) standard, is assumed; if that is wrong, colors will be off.",
                        severity: .warning)
        }

        if settings.edits.toneMapHDR {
            if !video.hasStandardHDRColor {
                issues.block(.hdrUnsupported, field,
                             "This HDR video uses unusual color (\([video.colorPrimaries, video.colorSpace].compactMap { $0 }.joined(separator: ", "))) instead of BT.2020. Converting it to SDR here would give wrong colors.",
                             "Choose Keep HDR with HEVC, AV1, VP9, or ProRes, which leaves the colors as they are.")
            } else if video.hasDynamicMetadata {
                issues.note(.dynamicMetadataDropped, field,
                            "\(video.dynamicMetadataName) adjusts the picture scene by scene. The SDR version is made from the \(base) picture underneath, so some scenes can look brighter or darker than on a \(video.dynamicMetadataName) screen.",
                            severity: .warning)
            }
            return
        }

        if profile.hdrPixelFormat == nil {
            let other = encoder(keepingHDRIn: container.id).flatMap { ProfileRegistry.videoEncoders[$0]?.codec.displayName }
            issues.block(.hdrUnsupported, field,
                         "This video is HDR (\(video.hdrName ?? base)), and \(profile.codec.displayName) can't store it as HDR.",
                         (other.map { "Choose \($0) to keep HDR, or" } ?? "Choose MP4, MOV, MKV, or WebM to keep HDR, or") + " choose Convert to SDR.")
        }
        if video.hasDynamicMetadata {
            issues.note(.dynamicMetadataDropped, field,
                        "The output is \(base), not \(video.dynamicMetadataName): FFmpeg can't re-create the scene-by-scene data reliably, so it is left out. Every \(base) screen still shows the video as HDR. Keep Original keeps all of it.",
                        severity: .warning)
        }
        // Text and images are drawn at SDR levels; on a PQ or HLG scale the same numbers mean
        // the brightest white the screen has.
        // shortcut: blocked instead of converted to HDR white (203 nits), add that conversion if HDR captions are wanted.
        let recovery = "Remove them, or choose Convert to SDR in the Video section."
        if !settings.edits.captions.isEmpty {
            issues.block(.hdrUnsupported, "edits.captions", "Captions can't be drawn on HDR video yet: they would be far too bright.", recovery)
        }
        if !settings.edits.overlays.isEmpty {
            issues.block(.hdrUnsupported, "edits.overlays", "Images can't be placed on HDR video yet: they would be far too bright.", recovery)
        }
        if settings.edits.subtitles?.mode == .burnIn {
            issues.block(.hdrUnsupported, "edits.subtitles", "Subtitles can't be burned into HDR video yet: they would be far too bright.",
                         "Choose Subtitle Track, or choose Convert to SDR in the Video section.")
        }
    }
}

extension VideoProperties {
    /// Scene-by-scene brightness data that only a stream copy keeps.
    var hasDynamicMetadata: Bool { dolbyVision != nil || hasHDR10Plus == true }
    var dynamicMetadataName: String { dolbyVision != nil ? "Dolby Vision" : "HDR10+" }

    /// Whether the first frame is worth reading: PQ may be HDR10+, and 10-bit HEVC or AV1 without
    /// a transfer tag may be Dolby Vision whose container record was lost.
    public var mayCarryFrameMetadata: Bool {
        dynamicRange == .hdrPQ || (dynamicRange == .unspecified && dolbyVision == nil && pixelFormat?.hasSuffix("10le") == true)
    }

    /// Records what `FFmpegArguments.firstFrameSideData` printed.
    public mutating func addFrameMetadata(_ json: String) {
        hasHDR10Plus = json.contains("SMPTE2094-40")
        guard dolbyVision == nil, json.contains("Dolby Vision") else { return }
        // No record says which profile: PQ is the HDR10-compatible one, and an unlabeled picture is profile 5.
        dolbyVision = dynamicRange == .hdrPQ ? DolbyVision(profile: 8, compatibilityID: 1) : DolbyVision(profile: 5, compatibilityID: 0)
    }
}
