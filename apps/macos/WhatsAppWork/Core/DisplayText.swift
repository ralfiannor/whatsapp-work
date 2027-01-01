// Wording shared by every screen: dates, media kinds, snooze choices and
// transcript text sizes. Pure functions, so the tests pin them down.
import Foundation

/// Dates and times as people read them. Clock times are 24 h everywhere: the
/// transcript's time column is five characters wide, and a list that said
/// "12:48 AM" beside it read like a different app.
enum DisplayDate {
    /// en_US_POSIX: a user's 12/24-hour override rewrites "HH" otherwise.
    private static let clock = formatter("HH:mm", locale: Locale(identifier: "en_US_POSIX"))
    private static let weekday = formatter("EEE")
    private static let dayMonth = formatter("d MMM")
    private static let dayMonthYear = formatter("d MMM yyyy")
    private static let weekdayDayMonth = formatter("EEE d MMM")
    private static let weekdayDayMonthYear = formatter("EEE d MMM yyyy")
    private static let fullDate = formatter("EEEE, d MMMM yyyy")

    /// A formatter keeps the time zone it was made in. Call this after the
    /// Mac has moved to another.
    static func adoptTimeZone(_ zone: TimeZone = .current) {
        for f in [clock, weekday, dayMonth, dayMonthYear, weekdayDayMonth, weekdayDayMonthYear, fullDate] {
            f.timeZone = zone
        }
    }

    private static func formatter(_ format: String, locale: Locale = .current) -> DateFormatter {
        let f = DateFormatter()
        f.locale = locale
        f.dateFormat = format
        return f
    }

    private static func date(_ ts: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(ts)) }

    static func time(_ ts: Int64) -> String { clock.string(from: date(ts)) }

    /// Chat, inbox and search lists: "14:05" today, "Yesterday", "Tue" within
    /// the last week, then "4 Sep", with the year once it is another one.
    static func list(_ ts: Int64, now: Date = Date()) -> String {
        guard ts > 0 else { return "" }
        let day = date(ts)
        switch daysAgo(day, now: now) {
        case 0: return time(ts)
        case 1: return "Yesterday"
        case 2...6: return weekday.string(from: day)
        default: return (sameYear(day, now) ? dayMonth : dayMonthYear).string(from: day)
        }
    }

    /// Separator between two days of a transcript.
    static func day(_ ts: Int64, now: Date = Date()) -> String {
        let day = date(ts)
        switch daysAgo(day, now: now) {
        case 0: return "Today"
        case 1: return "Yesterday"
        default: return (sameYear(day, now) ? weekdayDayMonth : weekdayDayMonthYear).string(from: day)
        }
    }

    /// Tooltips: nothing left out.
    static func full(_ ts: Int64) -> String { "\(fullDate.string(from: date(ts))) at \(time(ts))" }

    /// When something comes back: "15:04", "tomorrow 09:00", "Fri 09:00".
    static func upcoming(_ ts: Int64, now: Date = Date()) -> String {
        let day = date(ts)
        switch -daysAgo(day, now: now) {
        case ...0: return time(ts)
        case 1: return "tomorrow \(time(ts))"
        case 2...6: return "\(weekday.string(from: day)) \(time(ts))"
        default: return "\((sameYear(day, now) ? dayMonth : dayMonthYear).string(from: day)) \(time(ts))"
        }
    }

    /// Calendar days, not 24-hour spans: 23:50 is "Yesterday" at 00:10.
    private static func daysAgo(_ day: Date, now: Date) -> Int {
        let cal = Calendar.current
        return cal.dateComponents([.day], from: cal.startOfDay(for: day), to: cal.startOfDay(for: now)).day ?? 0
    }

    private static func sameYear(_ a: Date, _ b: Date) -> Bool {
        Calendar.current.isDate(a, equalTo: b, toGranularity: .year)
    }
}

/// Names for messages without text. Same words as the core's chat previews.
enum MediaText {
    static func label(kind: String, filename: String? = nil) -> String {
        switch kind {
        case "image": return "Photo"
        case "video": return "Video"
        case "audio": return "Audio message"
        case "sticker": return "Sticker"
        case "document":
            guard let name = filename.map(plainName), !name.isEmpty else { return "Document" }
            return name
        default: return "Message"
        }
    }

    /// A file name without the invisible characters that turn the writing
    /// direction: with them "invoice\u{202E}fdp.command" reads as a PDF.
    static func plainName(_ filename: String) -> String {
        String(String.UnicodeScalarView(filename.unicodeScalars.filter {
            !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value) && $0.value >= 0x20
        }))
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// "0:07", "1:02:03"; empty for an unknown length.
    static func duration(milliseconds: Int64?) -> String {
        guard let milliseconds, milliseconds > 0 else { return "" }
        let seconds = Int((milliseconds + 500) / 1_000)
        let (hours, minutes, rest) = (seconds / 3_600, seconds / 60 % 60, seconds % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest)
                         : String(format: "%d:%02d", minutes, rest)
    }

    /// The box a picture gets before its pixels are decoded, so the rows
    /// below do not move when they arrive.
    static func fittedSize(width: Int?, height: Int?, in box: CGSize) -> CGSize {
        guard let width, let height, width > 0, height > 0 else {
            return CGSize(width: box.height * 0.8, height: box.height * 0.8)
        }
        let scale = min(box.width / CGFloat(width), box.height / CGFloat(height))
        return CGSize(width: max(24, (CGFloat(width) * scale).rounded()),
                      height: max(24, (CGFloat(height) * scale).rounded()))
    }
}

/// The snooze choices of the transcript, the inbox and their menus.
struct SnoozeOption: Identifiable {
    let title: String
    /// Key that picks it in the transcript's snooze panel.
    let key: Character
    /// How the confirmation names it.
    let label: String
    /// Computed when chosen, not when the menu opened.
    let until: @MainActor () -> Int64

    var id: Character { key }

    /// No day in "until 09:00": a menu built before nine may open after it.
    /// The confirmation names the day.
    @MainActor static let all: [SnoozeOption] = [
        SnoozeOption(title: "1 Hour", key: "h", label: "1 hour", until: { AppState.snoozeOneHour }),
        SnoozeOption(title: "Until 09:00", key: "t", label: "until 09:00", until: { AppState.nextMorning() }),
        SnoozeOption(title: "Next Week", key: "w", label: "next week", until: { AppState.snoozeNextWeek() }),
    ]
}

/// Transcript (and composer) text size, in points.
enum TranscriptTextSize {
    static let key = "transcriptFontSize"
    static let standard = 12.5
    static let range = 10.5...20.5

    static func bigger(_ size: Double) -> Double { min(range.upperBound, size + 1) }
    static func smaller(_ size: Double) -> Double { max(range.lowerBound, size - 1) }
}

/// What the user is asked about before the app quits; nil when nothing is lost.
enum QuitWarning {
    static func text(messages: Int, sendingFile: Bool, syncing: Bool = false) -> String? {
        var lines: [String] = []
        if messages == 1 { lines.append("One message has not been sent. Quitting deletes it.") }
        if messages > 1 { lines.append("\(messages) messages have not been sent. Quitting deletes them.") }
        if sendingFile { lines.append("A file is still being sent.") }
        if syncing { lines.append("Your history is still syncing. Messages that have not arrived yet may stay missing on this Mac.") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

/// A phone number typed into search: 8–15 digits, optionally with "+",
/// spaces, dots, dashes or brackets. A national number ("0712…") has no
/// country code, and WhatsApp cannot address it.
enum PhoneQuery {
    static func digits(in query: String) -> String? {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard text.allSatisfy({ $0.isASCII && ($0.isNumber || "+ .-()".contains($0)) }),
              !text.dropFirst().contains("+") else { return nil }
        let digits = text.filter(\.isNumber)
        guard (8...15).contains(digits.count), digits.first != "0" else { return nil }
        return digits
    }
}

/// "You, Ann Lee, Ben Carter and 3 more"
enum NameList {
    static func text(_ names: [String], limit: Int = 8) -> String {
        guard names.count > limit else { return names.joined(separator: ", ") }
        return names.prefix(limit).joined(separator: ", ") + " and \(names.count - limit) more"
    }
}

/// The core marks a hit's matches with ⟪⟫. Only those become bold: the rest is
/// somebody's message, and reading it as Markdown let its asterisks and links
/// take effect.
enum SearchSnippet {
    static func attributed(_ snippet: String) -> AttributedString {
        var out = AttributedString()
        for (index, part) in snippet.components(separatedBy: "⟪").enumerated() {
            let pieces = index == 0 ? ["", part] : part.components(separatedBy: "⟫")
            var match = AttributedString(pieces[0])
            match.inlinePresentationIntent = .stronglyEmphasized
            out += match
            out += AttributedString(pieces.dropFirst().joined())
        }
        return out
    }
}

/// The unfinished "@name" at the end of a draft.
enum MentionQuery {
    private static let pattern = #"(?:^|\s)@([\p{L}\p{M}\p{N}_]*)$"#

    private static func at(in draft: String) -> String.Index? {
        guard let range = draft.range(of: pattern, options: .regularExpression) else { return nil }
        return draft[range].firstIndex(of: "@")
    }

    /// What was typed after the "@"; nil when no mention is being typed.
    static func prefix(in draft: String) -> String? {
        at(in: draft).map { String(draft[draft.index(after: $0)...]) }
    }

    /// The draft with the unfinished "@name" completed. What stands before
    /// the "@" stays: a mention may start a line.
    static func completed(_ draft: String, with label: String) -> String? {
        at(in: draft).map { draft[..<$0] + "@\(label) " }
    }

    /// Positions in `names` to suggest: names with a word that starts with
    /// the typed text first, then names containing it, each in list order.
    static func matches(_ typed: String, in names: [String], limit: Int = 6) -> [Int] {
        guard !typed.isEmpty else { return Array(names.indices.prefix(limit)) }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var starting: [Int] = [], containing: [Int] = []
        for (index, name) in names.enumerated() {
            guard name.range(of: typed, options: options) != nil else { continue }
            let starts = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .contains { $0.range(of: typed, options: options.union(.anchored)) != nil }
            if starts { starting.append(index) } else { containing.append(index) }
            if starting.count == limit { break }
        }
        return Array((starting + containing).prefix(limit))
    }
}
