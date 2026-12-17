import os

extension Logger {
    /// The subsystem of all NotchSub log messages (`log stream --predicate 'subsystem == "com.notchsub.app"'`).
    static let notchSubSubsystem = "com.notchsub.app"

    /// A logger for one area of the app, e.g. `Logger(category: "capture")`.
    init(category: String) {
        self.init(subsystem: Self.notchSubSubsystem, category: category)
    }
}
