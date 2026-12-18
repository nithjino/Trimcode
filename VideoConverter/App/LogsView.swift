import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Window › Show Logs: every FFmpeg and FFprobe command the app runs and how it ended, plus
/// tool checks, imports, and conversions. To gather the log of one action, clear the log,
/// repeat the action, then save or copy it.
struct LogsView: View {
    let log: AppLog
    @State private var category: LogEntry.Category?
    @State private var errorsOnly = false
    @State private var search = ""
    @State private var selection = Set<LogEntry.ID>()
    @State private var saveError: String?

    /// Newest first, so new activity appears at the top without scrolling.
    private var visible: [LogEntry] {
        log.entries.reversed().filter { entry in
            (category == nil || entry.category == category) && (!errorsOnly || entry.isError)
                && (search.isEmpty || entry.text.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        let entries = visible
        VSplitView {
            table(entries)
                .frame(minHeight: 160)
            details(Array(entries.filter { selection.contains($0.id) }.reversed()))
                .frame(minHeight: 120, idealHeight: 220)
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Filter")
        .toolbar { toolbar(entries) }
        .alert("The log could not be saved.", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
    }

    private func table(_ entries: [LogEntry]) -> some View {
        Table(entries, selection: $selection) {
            TableColumn("Time") { entry in
                Text(entry.date, format: .dateTime.hour().minute().second())
                    .monospacedDigit()
            }
            .width(min: 70, ideal: 90, max: 120)
            TableColumn("Kind") { entry in
                Text(entry.category.rawValue)
            }
            .width(min: 60, ideal: 85, max: 110)
            TableColumn("Message") { entry in
                HStack(spacing: 4) {
                    if entry.isError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityLabel("Error")
                    }
                    Text(entry.message)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(entry.message)
            }
        }
        .onCopyCommand {
            let text = Self.text(entries.filter { selection.contains($0.id) }.reversed())
            return text.isEmpty ? [] : [NSItemProvider(object: text as NSString)]
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView {
                    Label(log.entries.isEmpty ? "No Log Entries" : "No Matching Entries", systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text(log.entries.isEmpty
                         ? "Commands, conversions, and imports appear here as they happen. To gather the log of one action, choose Clear, repeat the action, then choose Save Log."
                         : "Change the filter to see more entries.")
                }
            }
        }
        .accessibilityIdentifier("logTable")
    }

    @ViewBuilder
    private func details(_ selected: [LogEntry]) -> some View {
        if selected.isEmpty {
            Text("Select an entry to see its full command and FFmpeg's messages.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                Text(Self.text(selected))
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .accessibilityIdentifier("logDetails")
        }
    }

    @ToolbarContentBuilder
    private func toolbar(_ entries: [LogEntry]) -> some ToolbarContent {
        ToolbarItemGroup {
            Picker("Show", selection: $category) {
                Text("All Kinds").tag(LogEntry.Category?.none)
                Divider()
                ForEach(LogEntry.Category.allCases, id: \.self) { category in
                    Text(category.rawValue).tag(Optional(category))
                }
            }
            .help("Show one kind of entry")
            Toggle(isOn: $errorsOnly) {
                Label("Errors Only", systemImage: "exclamationmark.triangle")
            }
            .help("Show only commands and conversions that failed")
            Button {
                log.clear()
                selection = []
            } label: {
                Label("Clear", systemImage: "trash")
            }
            .help("Remove every entry. Clear before repeating an action to gather only its log.")
            .disabled(log.entries.isEmpty)
            Button {
                save(Array(entries.reversed()))
            } label: {
                Label("Save Log…", systemImage: "square.and.arrow.down")
            }
            .help("Save the entries shown as a text file")
            .keyboardShortcut("s")
            .disabled(entries.isEmpty)
        }
    }

    /// Oldest first, separated by blank lines: the same text the terminal shows.
    private static func text<Entries: Sequence<LogEntry>>(_ entries: Entries) -> String {
        entries.map(\.text).joined(separator: "\n\n")
    }

    private func save(_ entries: [LogEntry]) {
        let panel = NSSavePanel()
        panel.title = "Save Log"
        panel.allowedContentTypes = [.plainText]
        let now = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: .now)
        let stamp = String(format: "%04d-%02d-%02d at %02d.%02d.%02d", now.year ?? 0, now.month ?? 0, now.day ?? 0,
                           now.hour ?? 0, now.minute ?? 0, now.second ?? 0)
        panel.nameFieldStringValue = "VideoConverter Log \(stamp).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = Self.text(entries) + "\n"
        Task {
            // Off the main actor: the file may be on a slow or network volume.
            let error = await Task.detached { () -> String? in
                do {
                    try text.write(to: url, atomically: true, encoding: .utf8)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            saveError = error
        }
    }
}

/// Window › Show Logs.
struct LogCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(before: .windowList) {
            Button("Show Logs") { openWindow(id: LogsView.windowID) }
                .keyboardShortcut("l", modifiers: [.command, .shift])
        }
    }
}

extension LogsView {
    static let windowID = "logs"
}
