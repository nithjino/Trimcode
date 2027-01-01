import Adwaita
import ConversionCore
import Foundation

/// What the shared `PreviewModel` needs from Linux: GTK's pictures and its media player.
typealias StillImage = Texture

extension Texture {
    /// Decodes a PNG or another format GTK reads.
    convenience init?(data: Data) {
        let bytes = data.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
        defer { g_bytes_unref(bytes) }
        guard let texture = gdk_texture_new_from_bytes(bytes, nil) else { return nil }
        defer { g_object_unref(UnsafeMutableRawPointer(texture)) } // `borrowing` takes its own reference.
        self.init(borrowing: UnsafeMutableRawPointer(texture))
    }

    /// The waveform, which FFmpeg draws in white. The strip behind it is always dark.
    static func template(_ data: Data) -> Texture? { Texture(data: data) }
}

/// Plays motion samples with GTK's media player.
///
/// shortcut: each sample leaves about 6 threads and 1.8 MB inside GTK or GStreamer, even after
/// `clear()`. Build a player on GStreamer's `gtk4paintablesink` if that shows up in daily use.
@MainActor
final class PreviewPlayer {
    let stream: Adwaita.MediaStream

    init(url: URL) {
        stream = Adwaita.MediaStream(filename: url.path(percentEncoded: false))
    }

    isolated deinit {
        stream.pause()
        stream.clear()
    }

    /// Never: GTK seeks only to keyframes, so Source mode shows FFmpeg's exact stills instead.
    static func source(_ url: URL) async -> PreviewPlayer? { nil }

    func play() { stream.play() }
    func pause() { stream.pause() }

    /// GTK resets the position to zero at the end, so the end is checked first.
    var playbackTime: MediaTime? {
        MediaTime(value: Int64(stream.ended ? stream.duration : stream.timestamp), timescale: 1_000_000)
    }

    /// Reports the time ten times a second until the calling task is canceled.
    func observePlaybackTime(_ report: @MainActor (MediaTime) -> Void) async {
        while !Task.isCancelled {
            if let playbackTime { report(playbackTime) }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Only source playback seeks, and there is none.
    func seek(exactlyTo time: MediaTime, pending: MediaTime?, finished: @escaping @Sendable () -> Void) -> Bool { false }
}

extension PreviewModel {
    static func still(_ data: Data, video: VideoProperties?) -> StillImage? { StillImage(data: data) }

    nonisolated static func writeFrame(_ url: URL, video: VideoProperties?, to destination: URL) throws {
        try FileManager.default.copyItem(at: url, to: destination)
    }
}
