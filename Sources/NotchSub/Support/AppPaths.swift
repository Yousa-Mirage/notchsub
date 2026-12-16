import Foundation

/// Where NotchSub keeps its files.
enum AppPaths {
    /// `~/Library/Application Support/NotchSub/`, created on first use. Whisper models live here.
    static let applicationSupport: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NotchSub", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    /// Directory holding the database and audio archives; normally `applicationSupport`. During development the
    /// `NOTCHSUB_DATA_DIR` environment variable can point it elsewhere (affects meeting records only; models stay
    /// where they are), so test data does not mix into real records.
    static var support: URL {
        if let custom = ProcessInfo.processInfo.environment["NOTCHSUB_DATA_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return applicationSupport
    }

    static var database: URL { support.appendingPathComponent("notchsub.sqlite") }
    /// Directory for session audio archives.
    static var sessions: URL { support.appendingPathComponent("sessions", isDirectory: true) }
}
