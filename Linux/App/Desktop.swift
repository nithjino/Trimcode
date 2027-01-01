import Adwaita
import CAdwaita
import Foundation

/// File and folder dialogs.
@MainActor
enum FilePicker {
    static func folder(title: String, startingAt folder: String? = nil, parent: Widget?) async -> String? {
        try? await dialog(title, folder: folder).selectFolder(parent: parent?.root)
    }

    static func file(title: String, startingAt folder: String? = nil, filters: [FileFilter] = [], parent: Widget?) async -> URL? {
        let dialog = dialog(title, folder: folder)
        if !filters.isEmpty { dialog.setFilters(filters + [FileFilter(name: "All Files", patterns: ["*"])]) }
        return (try? await dialog.open(parent: parent?.root)).flatMap { $0 }.map { URL(filePath: $0) }
    }

    static func videos(parent: Widget?) async -> [URL] {
        let dialog = dialog("Add Videos", folder: nil)
        dialog.setFilters([FileFilter(name: "Videos", mimeTypes: ["video/*"]), FileFilter(name: "All Files", patterns: ["*"])])
        return ((try? await dialog.openMultiple(parent: parent?.root)) ?? []).map { URL(filePath: $0) }
    }

    static func save(title: String, name: String, parent: Widget?) async -> URL? {
        let dialog = dialog(title, folder: nil)
        dialog.initialName = name
        return (try? await dialog.save(parent: parent?.root)).flatMap { $0 }.map { URL(filePath: $0) }
    }

    private static func dialog(_ title: String, folder: String?) -> FileDialog {
        let dialog = FileDialog()
        dialog.title = title
        if let folder, FileManager.default.fileExists(atPath: folder) { dialog.initialFolder = folder }
        return dialog
    }
}

/// What can be done with a saved file.
@MainActor
enum FileActions {
    static func open(_ path: String, from widget: Widget?) { launch(path, from: widget) { gtk_file_launcher_launch($0, $1, nil, nil, nil) } }

    static func reveal(_ path: String, from widget: Widget?) {
        launch(path, from: widget) { gtk_file_launcher_open_containing_folder($0, $1, nil, nil, nil) }
    }

    /// Puts the file itself on the clipboard, so pasting into a chat or Files adds it.
    static func copy(_ path: String, from widget: Widget?) {
        guard let widget, isThere(path, widget) else { return }
        let file = g_file_new_for_path(path)
        defer { g_object_unref(UnsafeMutableRawPointer(file)) }
        var value = GValue()
        g_value_init(&value, g_file_get_type())
        g_value_set_object(&value, UnsafeMutableRawPointer(file))
        gdk_clipboard_set_value(widget.clipboard.opaquePointer, &value)
        g_value_unset(&value)
    }

    private static func launch(_ path: String, from widget: Widget?, _ body: (OpaquePointer, UnsafeMutablePointer<CAdwaita.GtkWindow>?) -> Void) {
        guard isThere(path, widget), let file = g_file_new_for_path(path), let launcher = gtk_file_launcher_new(file) else { return }
        body(launcher, widget?.window?.castedPointer())
        g_object_unref(UnsafeMutableRawPointer(launcher)) // GTK keeps its own reference while it runs.
        g_object_unref(UnsafeMutableRawPointer(file))
    }

    /// Says so when the file was moved or deleted since it was saved.
    private static func isThere(_ path: String, _ widget: Widget?) -> Bool {
        if FileManager.default.fileExists(atPath: path) { return true }
        let alert = AlertDialog(heading: "“\((path as NSString).lastPathComponent)” can't be found.",
                                body: "It was moved, renamed, or deleted. It was saved at \(path).")
        alert.addResponse("close", label: "Close")
        alert.present(widget)
        return false
    }
}

extension String {
    /// This path with `~` for the home folder.
    var tildePath: String {
        let home = NSHomeDirectory()
        return self == home || hasPrefix(home + "/") ? "~" + dropFirst(home.count) : self
    }
}
