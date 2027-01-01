import ConversionCore
import ConversionRuntime
import Foundation

/// Values as both apps show them.
enum Format {
    /// A language code as the person's locale names it (the code itself when it has no name).
    static func language(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    static func duration(_ time: MediaTime) -> String {
        let total = Int(time.seconds.rounded(.down))
        let (hours, minutes, seconds) = (total / 3600, total / 60 % 60, total % 60)
        let fraction = Int(((time.seconds - Double(total)) * 10).rounded(.down))
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
                         : String(format: "%d:%02d.%d", minutes, seconds, fraction)
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// FFprobe lists every name a demuxer handles ("mov,mp4,m4a,…"); prefer the one matching
    /// the file's extension so an .mp4 is not described as MOV.
    static func container(_ asset: MediaAsset) -> String {
        let names = asset.container.formatNames
        let ext = (asset.source.fileName as NSString).pathExtension.lowercased()
        let name = names.first(where: { $0 == ext }) ?? (ext == "mkv" && names.contains("matroska") ? "matroska" : names.first)
        switch name {
        case "matroska": return "Matroska (MKV)"
        case "mov": return "QuickTime (MOV)"
        case let name?: return name.uppercased()
        case nil: return "Unknown"
        }
    }

    /// A source codec's name: `CodecID.displayName`, plus source-only codecs, and plain "PCM"
    /// for every PCM variant (the File Info pane lists the bit depth separately).
    static func codec(_ name: String?) -> String {
        let sourceOnly = ["mpeg4": "MPEG-4", "mpeg2video": "MPEG-2", "mp3": "MP3", "ac3": "AC-3", "eac3": "E-AC-3", "ffv1": "FFV1"]
        guard let name else { return "Unknown codec" }
        if name.hasPrefix("pcm_") { return "PCM" }
        return sourceOnly[name] ?? CodecID(rawValue: name).displayName
    }

    static func channels(_ count: Int?) -> String {
        switch count {
        case 1?: "Mono"
        case 2?: "Stereo"
        case let count?: "\(count) channels"
        case nil: "Unknown channels"
        }
    }

    /// "Original (Stereo)", or "Original (6 → Stereo)" when the encoder mixes the source down.
    static func channelsLabel(_ choice: AudioChannels, source: Int?, maximum: Int) -> String {
        guard choice == .original, let source else { return choice.displayName }
        let output = choice.count(source: source, maximum: maximum)
        return output == source ? "Original (\(channels(source)))" : "Original (\(source) → \(channels(output)))"
    }

    static func audioTrack(_ stream: MediaStream) -> String {
        var parts = ["Track \(stream.index)"]
        if let code = stream.language { parts.append(language(code)) }
        parts.append(channels(stream.audio?.channels))
        return parts.joined(separator: " · ")
    }

    /// The command a plan would run, for reading only.
    static func command(_ plan: ConversionPlan) -> String {
        let staging = plan.outputDirectory + "/.VideoConverter-<attempt>/output." + plan.container.fileExtension
        let arguments = FFmpegArguments.encode(plan, inputPath: plan.source.path, outputPath: staging) ?? []
        return (["ffmpeg"] + arguments).map(JobDiagnostics.quoted).joined(separator: " ")
    }
}

/// Number formatting for File Info, kept free of views so it is easy to check.
enum FileInfo {
    /// "7.9 Mb/s", "320 kb/s", or "Unknown".
    static func bitrate(_ bitsPerSecond: Int64?) -> String {
        guard let bits = bitsPerSecond, bits > 0 else { return "Unknown" }
        if bits >= 1_000_000 { return (Double(bits) / 1_000_000).formatted(.number.precision(.fractionLength(0...1))) + " Mb/s" }
        return "\(Int((Double(bits) / 1000).rounded())) kb/s"
    }

    /// "30 fps", "29.97 fps", "Variable, about 29.97 fps", or "Unknown".
    static func frameRate(_ timing: VideoProperties.FrameTiming) -> String {
        func fps(_ rate: Rational) -> String { rate.doubleValue.formatted(.number.precision(.fractionLength(0...3))) + " fps" }
        switch timing {
        case .constant(let rate): return fps(rate)
        case .variable(let nominal?): return "Variable, about \(fps(nominal))"
        case .variable(nil): return "Variable"
        case .unverified(let nominal?): return fps(nominal)
        case .unverified(nil): return "Unknown"
        }
    }

    /// "48 kHz", "44.1 kHz".
    static func sampleRate(_ hertz: Int) -> String {
        (Double(hertz) / 1000).formatted(.number.precision(.fractionLength(0...1))) + " kHz"
    }
}

extension FileInfo {
    struct Row: Identifiable {
        var label: String
        var value: String
        var id: String

        init(_ label: String, _ value: String, id: String? = nil) {
            (self.label, self.value, self.id) = (label, value, id ?? "fileInfo" + label.filter(\.isLetter))
        }
    }

    struct Section: Identifiable {
        var title: String
        /// Empty only for a file without audio.
        var rows: [Row]
        var id: String { title }
    }

    /// What FFprobe reported about a source: container, every stream, and bitrates where known (D21).
    static func sections(_ asset: MediaAsset) -> [Section] {
        var file = [Row("Name", asset.source.fileName), Row("Format", Format.container(asset)), Row("Size", Format.bytes(asset.source.size)),
                    Row("Length", asset.duration.map(Format.duration) ?? "Unknown"), Row("Bitrate", bitrate(asset.container.bitRate))]
        if !asset.chapters.isEmpty { file.append(Row("Chapters", "\(asset.chapters.count)")) }
        let videos = asset.videoStreams, audios = asset.audioStreams, subtitles = asset.subtitleStreams
        var sections = [Section(title: "File", rows: file)]
        sections += videos.map { Section(title: videos.count > 1 ? "Video Track \($0.index)" : "Video", rows: videoRows($0)) }
        if audios.isEmpty { sections.append(Section(title: "Audio", rows: [])) }
        sections += audios.map { stream in
            Section(title: audios.count > 1 ? "Audio Track \(stream.index)" : "Audio", rows: audioRows(stream, isOnly: audios.count == 1))
        }
        if !subtitles.isEmpty {
            sections.append(Section(title: "Subtitles", rows: subtitles.map { Row("Track \($0.index)", subtitleSummary($0)) }))
        }
        return sections
    }

    private static func videoRows(_ stream: MediaStream) -> [Row] {
        var rows = [Row("Codec", Format.codec(stream.codecName), id: "fileInfoVideoCodec")]
        if let profile = stream.profile { rows.append(Row("Profile", profile)) }
        if let video = stream.video {
            rows.append(Row("Dimensions", "\(video.width) × \(video.height)"))
            let display = video.displaySize
            if display.width != video.width || display.height != video.height {
                rows.append(Row("Displayed As", "\(display.width) × \(display.height)"))
            }
            if case .rotatedClockwise(let degrees) = video.orientation, degrees != 0 { rows.append(Row("Rotation", "\(degrees)° clockwise")) }
            rows.append(Row("Frame Rate", frameRate(video.frameTiming)))
            if video.isInterlaced { rows.append(Row("Scan", "Interlaced")) }
            if let format = video.pixelFormat { rows.append(Row("Pixel Format", format)) }
            if let depth = video.bitDepth { rows.append(Row("Bit Depth", "\(depth)-bit")) }
            if let space = video.colorSpace { rows.append(Row("Color Space", space)) }
            if let range = video.colorRange { rows.append(Row("Color Range", range == "tv" ? "Limited (tv)" : range == "pc" ? "Full (pc)" : range)) }
            if let primaries = video.colorPrimaries { rows.append(Row("Color Primaries", primaries)) }
            if let transfer = video.colorTransfer { rows.append(Row("Transfer", transfer)) }
            if let hdr = video.hdrName { rows.append(Row("HDR Format", hdr)) }
            if video.hasAlpha { rows.append(Row("Transparency", "Yes")) }
        }
        return rows + [Row("Bitrate", bitrate(stream.bitRate), id: "fileInfoVideoBitrate")]
    }

    private static func audioRows(_ stream: MediaStream, isOnly: Bool) -> [Row] {
        var rows = [Row("Codec", Format.codec(stream.codecName), id: "fileInfoAudioCodec")]
        if let profile = stream.profile { rows.append(Row("Profile", profile)) }
        if let audio = stream.audio {
            let count = Format.channels(audio.channels)
            // FFmpeg's layout ("5.1(side)") adds to "6 channels"; "stereo" after "Stereo" doesn't.
            let layout = audio.channelLayout.flatMap { $0.lowercased() == count.lowercased() ? nil : " (\($0))" } ?? ""
            rows.append(Row("Channels", count + layout, id: "fileInfoAudioChannels"))
            if let rate = audio.sampleRate { rows.append(Row("Sample Rate", sampleRate(rate))) }
            if let format = audio.sampleFormat { rows.append(Row("Sample Format", format)) }
        }
        rows.append(Row("Bitrate", bitrate(stream.bitRate), id: "fileInfoAudioBitrate"))
        if let language = stream.language { rows.append(Row("Language", Format.language(language))) }
        if let title = stream.title { rows.append(Row("Title", title)) }
        if stream.isDefault, !isOnly { rows.append(Row("Default", "Yes")) }
        return rows
    }

    private static func subtitleSummary(_ stream: MediaStream) -> String {
        var parts = [Format.codec(stream.codecName)]
        if let language = stream.language { parts.append(Format.language(language)) }
        if let title = stream.title { parts.append(title) }
        if stream.subtitle?.isBitmap == true { parts.append("picture-based") }
        return parts.joined(separator: " · ")
    }
}
