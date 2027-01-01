// WhatsApp text formatting renderer: *bold*, _italic_, ~strike~, `mono`,
// ```block``` and inline links — zero dependencies, single-pass tokenizer.
import SwiftUI

enum WAToken: Equatable {
    case plain(String)
    case bold(String)
    case italic(String)
    case strike(String)
    case mono(String)

    var text: String {
        switch self {
        case .plain(let s), .bold(let s), .italic(let s),
             .strike(let s), .mono(let s):
            return s
        }
    }
}

/// WhatsApp's own rules: a marker opens at a word boundary and hugs its text
/// ("*bold*", not "2 * 3 * 4" or "snake_case_name"), closes on the same line,
/// and never formats the inside of a link — a URL losing its underscores is a
/// broken link. ``` fences may span lines.
func parseWhatsApp(_ raw: String) -> [WAToken] {
    var tokens: [WAToken] = []
    let chars = Array(raw)
    var plain = ""
    var i = 0
    /// Per marker: up to here a search found no closer. Repeated lone markers
    /// would otherwise rescan the same line each time.
    var noCloserBefore: [Character: Int] = [:]

    func flush() {
        if !plain.isEmpty { tokens.append(.plain(plain)); plain = "" }
    }

    func isWord(_ index: Int) -> Bool {
        chars.indices.contains(index) && (chars[index].isLetter || chars[index].isNumber)
    }

    func hasPrefix(_ prefix: String, at index: Int) -> Bool {
        var j = index
        for c in prefix {
            guard j < chars.count, chars[j].lowercased() == String(c) else { return false }
            j += 1
        }
        return true
    }

    func take(_ marker: Character, _ kind: (String) -> WAToken) -> Bool {
        guard !isWord(i - 1), i + 1 < chars.count,
              !chars[i + 1].isWhitespace, chars[i + 1] != marker,
              i >= noCloserBefore[marker, default: 0] else { return false }
        var j = i + 2
        while j < chars.count, !chars[j].isNewline {
            if chars[j] == marker, !chars[j - 1].isWhitespace, !isWord(j + 1) {
                flush()
                tokens.append(kind(String(chars[(i + 1)..<j])))
                i = j + 1
                return true
            }
            j += 1
        }
        noCloserBefore[marker] = j
        return false // no closer → literal
    }

    func takeFence() -> Bool {
        guard hasPrefix("```", at: i), i >= noCloserBefore["\n", default: 0] else { return false }
        var j = i + 3
        while j < chars.count {
            if j > i + 3, hasPrefix("```", at: j) {
                flush()
                tokens.append(.mono(String(chars[(i + 3)..<j]).trimmingCharacters(in: .newlines)))
                i = j + 3
                return true
            }
            j += 1
        }
        noCloserBefore["\n"] = j
        return false
    }

    while i < chars.count {
        let c = chars[i]
        var handled = false
        switch c {
        case "*": handled = take("*") { .bold($0) }
        case "_": handled = take("_") { .italic($0) }
        case "~": handled = take("~") { .strike($0) }
        case "`": handled = takeFence() || take("`") { .mono($0) }
        case "h", "H":
            if !isWord(i - 1), hasPrefix("http://", at: i) || hasPrefix("https://", at: i) {
                while i < chars.count, !chars[i].isWhitespace {
                    plain.append(chars[i])
                    i += 1
                }
                handled = true
            }
        default: break
        }
        if handled { continue }
        plain.append(c)
        i += 1
    }
    flush()
    return tokens
}

struct WAStyle: OptionSet {
    let rawValue: Int
    static let bold = WAStyle(rawValue: 1)
    static let italic = WAStyle(rawValue: 2)
    static let strike = WAStyle(rawValue: 4)
    static let mono = WAStyle(rawValue: 8)
}

struct WARun: Equatable {
    var text: String
    var style: WAStyle
}

/// Formats combine ("*_both_*"): the inside of a marker is parsed again, code
/// excepted. A marker's text holds no closer of its own kind, so this nests at
/// most three deep.
func styledWhatsAppRuns(_ raw: String, style: WAStyle = []) -> [WARun] {
    parseWhatsApp(raw).flatMap { token -> [WARun] in
        switch token {
        case .plain(let s): return [WARun(text: s, style: style)]
        case .mono(let s): return [WARun(text: s, style: style.union(.mono))]
        case .bold(let s): return styledWhatsAppRuns(s, style: style.union(.bold))
        case .italic(let s): return styledWhatsAppRuns(s, style: style.union(.italic))
        case .strike(let s): return styledWhatsAppRuns(s, style: style.union(.strike))
        }
    }
}

/// The text without its formatting marks, for one-line previews: "*Reminder*"
/// reads "Reminder" there, as it does in the transcript.
func plainWhatsAppText(_ raw: String) -> String {
    guard raw.contains(where: { "*_~`".contains($0) }) else { return raw }
    return styledWhatsAppRuns(raw).map(\.text).joined()
}

/// Renders message body text with WhatsApp formatting and clickable links.
///
/// Perf: NSDataDetector init is expensive (regex + locale data) and List
/// re-evaluates row bodies constantly while scrolling — so the detector is
/// a process-wide singleton and rendered strings are memoized by text.
enum MessageTextRenderer {
    static let linkDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Link routing: macOS SwiftUI Text links do not reliably honor the
    /// \.openURL environment (clicks go straight from the AppKit text
    /// system to NSWorkspace), so WhatsApp "Continue to Chat" links are
    /// rewritten to OUR registered custom scheme — clicking routes the URL
    /// back into this app via onOpenURL instead of the browser. Every
    /// other URL keeps its destination. Unwrapping happens in
    /// AppState.parseWhatsAppChatLink (src query param).
    static func routableLinkURL(_ url: URL) -> URL {
        guard AppState.parseWhatsAppChatLink(url) != nil,
              let encoded = url.absoluteString
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let wrapped = URL(string: "whatsappwork://chat?src=\(encoded)") else {
            return url
        }
        return wrapped
    }

    /// Content-less rows the core keeps as placeholders: protocol types it
    /// does not render (polls, contact cards…) and messages that failed to
    /// decrypt, waiting for a re-send. Mirrors the core's
    /// storage.UnsupportedLabel so such a line is never blank.
    static func placeholderLabel(_ m: Message) -> String? {
        guard m.kind == "unsupported", !m.revoked,
              (m.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        switch m.raw_kind ?? "" {
        case "pending": return "Waiting for this message"
        case "view_once": return "View once message (open it on your phone)"
        case "skdm": return "Message not synced yet"
        case "template", "interactive": return "Interactive message"
        case "contact_card": return "Contact card"
        case "group_invite": return "Group invite"
        case "poll": return "Poll"
        case "album": return "Album"
        case "location", "live_location": return "Location"
        case "product": return "Product"
        case "event": return "Event"
        default: return "Message"
        }
    }
}

// MARK: - mIRC-style line rendering

/// Stable nick color from a JID — mIRC's per-user palette behavior, in tints
/// that stay readable on this app's dark surfaces: at least 4.5:1 on the
/// transcript and on the lighter sidebar (`IRCPaletteTests`).
enum IRCPalette {
    typealias RGB = (red: Double, green: Double, blue: Double)

    static let nicks: [RGB] = [
        (0.98, 0.56, 0.53), // coral
        (0.50, 0.72, 0.98), // sky
        (0.49, 0.80, 0.51), // green
        (0.82, 0.73, 0.45), // sand
        (0.76, 0.65, 0.98), // violet
        (0.36, 0.80, 0.80), // teal
        (0.96, 0.58, 0.77), // pink
        (0.68, 0.74, 0.82), // steel
    ]
    /// The account's own nick, and mentions of it.
    static let own: RGB = (0.98, 0.68, 0.20)

    private static let palette = nicks.map(color)
    static let ownColor = color(own)

    private static func color(_ rgb: RGB) -> Color { Color(red: rgb.red, green: rgb.green, blue: rgb.blue) }

    static func nickColor(_ jid: String) -> Color {
        var h: UInt64 = 5381
        for b in jid.utf8 {
            h = (h << 5) &+ h &+ UInt64(b)
        }
        return palette[Int(h % UInt64(palette.count))]
    }
}

/// One flat IRC line: `[HH:MM] <nick> body…` in attributed runs. Rendered
/// with SwiftUI Text only for fast List scrolling on Intel. Links remain
/// clickable without a pointing-hand cursor; formatting, mentions, receipt
/// marks, contact-name changes, and font size participate in rendering/cache.
struct IRCLineText: View {
    let message: Message
    var fontSize: Double = 12.5
    /// Own number (user part) for self-mention highlighting.
    var ownUserPart: String
    /// Contact-name generation; part of the cache key.
    var namesVersion: Int
    /// Name lookups on a cache miss only. A plain reference, not
    /// @EnvironmentObject: this view must not re-render on every AppState
    /// change — namesVersion carries the one change it cares about.
    let names: AppState

    private static var cache: [String: AttributedString] = [:]
    private static let cacheLimit = 800

    var body: some View {
        Text(attributed)
            .textSelection(.enabled)
            .font(.system(size: fontSize, weight: .regular, design: .monospaced))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var attributed: AttributedString {
        // kind/raw_kind: a placeholder row upgrades in place (same id, often
        // still empty text) when its content arrives, and its label must not
        // outlive the upgrade. v13: star and done marks moved into the line,
        // receipt marks no longer wrap on their own.
        let key = "v13|\(message.starred ?? false)|\(message.done ?? false)|\(fontSize)|\(ownUserPart)|\(message.forwarded ?? false)|\(message.id)|\(message.kind)|\(message.raw_kind ?? "")|\(message.text ?? "")|\(message.edited_ts ?? 0)|\(message.revoked ? 1 : 0)|\(message.reactions?.count ?? 0)|\(message.receipt_status ?? "")|\(namesVersion)"
        if let hit = Self.cache[key] {
            return hit
        }
        let value = Self.render(message: message, ownPart: ownUserPart,
                                bodyOverride: resolveMentionLabels(),
                                mentionLabels: resolvedMentionLabels,
                                fontSize: fontSize)
        if Self.cache.count >= Self.cacheLimit {
            Self.cache.removeAll(keepingCapacity: true)
        }
        Self.cache[key] = value
        return value
    }

    /// The "@Name" tokens that are REAL mentions for this message (from
    /// mentioned_jids, resolved through local names). Masked/unknown names
    /// are excluded — coloring "@+254…" would just be noise.
    private var resolvedMentionLabels: Set<String> {
        guard let mentioned = message.mentioned_jids, !mentioned.isEmpty else { return [] }
        var out: Set<String> = []
        for jid in mentioned {
            let name = names.nameFor(jid)
            if !name.isEmpty && !name.hasPrefix("+") && !name.hasPrefix("•••") {
                out.insert("@" + name)
            }
        }
        return out
    }

    /// Incoming mentions arrive as raw numeric tokens in the text
    /// ("@170000000000001", "@254…") while MentionedJIDs carries the real
    /// JIDs. Rewrite ONLY numeric tokens to the local name. Display labels
    /// that already follow the "@" — including multi-word names — are left
    /// untouched: the old space-delimited-token logic mangled them ("@Annie"
    /// → "@Annie Rose 👻" and doubled the rest of the label).
    private func resolveMentionLabels() -> String? {
        guard let mentioned = message.mentioned_jids, !mentioned.isEmpty,
              let text = message.text, text.contains("@") else { return nil }
        return Self.resolvingMentions(in: text, mentioned: mentioned) { names.nameFor($0) }
    }

    /// Pairs each numeric token with the mentioned JID carrying that number.
    /// The list is not always in text order, and pairing by position alone
    /// swapped names. Position decides only for the rest: the token has the
    /// LID form while the list has the phone number.
    static func resolvingMentions(in text: String, mentioned: [String],
                                  name: (String) -> String) -> String? {
        // One pass: searching on from every hit took seconds for a message
        // made of thousands of them.
        let tokens = (numericMention?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [])
            .compactMap { Range($0.range, in: text) }
        guard !tokens.isEmpty else { return nil }
        let owners = tokens.map { token in
            let number = text[token].dropFirst()
            return mentioned.first { $0.prefix(while: { $0 != "@" && $0 != ":" }) == number }
        }
        var unpaired = mentioned.filter { jid in !owners.contains(jid) }[...]
        var out = ""
        var cursor = text.startIndex
        for (token, owner) in zip(tokens, owners) {
            let label = (owner ?? unpaired.popFirst()).map(name) ?? ""
            out += text[cursor..<token.lowerBound]
            let real = !label.isEmpty && !label.hasPrefix("+") && !label.hasPrefix("•••")
            out += real ? "@" + label : String(text[token])
            cursor = token.upperBound
        }
        out += text[cursor...]
        return out == text ? nil : out
    }

    private static let numericMention = try? NSRegularExpression(pattern: "@[0-9]{5,}")

    /// Web pages, mail addresses and chats. The detector also links schemes
    /// that mount a server or run a shortcut, and messages come from anybody.
    static func opens(_ url: URL) -> Bool {
        ["http", "https", "mailto"].contains(url.scheme?.lowercased())
            || AppState.parseWhatsAppChatLink(url) != nil
    }

    /// Splits a string into alternating non-link / link pieces; every URL the
    /// detector finds becomes clickable, even mid-sentence.
    static func linkPieces(_ text: String) -> [(String, URL?)] {
        // No link is without one of these, and a message can have thousands
        // of formatted pieces.
        guard text.utf8.contains(where: { $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: ":") }),
              let detector = MessageTextRenderer.linkDetector else { return [(text, nil)] }
        let full = NSRange(text.startIndex..., in: text)
        let matches = detector.matches(in: text, range: full).filter { $0.url.map(opens) == true }
        guard !matches.isEmpty else { return [(text, nil)] }
        var out: [(String, URL?)] = []
        var cursor = text.startIndex
        for m in matches {
            guard let r = Range(m.range, in: text), r.lowerBound >= cursor else { continue }
            if cursor < r.lowerBound {
                out.append((String(text[cursor..<r.lowerBound]), nil))
            }
            out.append((String(text[r]), m.url))
            cursor = r.upperBound
        }
        if cursor < text.endIndex {
            out.append((String(text[cursor...]), nil))
        }
        return out
    }

    /// Colors @mention tokens that map to the message's real mentioned JIDs
    /// (plus your own number's token). Spans are matched against the FULL
    /// display labels (multi-word included — a word-character regex never
    /// matched "@Annie Rose 👻"), longest-first so "@Anna" wins over "@Ann",
    /// with word boundaries so emails/domains stay plain.
    static func mentionStyled(_ text: String, ownPart: String, labels: Set<String>,
                              fontSize: Double = 12.5) -> AttributedString {
        // Every mention has one; without it there is no pattern to build.
        guard text.utf8.contains(UInt8(ascii: "@")) else { return AttributedString(text) }
        var needles = labels
        if !ownPart.isEmpty {
            needles.insert("@" + ownPart)
        }
        let ordered = needles.filter { $0.count > 1 }.sorted { $0.count > $1.count }
        guard !ordered.isEmpty else { return AttributedString(text) }
        let escaped = ordered.map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")
        guard let re = try? NSRegularExpression(
            pattern: "(?<![\\w@])(\(escaped))(?![\\w])") else {
            return AttributedString(text)
        }
        let ns = text as NSString
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return AttributedString(text) }

        var out = AttributedString()
        var cursor = 0
        for m in matches {
            guard let r = Range(m.range, in: text), r.lowerBound.utf16Offset(in: text) >= cursor else { continue }
            let lo = r.lowerBound.utf16Offset(in: text)
            if lo > cursor {
                out += AttributedString(ns.substring(with: NSRange(location: cursor, length: lo - cursor)))
            }
            let token = String(text[r])
            var run = AttributedString(token)
            let isOwn = ownPart != "" && token == "@" + ownPart
            run.foregroundColor = isOwn ? IRCPalette.ownColor : mentionColor
            run.font = .system(size: fontSize, weight: .bold, design: .monospaced)
            out += run
            cursor = r.upperBound.utf16Offset(in: text)
        }
        if cursor < ns.length {
            out += AttributedString(ns.substring(from: cursor))
        }
        return out
    }

    static func render(message: Message, ownPart: String, bodyOverride: String? = nil,
                       mentionLabels: Set<String> = [], fontSize: Double = 12.5) -> AttributedString {
        var out = AttributedString()
        // Forwarded marker: a quiet ↪ glyph, same convention as the quote
        // arrow — text marker first (a11y: never color/glyph alone). Hidden
        // on revoked rows, which already say «deleted».
        if message.forwarded == true && !message.revoked {
            var mark = AttributedString("↪ ")
            mark.foregroundColor = .secondary
            mark.font = .system(size: fontSize - 1.5, weight: .semibold, design: .monospaced)
            out += mark
        }
        for part in styledWhatsAppRuns(bodyOverride ?? bodyText(message)) {
            for (piece, url) in linkPieces(part.text) {
                if let url {
                    var segment = AttributedString(piece)
                    applyFormat(part.style, to: &segment, fontSize: fontSize)
                    segment.link = MessageTextRenderer.routableLinkURL(url)
                    segment.foregroundColor = linkColor
                    segment.underlineStyle = .single
                    out += segment
                } else {
                    // Keep the fix: the token format must also apply to the
                    // mention-styled result, or bold/strike never rendered.
                    var styled = mentionStyled(piece, ownPart: ownPart,
                                               labels: mentionLabels, fontSize: fontSize)
                    applyFormat(part.style, to: &styled, fontSize: fontSize)
                    out += styled
                }
            }
        }

        if let label = MessageTextRenderer.placeholderLabel(message) {
            var run = AttributedString(label)
            run.foregroundColor = .secondary
            run.font = .system(size: fontSize, design: .monospaced).italic()
            out += run
        }

        // suffixes: edited, revoked, star, done — inline tail, so a marked
        // row stays as tall as an unmarked one and its text stays level with
        // the nick. Receipts render inline too, except failed, which gets
        // its own actionable line in the row.
        var suffix = ""
        if message.revoked {
            suffix += (out.characters.isEmpty ? "" : "  ") + "«deleted»"
        } else if (message.edited_ts ?? 0) > 0 {
            suffix += "  (edited)"
        }
        if !suffix.isEmpty {
            var run = AttributedString(suffix)
            run.foregroundColor = .secondary
            run.font = .system(size: fontSize - 1.5, design: .monospaced)
            out += run
        }
        if message.starred == true {
            out += markRun("★", color: starColor, fontSize: fontSize)
        }
        if message.done == true {
            out += markRun("✓ done", color: doneColor, fontSize: fontSize)
        }
        if message.from_me, message.receipt_status != "failed" {
            out += receiptRun(message, fontSize: fontSize)
        }
        return out
    }

    /// A tail mark. No-break spaces: a mark that did not fit used to wrap
    /// alone onto a line of its own.
    private static func markRun(_ mark: String, color: Color, fontSize: Double) -> AttributedString {
        var run = AttributedString("\u{00A0}\u{00A0}" + mark.replacingOccurrences(of: " ", with: "\u{00A0}"))
        run.foregroundColor = color
        run.font = .system(size: fontSize - 1.5, weight: .semibold, design: .monospaced)
        return run
    }

    /// True when the message has words of its own (a caption included). A
    /// bare photo or voice message has none, and its line would be a gap.
    static func hasText(_ m: Message) -> Bool {
        m.revoked || MessageTextRenderer.placeholderLabel(m) != nil || !bodyText(m).isEmpty
    }

    /// True when a message without words still has marks to show.
    static func hasMarks(_ m: Message) -> Bool {
        m.starred == true || m.done == true || m.forwarded == true
            || (m.from_me && m.receipt_status != "failed")
    }

    /// WhatsApp-familiar marks: ✓ sent · ✓✓ delivered · accent ✓✓ read.
    /// Read gets color AND a distinct position at line end (not shape alone).
    private static func receiptRun(_ m: Message, fontSize: Double) -> AttributedString {
        let mark: String
        switch m.receipt_status {
        case "delivered", "read": mark = "✓✓"
        case "pending": mark = "…"
        default: mark = "✓" // sent
        }
        var run = AttributedString("\u{00A0}\u{00A0}" + mark)
        run.foregroundColor = m.receipt_status == "read" ? readColor : Color.secondary
        run.font = .system(size: fontSize - 1.5, design: .monospaced)
        return run
    }

    /// Text format applied on top of mention-styled runs (fix companion).
    private static func applyFormat(_ style: WAStyle, to s: inout AttributedString, fontSize: Double) {
        if !style.isDisjoint(with: [.bold, .italic, .mono]) {
            let font = Font.system(size: fontSize, weight: style.contains(.bold) ? .bold : .regular,
                                   design: .monospaced)
            s.font = style.contains(.italic) ? font.italic() : font
        }
        if style.contains(.strike) { s.strikethroughStyle = .single }
        if style.contains(.mono) {
            // Inline code must be distinguishable from plain text
            // (both are monospaced here) — a flat wash, no card.
            s.backgroundColor = Color.primary.opacity(0.07)
        }
    }

    private static let starColor = Color(red: 0.98, green: 0.80, blue: 0.25)
    private static let doneColor = Color(red: 0.45, green: 0.82, blue: 0.50)
    private static let linkColor = Color(red: 0.35, green: 0.65, blue: 0.95)
    private static let mentionColor = Color(red: 0.35, green: 0.65, blue: 0.95)
    private static let readColor = Color(red: 0.35, green: 0.65, blue: 0.95)

    /// Body text for the line. Media kinds render NO bracket placeholder:
    /// the row's MediaBubble already shows a thumbnail or a kind/size/file
    /// button — "[image]"/"[file: x]" above it was pure duplication. Captions
    /// still render as the line itself.
    private static func bodyText(_ m: Message) -> String {
        if m.revoked { return "" }
        switch m.kind {
        case "image", "video":
            return (m.text ?? "").trimmingCharacters(in: .whitespaces)
        case "document":
            // Some clients repeat the file name as the caption; the media
            // button already shows it.
            let caption = (m.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return caption == m.media?.filename ? "" : caption
        case "audio", "sticker":
            return ""
        default: return m.text ?? ""
        }
    }

}
