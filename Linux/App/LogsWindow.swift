import Adwaita
import Foundation

/// Every FFmpeg and FFprobe command the app runs and how it ended, with tool checks, imports, and
/// conversions: the same text the terminal shows. To gather the log of one action, clear the log,
/// repeat the action, then save or copy it.
@MainActor
struct LogsWindow {
    let log: AppLog

    private struct Filter: Equatable {
        var category: LogEntry.Category?
        var errorsOnly = false
        var search = ""
    }

    func window() -> Window {
        let log = log, filter = Observed(Filter())
        let visible: @MainActor () -> [LogEntry] = {
            let filter = filter.value
            return log.entries.filter { entry in
                (filter.category == nil || entry.category == filter.category) && (!filter.errorsOnly || entry.isError)
                    && (filter.search.isEmpty || entry.text.localizedCaseInsensitiveContains(filter.search))
            }
        }
        let window = Window()
        window.title = "Logs"
        window.setDefaultSize(width: 920, height: 600)

        let view = TextView()
        view.editable = false
        view.monospace = true
        view.wrapMode = .wordChar
        view.setAccessibleLabel("Log")
        for side in [\TextView.leftMargin, \.rightMargin, \.topMargin, \.bottomMargin] { view[keyPath: side] = 10 }
        let scroll = ScrolledWindow(child: view)
        scroll.vexpand = true
        var shown: (filter: Filter, ids: [Int]) = (Filter(), [])
        view.following { [weak scroll] view in
            let entries = visible(), ids = entries.map(\.id)
            guard ids != shown.ids || filter.value != shown.filter else { return }
            // New entries go below, so a selection and the place being read stay.
            if filter.value == shown.filter, !shown.ids.isEmpty, ids.starts(with: shown.ids) {
                let adjustment = gtk_scrolled_window_get_vadjustment(scroll?.opaquePointer)
                let atEnd = gtk_adjustment_get_value(adjustment) + gtk_adjustment_get_page_size(adjustment) >= gtk_adjustment_get_upper(adjustment) - 40
                let buffer: UnsafeMutablePointer<GtkTextBuffer> = view.buffer.castedPointer()
                var end = GtkTextIter()
                gtk_text_buffer_get_end_iter(buffer, &end)
                gtk_text_buffer_insert(buffer, &end, "\n\n" + Self.text(entries.dropFirst(shown.ids.count)), -1)
                if atEnd {
                    gtk_text_buffer_get_end_iter(buffer, &end)
                    gtk_text_view_scroll_to_iter(view.castedPointer(), &end, 0, 0, 0, 0)
                }
            } else {
                view.text = Self.text(entries)
            }
            shown = (filter.value, ids)
        }
        let empty = StatusPage(title: "", description: "", iconName: "text-x-generic-symbolic")
        empty.following { empty in
            empty.visible = visible().isEmpty
            empty.title = log.entries.isEmpty ? "No Log Entries" : "No Matching Entries"
            empty.description = log.entries.isEmpty ? "Commands, conversions, and imports appear here as they happen." : "Change the filter to see more entries."
        }
        let content = Overlay()
        content.child = scroll
        content.addOverlay(empty)

        let kinds = DropDown(strings: ["All Kinds"] + LogEntry.Category.allCases.map(\.rawValue))
        kinds.setAccessibleLabel("Kind of entry")
        kinds.onSelectedChanged { [weak kinds] in
            filter.value.category = kinds?.selectedIndex.flatMap { $0 == 0 ? nil : LogEntry.Category.allCases[$0 - 1] }
        }
        let errors = ToggleButton(label: "Errors Only")
        errors.onToggled { filter.value.errorsOnly = $0 }
        let search = SearchEntry().hexpand()
        search.placeholderText = "Filter"
        search.setAccessibleLabel("Filter")
        search.onSearchChanged { [weak search] in filter.value.search = search?.text ?? "" }
        let clear = Button(label: "Clear") { log.clear() }.enabled(when: { !log.entries.isEmpty })
        clear.tooltipText = "Remove every entry. Clear before repeating an action to gather only its log."
        let save = Button(label: "Save…").enabled(when: { !visible().isEmpty })
        save.tooltipText = "Save the entries shown as a text file"
        save.onClicked { [weak save] in Task { await Self.save(Self.text(visible()) + "\n", parent: save) } }
        let bar = Box(orientation: GTK_ORIENTATION_HORIZONTAL, spacing: 8).margins(8)
        for child in [search, kinds, errors, clear, save] as [Widget] { bar.append(child) }
        let page = ToolbarView(content: content, topBar: HeaderBar())
        page.addTopBar(bar)
        window.content = page
        return window
    }

    private static func text<Entries: Sequence<LogEntry>>(_ entries: Entries) -> String { entries.map(\.text).joined(separator: "\n\n") }

    private static func save(_ text: String, parent: Widget?) async {
        let now = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
        guard let url = await FilePicker.save(title: "Save Log", name: "Trimcode Log \(now).txt", parent: parent) else { return }
        // Off the main actor: the file may be on a slow or network volume.
        let problem = await Task.detached { () -> String? in
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                return nil
            } catch { return error.localizedDescription }
        }.value
        guard let problem else { return }
        let alert = AlertDialog(heading: "The Log Could Not Be Saved", body: problem)
        alert.addResponse("close", label: "Close")
        alert.present(parent)
    }
}

/// Every shortcut, as GNOME apps list them.
@MainActor
enum Shortcuts {
    static func present(from parent: Widget) {
        let dialog = ShortcutsDialog()
        for (title, items) in [
            ("Videos", [("Add Videos", "<Control>o"), ("Convert or Add to Queue", "<Control>Return"), ("Join Selected Videos", "<Control>j"),
                        ("Copy Settings", "<Control><Alt>c"), ("Paste Settings", "<Control><Alt>v"), ("Remove from List", "Delete")]),
            ("Editing", [("Start the Trim at the Playhead", "i"), ("End the Trim at the Playhead", "o"), ("Previous or Next Frame, on the Position Slider", "Left Right"),
                         ("Start the Selected Layer at the Playhead", "<Shift>i"), ("End the Selected Layer at the Playhead", "<Shift>o"),
                         ("Split the Selected Layer", "<Control><Shift>k"), ("Rotate Left", "<Control>bracketleft"), ("Rotate Right", "<Control>bracketright"),
                         ("Save Frame", "<Control><Shift>s"), ("Undo", "<Control>z"), ("Redo", "<Control><Shift>z")]),
            ("App", [("Show or Hide Video Settings", "F9"), ("Logs", "<Control>l"), ("Settings", "<Control>comma"), ("Keyboard Shortcuts", "<Control>question"),
                     ("Main Menu", "F10"), ("Quit", "<Control>q")]),
        ] {
            let section = ShortcutsSection(title: title)!
            for (name, keys) in items { section.add(ShortcutsItem(title: name, accelerator: keys)!) }
            dialog.add(section)
        }
        dialog.present(parent)
    }
}
