import AppKit

/// Finder integration for completed outputs and destination choice.
@MainActor
enum FinderActions {
    static func open(_ path: String) {
        guard isThere(path) else { return }
        NSWorkspace.shared.open(URL(filePath: path))
    }

    static func reveal(_ path: String) {
        guard isThere(path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)])
    }

    /// Puts the file itself on the pasteboard, so pasting into Messages or a chat attaches it.
    static func copy(_ path: String) {
        guard isThere(path) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([URL(filePath: path) as NSURL])
    }

    /// Says so when the file was moved or deleted since it was saved.
    private static func isThere(_ path: String) -> Bool {
        if FileManager.default.fileExists(atPath: path) { return true }
        let alert = NSAlert()
        alert.messageText = "“\((path as NSString).lastPathComponent)” can't be found."
        alert.informativeText = "It was moved, renamed, or deleted. It was saved at \(path)."
        alert.runModal()
        return false
    }

    static func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

@MainActor
enum DestinationPanel {
    /// Lets the person choose (or create) a destination folder.
    static func choose(startingAt directory: String?) -> String? {
        FilePanel.choose(title: "Choose Destination", directories: true, canCreateDirectories: true,
                         startingAt: directory.map { URL(filePath: $0, directoryHint: .isDirectory) })?.path(percentEncoded: false)
    }
}

@MainActor
enum SourcePanel {
    /// Lets the person find a moved or renamed source video ("Locate File…").
    static func choose(startingAt path: String) -> URL? {
        let folder = (path as NSString).deletingLastPathComponent
        return FilePanel.choose(title: "Locate Video", message: "Choose “\((path as NSString).lastPathComponent)” at its new location.",
                                startingAt: FileManager.default.fileExists(atPath: folder) ? URL(filePath: folder, directoryHint: .isDirectory) : nil)
    }
}
