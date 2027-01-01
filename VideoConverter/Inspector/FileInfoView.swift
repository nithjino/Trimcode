import ConversionCore
import SwiftUI

/// The inspector's read-only File Info pane (D21): what FFprobe reported about the selected
/// source — container, every video, audio, and subtitle stream, and bitrates where known.
struct FileInfoView: View {
    let asset: MediaAsset

    var body: some View {
        Form {
            ForEach(FileInfo.sections(asset)) { section in
                Section(section.title) {
                    if section.rows.isEmpty { Text("No audio").foregroundStyle(.secondary) }
                    ForEach(section.rows) { row($0) }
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

    private func row(_ row: FileInfo.Row) -> some View {
        LabeledContent(row.label) {
            Text(row.value)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .accessibilityIdentifier(row.id)
    }
}
