import Foundation

@main
struct FoundryPickerLifecycleTest {
    static func main() {
        let a = UUID(), b = UUID()
        var state = FoundryPickerLifecycle()
        precondition(state.canStart)
        precondition(state.begin(a))
        precondition(!state.canStart && !state.begin(b))
        // Real iPhone trace: dismissal before selection callback.
        precondition(state.dismiss(a))
        precondition(state.canStart && !state.completed)
        precondition(state.acceptCallback(a))
        precondition(state.completed && state.dismissed)
        precondition(!state.acceptCallback(a) && !state.dismiss(a))
        // Normal callback before dismissal, including cancellation.
        precondition(state.begin(b))
        precondition(!state.acceptCallback(a) && !state.dismiss(a))
        precondition(state.acceptCallback(b))
        precondition(!state.canStart && !state.dismissed)
        precondition(state.dismiss(b))
        precondition(state.canStart)
        // Missing callback must not lock the UI; a deliberate retry supersedes it.
        precondition(state.begin(a))
        precondition(state.dismiss(a))
        precondition(state.begin(b))
        precondition(!state.acceptCallback(a))
        precondition(state.acceptCallback(b))
        precondition(state.dismiss(b))
        print("PASS picker lifecycle: dismissal-first, callback-first, duplicate, cancellation/retry and stale callback")
    }
}
