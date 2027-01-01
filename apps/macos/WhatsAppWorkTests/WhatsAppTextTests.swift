import XCTest
@testable import WhatsAppWork

@MainActor
final class WhatsAppTextTests: XCTestCase {
    func testMarkersFormatTextTheyHug() {
        XCTAssertEqual(parseWhatsApp("a *b c* _d_ ~e~ `f`"), [
            .plain("a "), .bold("b c"), .plain(" "), .italic("d"), .plain(" "),
            .strike("e"), .plain(" "), .mono("f"),
        ])
        XCTAssertEqual(parseWhatsApp("(*ok*)!"), [.plain("("), .bold("ok"), .plain(")!")])
    }

    func testMarkersInsideWordsAndLooseOnesStayLiteral() {
        for text in ["snake_case_name", "2*3*4", "2 * 3 * 4", "* one\n* two", "~ 5 ~", "**", "a_b _c", "5 ` 6"] {
            XCTAssertEqual(parseWhatsApp(text), [.plain(text)], text)
        }
    }

    func testMarkersDoNotReachAcrossLines() {
        XCTAssertEqual(parseWhatsApp("*open\nclose*"), [.plain("*open\nclose*")])
        XCTAssertEqual(parseWhatsApp("*open\n*done*"), [.plain("*open\n"), .bold("done")])
    }

    func testLinksKeepTheirMarkers() {
        let url = "https://example.com/_docs_/a_b*c*?x=~1~"
        XCTAssertEqual(parseWhatsApp("see \(url) _now_"), [.plain("see \(url) "), .italic("now")])
        XCTAssertEqual(parseWhatsApp("*https://example.com/a_b*"), [.bold("https://example.com/a_b")])
    }

    func testCodeFenceSpansLinesAndKeepsMarkers() {
        XCTAssertEqual(parseWhatsApp("run\n```\nls *.go\ncd _x_\n```"),
                       [.plain("run\n"), .mono("ls *.go\ncd _x_")])
        XCTAssertEqual(parseWhatsApp("``` never closed"), [.plain("``` never closed")])
    }

    /// Lone markers must not make every later one rescan the line.
    func testManyUnclosedMarkersStayFast() {
        let text = String(repeating: "*a _b ~c `d ", count: 4_000)
        let start = Date()
        XCTAssertEqual(parseWhatsApp(text), [.plain(text)])
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    // MARK: mentions

    private let names = [
        "254700000001@s.whatsapp.net": "Ann",
        "6285000000001@s.whatsapp.net": "Budi",
        "999000111222333@lid": "Cici",
    ]

    private func resolve(_ text: String, _ mentioned: [String]) -> String? {
        IRCLineText.resolvingMentions(in: text, mentioned: mentioned) { names[$0] ?? "+?" }
    }

    func testMentionTokensPairByNumberNotByListOrder() {
        XCTAssertEqual(
            resolve("@254700000001 ask @6285000000001",
                    ["6285000000001@s.whatsapp.net", "254700000001@s.whatsapp.net"]),
            "@Ann ask @Budi")
    }

    func testTokenInTheOtherIdentityFormFallsBackToPosition() {
        // "@170000000000001" is Budi's LID; the list carries the phone JID.
        XCTAssertEqual(
            resolve("@999000111222333 and @170000000000001",
                    ["6285000000001@s.whatsapp.net", "999000111222333@lid"]),
            "@Cici and @Budi")
    }

    func testNumberThatIsNobodyStaysAsTyped() {
        XCTAssertNil(resolve("order @1234567", []))
        XCTAssertEqual(resolve("@254700000001 order @1234567", ["254700000001@s.whatsapp.net"]),
                       "@Ann order @1234567")
    }

    func testDocumentCaptionIsShownUnlessItRepeatsTheFileName() {
        func line(caption: String) -> String {
            let media = MessageMedia(id: "1", kind: "document", mime: "application/pdf", size: 1,
                                     filename: "quote.pdf", state: "downloaded", local_path: nil)
            let row = Message(id: 1, message_id: "m1", chat_jid: "254700000001@s.whatsapp.net",
                              sender_jid: "254700000001@s.whatsapp.net", from_me: false, timestamp: 1,
                              kind: "document", text: caption, reply_to_id: nil, reply_to_sender: nil,
                              quoted_text: nil, has_mention: false, receipt_status: nil, revoked: false,
                              forwarded: nil, edited_ts: nil, raw_kind: nil, media: media, reactions: nil)
            return String(IRCLineText.render(message: row, ownPart: "").characters)
        }
        XCTAssertEqual(line(caption: "Please check page 2"), "Please check page 2")
        XCTAssertEqual(line(caption: "quote.pdf"), "")
    }

    func testMarksStayOnTheLineOfTheLastWord() {
        var row = Message(id: 1, message_id: "m1", chat_jid: "254700000001@s.whatsapp.net",
                          sender_jid: "254700000099@s.whatsapp.net", from_me: true, timestamp: 1,
                          kind: "text", text: "On it", has_mention: false, receipt_status: "delivered",
                          revoked: false)
        row.starred = true
        row.done = true
        let line = String(IRCLineText.render(message: row, ownPart: "").characters)
        XCTAssertEqual(line, "On it\u{00A0}\u{00A0}★\u{00A0}\u{00A0}✓\u{00A0}done\u{00A0}\u{00A0}✓✓")
    }

    func testBarePhotoHasNoTextLine() {
        var row = Message(id: 1, message_id: "m1", chat_jid: "254700000001@s.whatsapp.net",
                          sender_jid: "254700000001@s.whatsapp.net", from_me: false, timestamp: 1,
                          kind: "image", text: nil, has_mention: false, receipt_status: nil, revoked: false)
        XCTAssertFalse(IRCLineText.hasText(row))
        XCTAssertFalse(IRCLineText.hasMarks(row))
        row.starred = true
        XCTAssertTrue(IRCLineText.hasMarks(row))
        row.text = "the new office"
        XCTAssertTrue(IRCLineText.hasText(row))
        row.text = nil
        row.revoked = true
        XCTAssertTrue(IRCLineText.hasText(row), "a deleted photo still says so")
    }

    func testPreviewsDropTheMarksAndNothingElse() {
        XCTAssertEqual(plainWhatsAppText("*Reminder:* run `cleanup_jobs` _*today*_"),
                       "Reminder: run cleanup_jobs today")
        for literal in ["2 * 3 * 4", "snake_case_name", "https://example.com/a_b_c", "*cut off prev", "plain"] {
            XCTAssertEqual(plainWhatsAppText(literal), literal)
        }
    }

    func testFormatsCombine() {
        XCTAssertEqual(styledWhatsAppRuns("a *b _c ~d~_* `*e*`"), [
            WARun(text: "a ", style: []), WARun(text: "b ", style: .bold),
            WARun(text: "c ", style: [.bold, .italic]), WARun(text: "d", style: [.bold, .italic, .strike]),
            WARun(text: " ", style: []), WARun(text: "*e*", style: .mono),
        ])
        XCTAssertEqual(styledWhatsAppRuns("*https://example.com/_a_*"),
                       [WARun(text: "https://example.com/_a_", style: .bold)])
    }

    #if canImport(Darwin)
    /// Anybody can send a message; a click must not mount a server or run a
    /// shortcut.
    func testOnlyPagesMailAndChatsAreLinks() {
        func links(_ text: String) -> [String] {
            IRCLineText.linkPieces(text).compactMap { $0.1?.scheme }
        }
        XCTAssertEqual(links("see https://example.com and mail info@example.com"), ["https", "mailto"])
        XCTAssertEqual(links("whatsapp://send?phone=254700000001"), ["whatsapp"])
        for text in ["smb://example.com/share", "file:///etc/hosts", "shortcuts://run-shortcut?name=x"] {
            XCTAssertEqual(links(text), [], text)
        }
    }
    #endif
}
