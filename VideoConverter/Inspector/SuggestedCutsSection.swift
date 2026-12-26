import ConversionCore
import SwiftUI

/// Inspector › Suggested Cuts (D54): one pass over the video finds silence, black pictures, and
/// scene changes; the person decides which parts stay.
struct SuggestedCutsSection: View {
    let model: AppModel
    let sourceID: String
    let asset: MediaAsset
    let edits: EditRecipe

    @State private var kind = SuggestedCuts.Kind.silence
    @State private var minimum = MediaTime.seconds(1)
    /// Parts whose suggestion the person changed.
    @State private var changed: Set<Int> = []
    @FocusedValue(\.framePreview) private var focusedPreview

    private static let shownParts = 60

    var body: some View {
        CollapsibleSection("Suggested Cuts", expandedByDefault: false) {
            if let findings = model.cutFindings[sourceID], let duration = asset.duration {
                results(findings, duration: duration)
            } else {
                Text("Finds silent parts, black parts, and scene changes, so you can leave parts out without searching for them. Nothing changes until you apply it.")
                    .secondaryNote(wraps: true)
            }
            HelperControls(model: model, sourceID: sourceID, kind: .cuts, identifier: "findCutsButton",
                           title: model.cutFindings[sourceID] == nil ? "Find Cuts" : "Find Again",
                           blocked: asset.duration == nil ? "The video's length is unknown." : nil) { model.findCuts(sourceID) }
        }
    }

    @ViewBuilder
    private func results(_ findings: CutFindings, duration: MediaTime) -> some View {
        let parts = SuggestedCuts.parts(findings, kind: kind, minimum: minimum, duration: duration)
        let kept = SuggestedCuts.kept(parts) { keeps($0, parts) }
        Picker("Split at", selection: $kind) {
            Text("Silence").tag(SuggestedCuts.Kind.silence)
            Text("Black Parts").tag(SuggestedCuts.Kind.black)
            Text("Scene Changes").tag(SuggestedCuts.Kind.scenes)
        }
        .onChange(of: kind) { changed = [] }
        .accessibilityIdentifier("suggestedCutsKindPicker")
        LabeledContent("Ignore shorter than") {
            TimeField(label: "Ignore parts shorter than", identifier: "suggestedCutsMinimumField", time: minimum, step: MediaTime.tenthStep) {
                minimum = max($0, .tenthOfASecond)
                changed = []
            }
        }
        if parts.count < 2 {
            Text(kind == .silence && asset.audioStreams.isEmpty ? "This video has no audio." : "None found. Try a shorter length.").secondaryNote()
        } else {
            ForEach(Array(parts.prefix(Self.shownParts).enumerated()), id: \.offset) { index, part in row(index, part, parts) }
            if parts.count > Self.shownParts {
                Text("Showing the first \(Self.shownParts) of \(parts.count) parts. Raise “Ignore shorter than” to get fewer.").secondaryNote(wraps: true)
            }
            let tooMany = kept.count > EditCompiler.maximumSegments
            Button(kept.count == 1 ? "Keep 1 Part" : "Keep \(kept.count) Parts") {
                model.workspace.keepParts(sourceID, kept, duration: duration)
            }
            .disabled(kept.isEmpty || tooMany)
            .help("Replaces the trim and segments of this video. You can undo it.")
            .accessibilityIdentifier("applySuggestedCutsButton")
            if tooMany {
                Text("A video can have at most \(EditCompiler.maximumSegments) segments. Raise “Ignore shorter than” or keep more parts next to each other.")
                    .secondaryNote(wraps: true)
            } else if edits.trim != nil || !edits.segments.isEmpty {
                Text("Replaces the current trim and segments.").secondaryNote()
            }
        }
    }

    private func keeps(_ index: Int, _ parts: [SuggestedCuts.Part]) -> Bool { parts[index].isFound == changed.contains(index) }

    private func row(_ index: Int, _ part: SuggestedCuts.Part, _ parts: [SuggestedCuts.Part]) -> some View {
        let times = "\(Timecode.format(part.range.start))–\(Timecode.format(part.range.end))"
        let name = part.isFound ? (kind == .silence ? "Silent" : "Black") : kind == .scenes ? "Scene \(index + 1)" : "Part"
        return HStack {
            Toggle(isOn: Binding(get: { keeps(index, parts) }, set: { _ in changed.formSymmetricDifference([index]) })) {
                Text(times).monospacedDigit()
                Text(name).foregroundStyle(.secondary)
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel("Keep \(name.lowercased()) from \(times)")
            Spacer()
            Button("Show", systemImage: "eye") {
                if let preview = focusedPreview, preview.sourceID == sourceID {
                    preview.seek(toSource: part.range.start, edits: model.analysis(for: sourceID)?.compiledEdits)
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .help("Move the playhead to this part")
            .accessibilityLabel("Show \(times)")
        }
    }
}

/// The button that starts a helper, its progress and Cancel while it runs, and what it reported.
struct HelperControls: View {
    let model: AppModel
    let sourceID: String
    let kind: HelperTask.Kind
    let identifier: String
    let title: String
    let blocked: String?
    let start: () -> Void

    var body: some View {
        let helper = model.helper
        if helper.running == HelperTask.Key(sourceID: sourceID, kind: kind) {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: helper.fraction) { Text(helper.detail) }
                Button("Cancel") { helper.cancel() }.accessibilityIdentifier(identifier + "Cancel")
            }
        } else {
            let reason = blocked ?? (!model.toolsReady ? Planner.toolsNeededMessage
                                     : helper.running != nil ? "Wait for the other task to finish, or cancel it: \(helper.detail)" : nil)
            Button(title, action: start)
                .disabled(reason != nil)
                .help(reason ?? "")
                .accessibilityIdentifier(identifier)
            if let reason { Text(reason).secondaryNote(wraps: true) }
            if let message = helper.message(kind, sourceID) {
                Text(message).secondaryNote(wraps: true).accessibilityIdentifier(identifier + "Message")
            }
        }
    }
}
