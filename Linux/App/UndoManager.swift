import Observation

/// Linux's Foundation has no `UndoManager`. This one has the members the workspace uses.
@MainActor @Observable
final class UndoManager {
    private struct Step {
        var name = ""
        var actions: [@MainActor () -> Void] = []
    }

    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    private(set) var isUndoing = false
    private(set) var isRedoing = false
    /// Puts everything registered in one main-actor turn into one step, as on the Mac.
    @ObservationIgnored var groupsByEvent = true
    /// Whether the newest step still takes actions.
    @ObservationIgnored private var isOpen = false

    var canUndo: Bool { !undoSteps.isEmpty }
    var canRedo: Bool { !redoSteps.isEmpty }
    var undoActionName: String { undoSteps.last?.name ?? "" }
    var redoActionName: String { redoSteps.last?.name ?? "" }

    func registerUndo<Target: AnyObject>(withTarget target: Target, handler: @escaping @MainActor (Target) -> Void) {
        let action: @MainActor () -> Void = { [weak target] in
            if let target { handler(target) }
        }
        if isUndoing {
            redoSteps[redoSteps.count - 1].actions.append(action)
            return
        }
        if !isOpen {
            beginUndoGrouping()
            if groupsByEvent { Task { isOpen = false } }
        }
        undoSteps[undoSteps.count - 1].actions.append(action)
        if !isRedoing { redoSteps = [] }
    }

    /// An undone or redone step keeps its name.
    func setActionName(_ name: String) {
        if canUndo, !isUndoing, !isRedoing { undoSteps[undoSteps.count - 1].name = name }
    }

    func beginUndoGrouping() {
        undoSteps.append(Step())
        isOpen = true
    }

    func endUndoGrouping() {
        isOpen = false
        if undoSteps.last?.actions.isEmpty == true { undoSteps.removeLast() }
    }

    func undo() {
        guard let step = undoSteps.popLast() else { return }
        isOpen = false
        isUndoing = true
        redoSteps.append(Step(name: step.name))
        for action in step.actions.reversed() { action() }
        if redoSteps.last?.actions.isEmpty == true { redoSteps.removeLast() }
        isUndoing = false
    }

    func redo() {
        guard let step = redoSteps.popLast() else { return }
        isRedoing = true
        undoSteps.append(Step(name: step.name))
        isOpen = true
        for action in step.actions.reversed() { action() }
        endUndoGrouping()
        isRedoing = false
    }
}
