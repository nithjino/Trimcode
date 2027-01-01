import ConversionCore
import ConversionRuntime
import Foundation

/// Files chosen for a draft's edits (M8 replacement audio, M9 subtitles and overlays). Each
/// returns a sentence for the person when the file can't be used, or `nil`.
extension AppModel {
    // MARK: Replacement audio (M8)

    /// Inspects an audio file and makes it the draft's replacement audio (Fit to Video first).
    /// Its identity is checked again before converting.
    func chooseReplacementAudio(_ sourceID: String, url: URL) async -> String? {
        let asset: MediaAsset
        do {
            asset = try await inspectPicked(url, needed: "the audio", failure: "could not be inspected")
        } catch {
            return error.message
        }
        guard let stream = asset.audioStreams.first else { return "“\(url.lastPathComponent)” has no audio." }
        guard let duration = asset.duration ?? stream.duration, duration.isPositive else {
            return "The length of “\(url.lastPathComponent)” can't be read, so it can't replace the audio."
        }
        let replacement = ReplacementAudio(source: asset.source, streamIndex: stream.index, codecName: stream.codecName,
                                           channels: stream.audio?.channels, duration: duration,
                                           policy: workspace.draft(for: sourceID)?.settings.edits.replacementAudio?.policy ?? .fitToVideo)
        workspace.setEdits(sourceID, undoName: "Replace Audio") { $0.replacementAudio = replacement }
        return nil
    }

    // MARK: Subtitles and overlays (M9)

    /// Inspects a subtitle file and selects it (shown as already chosen, or as the format allows).
    func chooseSubtitleFile(_ sourceID: String, url: URL) async -> String? {
        let file: MediaAsset
        do {
            file = try await inspectPicked(url, needed: "the subtitles", failure: "could not be read as subtitles")
        } catch {
            return error.message
        }
        guard let stream = file.subtitleStreams.first, let codec = stream.codecName, SubtitleChoice.textCodecs.contains(codec) else {
            return "“\(url.lastPathComponent)” isn't an SRT, ASS, or WebVTT subtitle file."
        }
        guard let settings = workspace.draft(for: sourceID)?.settings else { return nil }
        let mode = settings.edits.subtitles?.mode ?? SubtitleChoice.defaultMode(for: settings.container)
        workspace.setEdits(sourceID, undoName: "Subtitles") {
            $0.subtitles = SubtitleChoice(source: .external(source: file.source, streamIndex: stream.index, codecName: codec), mode: mode)
        }
        return nil
    }

    /// Inspects an image and adds it at the top-left, a quarter of the output wide.
    func addOverlayImage(_ sourceID: String, url: URL, outputWidth: Int) async -> String? {
        let image: MediaAsset
        do {
            image = try await inspectPicked(url, needed: "the image", failure: "could not be read as an image")
        } catch {
            return error.message
        }
        guard let picture = image.streams.first(where: { $0.kind == .video })?.video else { return "“\(url.lastPathComponent)” has no picture." }
        let overlay = ImageOverlay(source: image.source, imageWidth: picture.width, imageHeight: picture.height, x: 16, y: 16,
                                   width: max(1, min(picture.width, outputWidth / 4)))
        workspace.setEdits(sourceID, undoName: "Add Image") { $0.overlays.append(overlay) }
        return nil
    }
}
