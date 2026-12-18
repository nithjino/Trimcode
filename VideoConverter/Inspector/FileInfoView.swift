import ConversionCore
import SwiftUI

/// The inspector's read-only File Info pane (D21): what FFprobe reported about the selected
/// source — container, every video, audio, and subtitle stream, and bitrates where known.
struct FileInfoView: View {
    let asset: MediaAsset

    var body: some View {
        Form {
            Section("File") {
                row("Name", asset.source.fileName, id: "fileInfoName")
                row("Format", Format.container(asset), id: "fileInfoFormat")
                row("Size", Format.bytes(asset.source.size))
                row("Length", asset.duration.map(Format.duration) ?? "Unknown")
                row("Bitrate", FileInfo.bitrate(asset.container.bitRate), id: "fileInfoBitrate")
                if !asset.chapters.isEmpty {
                    row("Chapters", "\(asset.chapters.count)")
                }
            }
            ForEach(asset.videoStreams) { stream in
                Section(asset.videoStreams.count > 1 ? "Video Track \(stream.index)" : "Video") {
                    videoRows(stream)
                }
            }
            if asset.audioStreams.isEmpty {
                Section("Audio") { Text("No audio").foregroundStyle(.secondary) }
            }
            ForEach(asset.audioStreams) { stream in
                Section(asset.audioStreams.count > 1 ? "Audio Track \(stream.index)" : "Audio") {
                    audioRows(stream)
                }
            }
            if !asset.subtitleStreams.isEmpty {
                Section("Subtitles") {
                    ForEach(asset.subtitleStreams) { stream in
                        row("Track \(stream.index)", subtitleSummary(stream))
                    }
                }
            }
            let notes = asset.notes.filter { $0.severity != .error }
            if !notes.isEmpty {
                Section("Notes") {
                    ForEach(notes) { IssueRow(issue: $0) }
                }
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("fileInfoPane")
    }

    @ViewBuilder
    private func videoRows(_ stream: MediaStream) -> some View {
        row("Codec", Format.codec(stream.codecName), id: "fileInfoVideoCodec")
        if let profile = stream.profile { row("Profile", profile) }
        if let video = stream.video {
            row("Dimensions", "\(video.width) × \(video.height)")
            let display = video.displaySize
            if display.width != video.width || display.height != video.height {
                row("Displayed As", "\(display.width) × \(display.height)")
            }
            if case .rotatedClockwise(let degrees) = video.orientation, degrees != 0 {
                row("Rotation", "\(degrees)° clockwise")
            }
            row("Frame Rate", FileInfo.frameRate(video.frameTiming))
            if video.isInterlaced { row("Scan", "Interlaced") }
            if let format = video.pixelFormat { row("Pixel Format", format) }
            if let depth = video.bitDepth { row("Bit Depth", "\(depth)-bit") }
            if let space = video.colorSpace { row("Color Space", space) }
            if let range = video.colorRange { row("Color Range", range == "tv" ? "Limited (tv)" : range == "pc" ? "Full (pc)" : range) }
            if let primaries = video.colorPrimaries { row("Color Primaries", primaries) }
            if let transfer = video.colorTransfer { row("Transfer", transfer) }
            switch video.dynamicRange {
            case .hdrPQ: row("Dynamic Range", "HDR (PQ)")
            case .hdrHLG: row("Dynamic Range", "HDR (HLG)")
            case .sdr, .unspecified: EmptyView()
            }
            if video.hasAlpha { row("Transparency", "Yes") }
        }
        row("Bitrate", FileInfo.bitrate(stream.bitRate), id: "fileInfoVideoBitrate")
    }

    @ViewBuilder
    private func audioRows(_ stream: MediaStream) -> some View {
        row("Codec", Format.codec(stream.codecName), id: "fileInfoAudioCodec")
        if let profile = stream.profile { row("Profile", profile) }
        if let audio = stream.audio {
            let count = Format.channels(audio.channels)
            // FFmpeg's layout ("5.1(side)") adds to "6 channels"; "stereo" after "Stereo" doesn't.
            let layout = audio.channelLayout.flatMap { $0.lowercased() == count.lowercased() ? nil : " (\($0))" } ?? ""
            row("Channels", count + layout, id: "fileInfoAudioChannels")
            if let rate = audio.sampleRate { row("Sample Rate", FileInfo.sampleRate(rate)) }
            if let format = audio.sampleFormat { row("Sample Format", format) }
        }
        row("Bitrate", FileInfo.bitrate(stream.bitRate), id: "fileInfoAudioBitrate")
        if let language = stream.language {
            row("Language", Format.language(language))
        }
        if let title = stream.title { row("Title", title) }
        if stream.isDefault, asset.audioStreams.count > 1 { row("Default", "Yes") }
    }

    private func subtitleSummary(_ stream: MediaStream) -> String {
        var parts = [Format.codec(stream.codecName)]
        if let language = stream.language { parts.append(Format.language(language)) }
        if let title = stream.title { parts.append(title) }
        if stream.subtitle?.isBitmap == true { parts.append("picture-based") }
        return parts.joined(separator: " · ")
    }

    private func row(_ label: String, _ value: String, id: String? = nil) -> some View {
        LabeledContent(label) {
            Text(value)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .accessibilityIdentifier(id ?? "fileInfo" + label.filter(\.isLetter))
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
