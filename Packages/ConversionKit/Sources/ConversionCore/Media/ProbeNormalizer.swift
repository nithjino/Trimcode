public enum ProbeNormalizationError: Error, Sendable, Hashable {
    /// FFprobe returned neither a format nor streams: not a media file it can read.
    case notMedia
    /// A container was recognized but holds no streams.
    case noStreams
}

/// Normalizes FFprobe transport DTOs into a `MediaAsset` (specification section 6.1).
///
/// Unknown stays unknown: `N/A`, `0/0`, zero or malformed values become `nil`; nothing is coerced
/// to zero. Unsupported characteristics are recorded as notes on the asset; the planner turns them
/// into blocking issues when the affected stream is selected.
public enum ProbeNormalizer {
    public static func normalize(_ document: ProbeDocument, id: String, source: SourceIdentity) throws(ProbeNormalizationError) -> MediaAsset {
        guard document.format != nil || !document.streams.isEmpty else { throw .notMedia }
        guard !document.streams.isEmpty else { throw .noStreams }

        let format = document.format
        let container = MediaAsset.Container(
            formatNames: format?.formatName?.split(separator: ",").map(String.init) ?? [],
            duration: positive(MediaTime.parse(format?.duration)),
            startTime: MediaTime.parse(format?.startTime),
            bitRate: positiveInteger(format?.bitRate),
            title: tag(format?.tags ?? [:], "title"),
            creationTime: timestamp(tag(format?.tags ?? [:], "creation_time"))
        )
        let streams = document.streams.compactMap(stream)
        let chapters = document.chapters.map {
            MediaAsset.Chapter(start: MediaTime.parse($0.startTime), end: MediaTime.parse($0.endTime), title: tag($0.tags, "title"))
        }
        var asset = MediaAsset(id: id, source: source, container: container, streams: streams, chapters: chapters, notes: [])
        asset.notes = notes(for: asset)
        return asset
    }

    // MARK: Streams

    static func stream(_ dto: ProbeDocument.Stream) -> MediaStream? {
        guard let index = dto.index, index >= 0 else { return nil }
        let kind = MediaStream.Kind(rawValue: dto.codecType ?? "") ?? .unknown
        let timeBase = Rational.parse(dto.timeBase)
        var duration = positive(MediaTime.parse(dto.duration))
        if duration == nil { duration = positive(tag(dto.tags, "duration").flatMap(MediaTime.parseClock)) }
        let frameCount: Int64? = positiveInteger(dto.frameCount)
        let codec = dto.codecName.flatMap { $0 == "unknown" ? nil : $0 }

        var stream = MediaStream(
            index: index, kind: kind, codecName: codec, profile: dto.profile,
            timeBase: timeBase, startTime: MediaTime.parse(dto.startTime), duration: duration, frameCount: frameCount,
            isDefault: dto.disposition["default"] == 1,
            isAttachedPicture: dto.disposition["attached_pic"] == 1,
            isForced: dto.disposition["forced"] == 1,
            language: tag(dto.tags, "language").flatMap { $0 == "und" ? nil : $0 },
            title: tag(dto.tags, "title")
        )
        stream.bitRate = positiveInteger(dto.bitRate ?? tag(dto.tags, "BPS") ?? tag(dto.tags, "BPS-eng")) as Int64?
        switch kind {
        case .video:
            stream.video = video(dto, duration: duration, frameCount: frameCount)
        case .audio:
            stream.audio = AudioProperties(
                channels: dto.channels.flatMap { $0 > 0 ? $0 : nil },
                channelLayout: dto.channelLayout,
                sampleRate: positiveInteger(dto.sampleRate),
                sampleFormat: dto.sampleFormat
            )
        case .subtitle:
            stream.subtitle = SubtitleProperties(isBitmap: codec.map(SubtitleProperties.bitmapCodecs.contains) ?? false)
        default:
            break
        }
        return stream
    }

    static func video(_ dto: ProbeDocument.Stream, duration: MediaTime?, frameCount: Int64?) -> VideoProperties? {
        guard let width = dto.width, let height = dto.height, width > 0, height > 0 else { return nil }
        let realRate = Rational.parse(dto.realFrameRate)
        let averageRate = Rational.parse(dto.averageFrameRate)
        let transfer = color(dto.colorTransfer)
        let dolbyVision = dto.sideData.first { $0.dolbyVisionProfile != nil }.flatMap { data in
            data.dolbyVisionProfile.map { DolbyVision(profile: $0, compatibilityID: data.dolbyVisionCompatibilityID ?? 0) }
        }
        let dynamicRange: VideoProperties.DynamicRange = switch (transfer, dolbyVision?.baseLayer) {
        case ("smpte2084", _): .hdrPQ
        case ("arib-std-b67", _): .hdrHLG
        // Without a transfer tag, Dolby Vision's own record says what the picture underneath is.
        case (nil, .hdr10): .hdrPQ
        case (nil, .hlg): .hdrHLG
        case (nil, _): .unspecified
        default: .sdr
        }
        let displayMatrix = dto.sideData.first { $0.type == "Display Matrix" || $0.displayMatrix != nil }
        return VideoProperties(
            width: width,
            height: height,
            sampleAspectRatio: Rational.parse(dto.sampleAspectRatio) ?? .one,
            pixelFormat: dto.pixelFormat,
            bitDepth: dto.bitsPerRawSample.flatMap { Int($0) },
            hasAlpha: VideoProperties.alpha(pixelFormat: dto.pixelFormat),
            frameTiming: frameTiming(real: realRate, average: averageRate, duration: duration, frameCount: frameCount),
            orientation: orientation(displayMatrix, legacyRotateTag: tag(dto.tags, "rotate")),
            hasDisplayMatrix: displayMatrix != nil,
            colorPrimaries: color(dto.colorPrimaries),
            colorTransfer: transfer,
            colorSpace: color(dto.colorSpace),
            colorRange: color(dto.colorRange),
            dynamicRange: dynamicRange,
            fieldOrder: dto.fieldOrder.flatMap { $0 == "unknown" ? nil : $0 },
            dolbyVision: dolbyVision
        )
    }

    /// Constant only when the frame count agrees with duration × rate (±1 frame).
    static func frameTiming(real: Rational?, average: Rational?, duration: MediaTime?, frameCount: Int64?) -> VideoProperties.FrameTiming {
        let nominal = average ?? real
        guard let real, let average, real == average else { return .unverified(nominal: nominal) }
        guard let frameCount, let duration, let expected = duration.multiplied(by: real) else {
            return .unverified(nominal: nominal)
        }
        let expectedFrames = (Int128(expected.value) + Int128(expected.timescale) / 2) / Int128(expected.timescale)
        return abs(expectedFrames - Int128(frameCount)) <= 1 ? .constant(real) : .variable(nominal: nominal)
    }

    /// FFprobe reports display-matrix rotation counter-clockwise; display needs the clockwise
    /// turn `(-rotation) mod 360`. Mirrored matrices (negative determinant) are unsupported.
    static func orientation(_ sideData: ProbeDocument.SideData?, legacyRotateTag: String?) -> VideoProperties.Orientation {
        if let sideData {
            // Int128: FFprobe prints 32-bit matrix entries, but parsed values are not trusted to fit.
            if let matrix = sideData.displayMatrix.flatMap(parseDisplayMatrix),
               Int128(matrix[0]) * Int128(matrix[4]) - Int128(matrix[1]) * Int128(matrix[3]) < 0 {
                return .unsupported(description: "The video is stored mirrored.")
            }
            guard let rotation = sideData.rotation else { return .upright }
            return clockwise(fromCounterClockwise: rotation)
        }
        if let legacy = legacyRotateTag.flatMap({ Double($0) }) {
            return clockwise(fromCounterClockwise: -legacy) // The old `rotate` tag was clockwise.
        }
        return .upright
    }

    static func clockwise(fromCounterClockwise degrees: Double) -> VideoProperties.Orientation {
        let rounded = degrees.rounded()
        // `Int(exactly:)` rejects NaN, infinities, and values outside Int (which `Int(_:)` traps on).
        guard abs(degrees - rounded) < 0.01, let whole = Int(exactly: rounded), whole % 90 == 0 else {
            return .unsupported(description: "The video is rotated by \(degrees)°, which is not a right angle.")
        }
        let normalized = ((-(whole % 360)) % 360 + 360) % 360
        return normalized == 0 ? .upright : .rotatedClockwise(degrees: normalized)
    }

    /// Parses FFprobe's `displaymatrix` text: three rows of `index: a b c`.
    static func parseDisplayMatrix(_ text: String) -> [Int64]? {
        var values: [Int64] = []
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            values += line[line.index(after: colon)...].split(separator: " ").compactMap { Int64($0) }
        }
        return values.count == 9 ? values : nil
    }

    // MARK: Notes

    public static func notes(for asset: MediaAsset) -> [ValidationIssue] {
        var notes: [ValidationIssue] = []
        if asset.videoStreams.isEmpty {
            notes.append(ValidationIssue(.noVideoStream, .error, field: "source.video",
                                         message: "This file has no video to convert.",
                                         recovery: "Choose a video file. Audio-only export is not available in this version."))
        }
        if asset.duration == nil {
            notes.append(ValidationIssue(.durationUnknown, .info, field: "source.duration",
                                         message: "The file does not state its length, so progress will be shown without a percentage.",
                                         recovery: nil))
        }
        for stream in asset.videoStreams {
            let field = "source.streams[\(stream.index)]"
            guard let video = stream.video else {
                notes.append(ValidationIssue(.videoStreamInvalid, .warning, field: field,
                                             message: "Video track \(stream.index) has no readable picture size."))
                continue
            }
            if let name = video.hdrName {
                if video.lacksUsableBaseLayer {
                    notes.append(ValidationIssue(.hdrUnsupported, .warning, field: field,
                                                 message: "Video track \(stream.index) is \(name). It can only be kept as it is: converting it, to HDR or SDR, would give green and purple colors.",
                                                 recovery: "Choose Keep Original in the Video section, or use an HDR10, HLG, or SDR version."))
                } else {
                    notes.append(ValidationIssue(.hdrSource, .info, field: field,
                                                 message: "Video track \(stream.index) is \(name). Choose in the Video section whether to keep HDR or convert to SDR."))
                }
            }
            if video.hasAlpha {
                notes.append(ValidationIssue(.alphaUnsupported, .warning, field: field,
                                             message: "Video track \(stream.index) has transparency, which this version cannot preserve.",
                                             recovery: "Choose a version of the video without transparency."))
            }
            if case .unsupported(let description) = video.orientation {
                notes.append(ValidationIssue(.orientationUnsupported, .warning, field: field,
                                             message: description, recovery: "Choose a version of the video saved without that transform."))
            }
            if video.isInterlaced {
                notes.append(ValidationIssue(.interlacedSource, .info, field: field,
                                             message: "Video track \(stream.index) is interlaced and will be converted as it is."))
            }
            if case .unverified(let nominal) = video.frameTiming, nominal == nil {
                notes.append(ValidationIssue(.frameRateUnverified, .info, field: field,
                                             message: "The frame rate of video track \(stream.index) is not stated. Original frame timing will be kept."))
            }
        }
        if asset.streams.contains(where: { $0.subtitle?.isBitmap == true }) {
            notes.append(ValidationIssue(.bitmapSubtitlesPresent, .info, field: "source.subtitles",
                                         message: "Picture-based subtitles in this file cannot be converted and will be left out."))
        }
        if asset.streams.contains(where: \.isAttachedPicture) {
            notes.append(ValidationIssue(.attachedPictureIgnored, .info, field: "source.artwork",
                                         message: "Cover artwork in this file is not converted."))
        }
        return notes
    }

    // MARK: Value helpers

    static func positive(_ time: MediaTime?) -> MediaTime? {
        guard let time, time.isPositive else { return nil }
        return time
    }

    /// Case-insensitive tag lookup (Matroska tags are upper case).
    /// A tag's value by exact key, else ignoring case; empty values count as missing either way.
    static func tag(_ tags: [String: String], _ key: String) -> String? {
        let value = tags[key] ?? tags.first(where: { $0.key.lowercased() == key.lowercased() })?.value
        return value?.isEmpty == false ? value : nil
    }

    /// An ISO 8601 timestamp such as `2026-12-15T10:04:05.000000Z`, or `nil` for anything else
    /// (the value is passed back to FFmpeg as metadata, so only timestamp characters are kept).
    static func timestamp(_ text: String?) -> String? {
        guard let text, (10...40).contains(text.count), text.first?.isNumber == true,
              text.allSatisfy({ $0.isASCII && ($0.isNumber || "-:.TZ+ ".contains($0)) }) else { return nil }
        return text
    }

    /// A positive whole number from FFprobe text; zero, negative, and unparsable are unknown.
    static func positiveInteger<Number: FixedWidthInteger>(_ text: String?) -> Number? {
        guard let number = text.flatMap({ Number($0) }), number > 0 else { return nil }
        return number
    }

    static func color(_ value: String?) -> String? {
        guard let value, !["unknown", "unspecified", "reserved", ""].contains(value) else { return nil }
        return value
    }
}
