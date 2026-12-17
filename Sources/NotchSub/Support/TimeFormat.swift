import Foundation
import os

/// Times and dates as NotchSub writes them in the UI, exports and prompts.
enum TimeFormat {
    /// `mm:ss`, or `h:mm:ss` beyond one hour or when `withHours` is set.
    static func clock(_ milliseconds: Int, withHours: Bool) -> String {
        let total = max(0, milliseconds) / 1000
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        if withHours || h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    /// An SRT timestamp, `hh:mm:ss,mmm`.
    static func srt(_ milliseconds: Int) -> String {
        let ms = max(0, milliseconds)
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
    }

    /// A date in a fixed pattern (e.g. `yyyy-MM-dd HH:mm`), independent of the user's locale and calendar.
    static func posix(_ date: Date, format: String, timeZone: TimeZone = .current) -> String {
        posixFormatter(format: format, timeZone: timeZone).string(from: date)
    }

    /// One `en_US_POSIX` formatter per pattern and time zone, shared by every caller (formatting is thread-safe;
    /// the formatters are never changed after they are made).
    private static let posixFormatters = OSAllocatedUnfairLock(uncheckedState: [String: DateFormatter]())

    private static func posixFormatter(format: String, timeZone: TimeZone) -> DateFormatter {
        posixFormatters.withLockUnchecked { formatters in
            let key = "\(format)|\(timeZone.identifier)"
            if let formatter = formatters[key] { return formatter }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            formatters[key] = formatter
            return formatter
        }
    }
}
