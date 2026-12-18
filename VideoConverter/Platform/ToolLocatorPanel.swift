import AppKit
import ConversionRuntime

/// AppKit open panel for choosing tool executables explicitly. SwiftUI's file importer cannot
/// browse inside hidden Unix directories such as /opt/homebrew/bin as conveniently.
@MainActor
enum ToolLocatorPanel {
    static func locate(model: AppModel) {
        guard let ffmpeg = choose(title: "Locate FFmpeg", message: "Choose the ffmpeg program.") else { return }
        let sibling = ffmpeg.deletingLastPathComponent().appending(path: "ffprobe")
        let ffprobe: URL
        if FileManager.default.isExecutableFile(atPath: sibling.path(percentEncoded: false)) {
            ffprobe = sibling
        } else {
            guard let chosen = choose(title: "Locate FFprobe", message: "No ffprobe was found next to ffmpeg. Choose the ffprobe program.",
                                      directory: ffmpeg.deletingLastPathComponent()) else { return }
            ffprobe = chosen
        }
        let selection = ToolSelection(ffmpegPath: ffmpeg.path(percentEncoded: false), ffprobePath: ffprobe.path(percentEncoded: false))
        Task { await model.select(selection) }
    }

    private static func choose(title: String, message: String, directory: URL? = nil) -> URL? {
        let start = directory ?? ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
            .first { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
        return FilePanel.choose(title: title, message: message, startingAt: start, revealsHiddenPrograms: true)
    }
}
