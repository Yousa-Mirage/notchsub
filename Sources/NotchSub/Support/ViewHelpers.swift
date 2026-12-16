import SwiftUI

extension Binding where Value == Bool {
    /// True while `optional` holds a value; setting it to false clears the value.
    /// Used to present alerts and dialogs driven by an optional.
    init<Wrapped>(isPresent optional: Binding<Wrapped?>) {
        self.init(get: { optional.wrappedValue != nil }, set: { if !$0 { optional.wrappedValue = nil } })
    }
}

extension View {
    /// The standard "Something went wrong" alert, shown while `message` is non-nil.
    func errorAlert(_ message: Binding<String?>) -> some View {
        alert(
            String(localized: "Something went wrong"),
            isPresented: Binding(isPresent: message),
            actions: { Button("OK") { message.wrappedValue = nil } },
            message: { Text(message.wrappedValue ?? "") }
        )
    }
}
