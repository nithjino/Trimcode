import AppKit
import UniformTypeIdentifiers

/// The one open-panel setup behind every "choose a file or folder" in the app.
@MainActor
enum FilePanel {
    /// One file (or, with `directories`, one folder), or `nil` when the person cancels.
    /// `revealsHiddenPrograms` shows hidden files and package contents and keeps aliases as
    /// they are, for finding command-line tools.
    static func choose(title: String, prompt: String = "Choose", message: String? = nil, contentTypes: [UTType] = [],
                       directories: Bool = false, canCreateDirectories: Bool = false, startingAt directory: URL? = nil,
                       revealsHiddenPrograms: Bool = false) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        if let message { panel.message = message }
        if !contentTypes.isEmpty { panel.allowedContentTypes = contentTypes }
        if directories {
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
        }
        if canCreateDirectories { panel.canCreateDirectories = true }
        panel.allowsMultipleSelection = false
        if revealsHiddenPrograms {
            panel.showsHiddenFiles = true
            panel.treatsFilePackagesAsDirectories = true
            panel.resolvesAliases = false
        }
        if let directory { panel.directoryURL = directory }
        return panel.runModal() == .OK ? panel.url : nil
    }
}
