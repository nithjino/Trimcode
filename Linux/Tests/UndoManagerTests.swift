import Testing
@testable import Trimcode

@Suite("Undo on Linux")
@MainActor
struct UndoManagerTests {
    @MainActor
    final class Counter {
        var value = 0
        let undo = UndoManager()

        func set(_ new: Int) {
            let old = value
            value = new
            undo.registerUndo(withTarget: self) { $0.set(old) }
            undo.setActionName("Set \(max(old, new))")
        }
    }

    @Test func changesMadeTogetherAreUndoneAndRedoneTogether() async {
        let counter = Counter()
        counter.set(1)
        counter.set(2)
        await Task.yield() // The next turn starts a new step.
        try? await Task.sleep(for: .milliseconds(20))
        counter.set(3)
        #expect(counter.undo.undoActionName == "Set 3")
        counter.undo.undo()
        #expect(counter.value == 2)
        counter.undo.undo()
        #expect(counter.value == 0 && !counter.undo.canUndo && counter.undo.redoActionName == "Set 2")
        counter.undo.redo()
        #expect(counter.value == 2)
        counter.undo.undo()
        #expect(counter.value == 0)
        counter.undo.redo()
        counter.undo.redo()
        #expect(counter.value == 3 && !counter.undo.canRedo)
    }

    @Test func aNewChangeForgetsWhatWasUndone() async {
        let counter = Counter()
        counter.set(1)
        counter.undo.undo()
        #expect(counter.undo.canRedo)
        counter.set(5)
        #expect(!counter.undo.canRedo)
    }
}
