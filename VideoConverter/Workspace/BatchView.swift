import ConversionCore
import SwiftUI

/// Several videos selected (D52): what each will become, why any can't be converted, and the
/// actions that apply to all of them. Every video keeps its own settings.
struct BatchView: View {
    let model: AppModel
    @State private var message: String?

    var body: some View {
        let workspace = model.workspace
        let sources = workspace.selectedSources
        let ready = model.convertibleCount
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(sources.count) Videos Selected").font(.title2.bold())
                Text(ready == sources.count ? "All are ready. Each is converted with its own settings."
                                            : "\(ready) of \(sources.count) are ready. Videos that aren't are skipped.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("batchSummary")
            }
            List(sources) { source in row(source) }
                .accessibilityIdentifier("batchList")
            if let message {
                Label(message, systemImage: "checkmark.circle").accessibilityIdentifier("batchMessage")
            }
            HStack {
                Menu("Apply Preset") {
                    ForEach(model.allPresets) { preset in
                        Button(model.menuTitle(preset)) {
                            for source in sources where source.asset != nil { workspace.applyPreset(source.id, preset) }
                        }
                        .disabled(model.unavailableReason(preset) != nil)
                    }
                }
                .fixedSize()
                .accessibilityIdentifier("batchPresetMenu")
                Button("Paste Settings") { workspace.pasteSettings(onto: sources.map(\.id)) }
                    .disabled(workspace.copiedSettings == nil)
                    .help(workspace.copiedSettings == nil
                          ? "Select one video and choose Copy Settings in the Video menu first"
                          : "Apply the copied format, quality, and edits. Trims, subtitles, and file names stay as they are.")
                    .accessibilityIdentifier("batchPasteButton")
                if workspace.selectedJoin != nil {
                    Button("Join Into One Video") { workspace.joinSelected() }
                }
                Spacer()
                Button(model.primaryActionTitle) { convert() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canConvert)
                    .help(model.primaryActionHelp)
                    .accessibilityIdentifier("batchConvertButton")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: workspace.selectedItems) { message = nil }
    }

    private func row(_ source: WorkspaceStore.Source) -> some View {
        let blocked = model.convertBlockedReason(for: source)
        return Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(source.fileName).lineLimit(1).truncationMode(.middle)
                Text(blocked ?? model.analysis(for: source.id)?.plan?.summary ?? "").secondaryNote(wraps: true)
            }
        } icon: {
            Image(systemName: blocked == nil ? "checkmark.circle" : "exclamationmark.triangle")
                .foregroundStyle(blocked == nil ? Color.secondary : .orange)
        }
        .accessibilityElement(children: .combine)
    }

    private func convert() {
        let added = model.convertSelection()
        guard added > 0 else { return }
        let text = "Added \(added) \(added == 1 ? "conversion" : "conversions") to the queue."
        message = text
        AccessibilityNotification.Announcement(text).post()
    }
}
