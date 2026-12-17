import Observation

/// Calls `onChange` on the main actor whenever the value `read` computes from `@Observable` state changes.
///
/// Changes made in the same main-actor turn are coalesced into one call, and a change that `onChange` itself makes
/// to the observed state doesn't call it again. Observing stops when the observer is released.
@MainActor
final class ChangeObserver<Value: Equatable> {
    private let read: @MainActor () -> Value
    private let onChange: @MainActor (Value) -> Void
    private var last: Value!

    init(_ read: @escaping @MainActor () -> Value, onChange: @escaping @MainActor (Value) -> Void) {
        self.read = read
        self.onChange = onChange
        last = track()
    }

    /// Reads the value and registers for its next change.
    private func track() -> Value {
        withObservationTracking {
            read()
        } onChange: { [weak self] in
            Task { @MainActor in self?.update() }
        }
    }

    private func update() {
        let value = track()
        guard value != last else { return }
        onChange(value)
        last = read()
    }
}
