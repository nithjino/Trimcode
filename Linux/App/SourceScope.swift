import Adwaita
import ConversionCore
import Foundation
import Observation

/// A value one view keeps for itself and other widgets follow.
@MainActor @Observable
final class Observed<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// The selected video: what its preview and settings read and change.
@MainActor
final class SourceScope {
    let model: AppModel
    let sourceID: String
    let asset: MediaAsset
    let preview: PreviewModel
    /// The last settings seen. Widgets can read once more after the video left the list.
    private var last: ConversionDraft.Settings

    init?(model: AppModel, source: WorkspaceStore.Source) {
        guard let asset = source.asset, let draft = model.workspace.draft(for: source.id) else { return nil }
        self.model = model
        self.asset = asset
        sourceID = source.id
        preview = PreviewModel(sourceID: source.id, sourceURL: source.url)
        last = draft.settings
    }

    var settings: ConversionDraft.Settings {
        if let settings = model.workspace.draft(for: sourceID)?.settings { last = settings }
        return last
    }
    var edits: EditRecipe { settings.edits }
    var video: VideoProperties? { settings.selectedVideo(in: asset)?.video }
    var analysis: AppModel.DraftAnalysis? { model.analysis(for: sourceID) }
    var plan: ConversionPlan? { analysis?.plan }
    var compiled: CompiledEdits? { analysis?.compiledEdits }
    var issues: [ValidationIssue] { analysis?.issues ?? [] }
    var frameStep: TimeStep { MediaTime.stepFor(video) }

    /// `undoName` registers the change for Undo; text fields leave it out and keep their own.
    func change(_ undoName: String?, coalescing: String? = nil, _ change: (inout ConversionDraft.Settings) -> Void) {
        model.workspace.editDraft(sourceID, undoName: undoName, coalescing: coalescing, change)
    }

    func edit(_ undoName: String, coalescing: String? = nil, _ change: (inout EditRecipe) -> Void) {
        model.workspace.setEdits(sourceID, undoName: undoName, coalescing: coalescing, change)
    }
}

extension Following where Self: Widget {
    /// Runs `work` for the current key and again when it changes, canceling the run before it.
    @discardableResult
    func working<Key: Equatable>(on key: @escaping @MainActor () -> Key, _ work: @escaping @MainActor (Key) async -> Void) -> Self {
        var shown: Key?
        var task: Task<Void, Never>?
        onDestroy { task?.cancel() }
        return following { _ in
            let key = key()
            guard key != shown else { return }
            shown = key
            task?.cancel()
            task = Task { await work(key) }
        }
    }
}
