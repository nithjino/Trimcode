import ConversionCore
import SwiftUI

/// An inspector section that edits the draft's `EditRecipe`; every change is one undoable edit.
@MainActor
protocol EditRecipeSection {
    var model: AppModel { get }
    var sourceID: String { get }
    var settings: ConversionDraft.Settings { get }
}

extension EditRecipeSection {
    var edits: EditRecipe { settings.edits }

    func set(_ undoName: String, _ change: @escaping (inout EditRecipe) -> Void) {
        model.workspace.setEdits(sourceID, undoName: undoName, change)
    }

    /// A control's binding to one edit, registered for ⌘Z under `undoName`.
    func editBinding<Value>(_ keyPath: WritableKeyPath<EditRecipe, Value>, undoName: String) -> Binding<Value> {
        let current = edits[keyPath: keyPath]
        return Binding(get: { current }, set: { value in set(undoName) { $0[keyPath: keyPath] = value } })
    }
}

/// Start and end time fields for one range; a change that would leave the end at or before the
/// start beeps and is not applied.
struct TimeRangeFields: View {
    /// "Segment 1" reads as "Segment 1 start" and "Segment 1 end".
    let label: String
    /// "segment0" identifies "segment0Start" and "segment0End".
    var identifier: String?
    let range: TimeRange
    let step: TimeStep
    let change: (TimeRange) -> Void

    var body: some View {
        TimeField(label: "\(label) start", identifier: identifier.map { $0 + "Start" }, time: range.start, step: step) { start in
            if let range = TimeRange(start: start, end: range.end) { change(range) } else { NSSound.beep() }
        }
        Text("–")
        TimeField(label: "\(label) end", identifier: identifier.map { $0 + "End" }, time: range.end, step: step) { end in
            if let range = TimeRange(start: range.start, end: end) { change(range) } else { NSSound.beep() }
        }
    }
}

/// A settings section the user can collapse from its header; the choice is remembered per title.
struct CollapsibleSection<Content: View>: View {
    let title: String
    @AppStorage private var expanded: Bool
    @ViewBuilder let content: Content

    init(_ title: String, expandedByDefault: Bool = true, @ViewBuilder content: () -> Content) {
        self.title = title
        _expanded = AppStorage(wrappedValue: expandedByDefault, "inspectorSectionExpanded.\(title)")
        self.content = content()
    }

    var body: some View {
        Section(isExpanded: $expanded) { content } header: { Text(title) }
    }
}
