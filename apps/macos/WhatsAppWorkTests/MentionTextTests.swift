import XCTest
@testable import WhatsAppWork

final class MentionTextTests: XCTestCase {
    private func tokens(_ text: String, labels: [String]) -> [String] {
        MentionTokenMatcher.matchedRanges(text: text, labels: labels).map { String(text[$0]) }
    }

    func testWholeWordBoundariesOnly() {
        // "@Ann" standalone matches; the "@Ann" inside "@Anna" and after
        // "x" do not.
        XCTAssertEqual(tokens("hi @Ann and @Anna and x@Ann", labels: ["Ann"]), ["@Ann"])
    }

    func testStartAndEndBoundaries() {
        XCTAssertEqual(tokens("@Ann", labels: ["Ann"]), ["@Ann"])
        XCTAssertEqual(tokens("see @Ann", labels: ["Ann"]), ["@Ann"])
    }

    func testMultipleLabelsAndMultipleOccurrences() {
        XCTAssertEqual(tokens("@Ann tell @Bob", labels: ["Ann", "Bob"]), ["@Ann", "@Bob"])
        XCTAssertEqual(tokens("@Ann … @Ann", labels: ["Ann"]), ["@Ann", "@Ann"])
    }

    func testUnresolvedTokensNeverMatch() {
        XCTAssertEqual(tokens("@ghost hello", labels: ["Ann"]), [])
        XCTAssertEqual(tokens("@Ann hello", labels: []), [])
    }
}

/// Wire rewrite: whole-token digit replacement in every group — the exact
/// case that corrupted on receivers ("@Sample Contact" → "@Sample Contact Contact")
/// when a word-boundary fallback ate only the first word of a multi-word
/// label.
final class WireMentionTextTests: XCTestCase {
    private let group = "120363000000000001@g.us"
    private let sample = "254700000002@s.whatsapp.net"

    private func member(_ jid: String, lid: String? = nil) -> APIClient.GroupMember {
        APIClient.GroupMember(jid: jid, display_name: nil, role: "member", lid: lid)
    }

    func testMultiWordLabelReplacedWholeInNonLIDGroup() {
        // Member HAS a lid twin, but a non-LID group sends the PN mention
        // (core pass-through) — the token must carry PN digits or WhatsApp
        // renders it as plain text (digits ≠ MentionedJID never binds).
        let out = AppState.wireMentionText(
            "@Sample Contact any update?", chat: group, mentioned: [sample],
            targets: [sample: "Sample Contact"], members: [member(sample, lid: "999000111222333@lid")])
        XCTAssertEqual(out, "@254700000002 any update?")
    }

    func testLIDSpaceMemberUsesLIDDigits() {
        let lidGroup = "254700000009-1234567890@g.us"
        let out = AppState.wireMentionText(
            "@Sample Contact x", chat: lidGroup, mentioned: [sample],
            targets: [sample: "Sample Contact"], members: [member(sample, lid: "999000111222333@lid")])
        XCTAssertEqual(out, "@999000111222333 x")
    }

    private let ann = "254700000001@s.whatsapp.net"

    func testShorterNameInsideALongerOneIsNotMentioned() {
        let targets = [ann: "Ann", sample: "Ann Lee"]
        let tokens = MentionTokenMatcher.tokens(in: "@Ann Lee and @Ann", targets: targets)
        XCTAssertEqual(tokens.map(\.jids), [[sample], [ann]])
        XCTAssertEqual(MentionTokenMatcher.tokens(in: "@Ann Lee", targets: targets).map(\.jids), [[sample]])
        let out = AppState.wireMentionText(
            "@Ann Lee and @Ann", chat: group, mentioned: [ann, sample],
            targets: targets, members: [member(ann), member(sample)])
        XCTAssertEqual(out, "@254700000002 and @254700000001")
    }

    func testEveryOccurrenceIsRewritten() {
        let out = AppState.wireMentionText(
            "@Ann, @Ann?", chat: group, mentioned: [ann],
            targets: [ann: "Ann"], members: [member(ann)])
        XCTAssertEqual(out, "@254700000001, @254700000001?")
    }

    func testPeopleSharingALabelTakeOneTokenEach() {
        let targets = [ann: "Ann", sample: "Ann"]
        XCTAssertEqual(MentionTokenMatcher.tokens(in: "@Ann @Ann", targets: targets).map(\.jids), [[ann], [sample]])
        XCTAssertEqual(MentionTokenMatcher.tokens(in: "@Ann", targets: targets).map(\.jids), [[ann, sample]])
    }

    func testDirectChatUntouched() {
        let out = AppState.wireMentionText(
            "@Sample Contact x", chat: sample, mentioned: [sample],
            targets: [sample: "Sample Contact"], members: [member(sample)])
        XCTAssertEqual(out, "@Sample Contact x")
    }

    func testRosterMissKeepsLabel() {
        let out = AppState.wireMentionText(
            "@Sample Contact x", chat: group, mentioned: [sample],
            targets: [sample: "Sample Contact"], members: [])
        XCTAssertEqual(out, "@Sample Contact x")
    }

    func testLongerWordSuffixNotReplaced() {
        let out = AppState.wireMentionText(
            "@Anna hi", chat: group, mentioned: [sample],
            targets: [sample: "Ann"], members: [member(sample)])
        XCTAssertEqual(out, "@Anna hi")
    }
}
