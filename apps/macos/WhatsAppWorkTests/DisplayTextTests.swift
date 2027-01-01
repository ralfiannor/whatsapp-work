import XCTest
@testable import WhatsAppWork

final class DisplayTextTests: XCTestCase {
    private let calendar = Calendar.current

    /// Wednesday 17 June 2026, 14:30 local time.
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 6, day: 17, hour: 14, minute: 30))!
    }

    private func stamp(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 5) -> Int64 {
        let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        return Int64(date.timeIntervalSince1970)
    }

    func testListDatesGetCoarserWithAge() {
        XCTAssertEqual(DisplayDate.list(0, now: now), "")
        XCTAssertEqual(DisplayDate.list(stamp(2026, 6, 17), now: now), "09:05")
        XCTAssertEqual(DisplayDate.list(stamp(2026, 6, 16, 23, 59), now: now), "Yesterday")
        XCTAssertEqual(DisplayDate.list(stamp(2026, 6, 15), now: now), "Mon")
        XCTAssertEqual(DisplayDate.list(stamp(2026, 6, 11), now: now), "Thu")
        XCTAssertEqual(DisplayDate.list(stamp(2026, 6, 10), now: now), "10 Jun",
                       "a week ago must not look like today's weekday")
        XCTAssertEqual(DisplayDate.list(stamp(2025, 11, 27), now: now), "27 Nov 2025")
    }

    func testAfternoonTimesAreNotTwelveHour() {
        XCTAssertEqual(DisplayDate.time(stamp(2026, 6, 17, 21, 7)), "21:07")
    }

    func testDayDividersCarryTheYearOnlyWhenItDiffers() {
        XCTAssertEqual(DisplayDate.day(stamp(2026, 6, 17), now: now), "Today")
        XCTAssertEqual(DisplayDate.day(stamp(2026, 6, 16), now: now), "Yesterday")
        XCTAssertEqual(DisplayDate.day(stamp(2026, 6, 15), now: now), "Mon 15 Jun")
        XCTAssertEqual(DisplayDate.day(stamp(2025, 12, 31), now: now), "Wed 31 Dec 2025")
    }

    func testUpcomingNamesTheDay() {
        XCTAssertEqual(DisplayDate.upcoming(stamp(2026, 6, 17, 15, 30), now: now), "15:30")
        XCTAssertEqual(DisplayDate.upcoming(stamp(2026, 6, 18, 9, 0), now: now), "tomorrow 09:00")
        XCTAssertEqual(DisplayDate.upcoming(stamp(2026, 6, 20, 9, 0), now: now), "Sat 09:00")
        XCTAssertEqual(DisplayDate.upcoming(stamp(2026, 6, 24, 14, 30), now: now), "24 Jun 14:30")
    }

    func testMediaLabelsMatchTheCoresPreviews() {
        XCTAssertEqual(MediaText.label(kind: "image"), "Photo")
        XCTAssertEqual(MediaText.label(kind: "audio"), "Audio message")
        XCTAssertEqual(MediaText.label(kind: "document"), "Document")
        XCTAssertEqual(MediaText.label(kind: "document", filename: "plan.pdf"), "plan.pdf")
    }

    func testDurations() {
        XCTAssertEqual(MediaText.duration(milliseconds: nil), "")
        XCTAssertEqual(MediaText.duration(milliseconds: 0), "")
        XCTAssertEqual(MediaText.duration(milliseconds: 7_200), "0:07")
        XCTAssertEqual(MediaText.duration(milliseconds: 125_000), "2:05")
        XCTAssertEqual(MediaText.duration(milliseconds: 3_723_000), "1:02:03")
    }

    func testPictureBoxKeepsTheAspectRatio() {
        let box = CGSize(width: 220, height: 200)
        XCTAssertEqual(MediaText.fittedSize(width: 1280, height: 960, in: box), CGSize(width: 220, height: 165))
        XCTAssertEqual(MediaText.fittedSize(width: 600, height: 1200, in: box), CGSize(width: 100, height: 200))
        XCTAssertEqual(MediaText.fittedSize(width: nil, height: nil, in: box), CGSize(width: 160, height: 160))
        // The size comes from the sender: an extreme one must stay clickable.
        XCTAssertEqual(MediaText.fittedSize(width: 10_000, height: 1, in: box), CGSize(width: 220, height: 24))
    }

    func testPhoneQueryNeedsACountryCode() {
        XCTAssertEqual(PhoneQuery.digits(in: "+254 700-000-001"), "254700000001")
        XCTAssertEqual(PhoneQuery.digits(in: "254700000001"), "254700000001")
        XCTAssertNil(PhoneQuery.digits(in: "0700000001"))
        XCTAssertNil(PhoneQuery.digits(in: "4821"))
        XCTAssertNil(PhoneQuery.digits(in: "ticket 254700000001"))
        XCTAssertNil(PhoneQuery.digits(in: "254+700000001"))
    }

    func testMentionQueryAcceptsNamesInAnyScript() {
        XCTAssertEqual(MentionQuery.prefix(in: "Hi @"), "")
        XCTAssertEqual(MentionQuery.prefix(in: "@José"), "José")
        XCTAssertEqual(MentionQuery.prefix(in: "see @Дарья"), "Дарья")
        XCTAssertNil(MentionQuery.prefix(in: "me@example"))
        XCTAssertNil(MentionQuery.prefix(in: "@Ann done"))
    }

    func testCompletingAMentionKeepsWhatStandsBeforeIt() {
        XCTAssertEqual(MentionQuery.completed("@an", with: "Ann Lee"), "@Ann Lee ")
        XCTAssertEqual(MentionQuery.completed("Thanks @", with: "Ann Lee"), "Thanks @Ann Lee ")
        XCTAssertEqual(MentionQuery.completed("First line\n@an", with: "Ann Lee"), "First line\n@Ann Lee ",
                       "a mention on a new line must not join the lines")
        XCTAssertNil(MentionQuery.completed("no mention", with: "Ann Lee"))
    }

    func testMentionSuggestionsPutNamesStartingWithTheTextFirst() {
        let names = ["Hanna Berg", "Dana Cole", "Ivana Diaz", "Joanna Ek", "Susan Fox", "Milan Gray",
                     "Ann Lee", "Mary-Ann Hill", "José Ana"]
        XCTAssertEqual(MentionQuery.matches("an", in: names).map { names[$0] },
                       ["Ann Lee", "Mary-Ann Hill", "José Ana", "Hanna Berg", "Dana Cole", "Ivana Diaz"])
        XCTAssertEqual(MentionQuery.matches("jose", in: names).map { names[$0] }, ["José Ana"])
        XCTAssertEqual(MentionQuery.matches("", in: names), Array(0..<6))
        XCTAssertEqual(MentionQuery.matches("xyz", in: names), [])
    }

    @MainActor
    func testSnoozeChoiceNamesTheDayItMeans() throws {
        let calendar = Calendar.current
        let noon = try XCTUnwrap(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        let early = try XCTUnwrap(calendar.date(bySettingHour: 7, minute: 30, second: 0, of: Date()))
        XCTAssertEqual(SnoozeOption.all(at: noon).map(\.title), ["1 Hour", "Tomorrow at 09:00", "Next Week"])
        XCTAssertEqual(SnoozeOption.all(at: early).map(\.title), ["1 Hour", "Today at 09:00", "Next Week"])
        XCTAssertEqual(SnoozeOption.all(at: early).map(\.label), ["1 hour", "today 09:00", "next week"])
    }

    func testSnippetBoldsMatchesAndNothingElse() {
        let text = SearchSnippet.attributed("call ⟪Ann⟫ *now* or see [here](https://example.com) ⟪Ann⟫")
        XCTAssertEqual(String(text.characters), "call Ann *now* or see [here](https://example.com) Ann")
        let bold = text.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(text[$0.range].characters) }.filter { !$0.isEmpty }
        XCTAssertEqual(bold, ["Ann", "Ann"])
        XCTAssertEqual(String(SearchSnippet.attributed("cut ⟪of").characters), "cut of")
    }

    func testNameListIsCapped() {
        XCTAssertEqual(NameList.text(["You", "Ann"]), "You, Ann")
        XCTAssertEqual(NameList.text(["A", "B", "C", "D"], limit: 2), "A, B and 2 more")
    }

    func testTextSizeStaysInRange() {
        XCTAssertEqual(TranscriptTextSize.bigger(20), TranscriptTextSize.range.upperBound)
        XCTAssertEqual(TranscriptTextSize.smaller(11), TranscriptTextSize.range.lowerBound)
        XCTAssertEqual(TranscriptTextSize.smaller(TranscriptTextSize.bigger(TranscriptTextSize.standard)),
                       TranscriptTextSize.standard)
    }
}

/// Nicks carry meaning: who wrote this. WCAG asks 4.5:1 for text this size.
final class IRCPaletteTests: XCTestCase {
    func testNicksAreReadableOnEveryDarkSurface() {
        let transcript: IRCPalette.RGB = (0.12, 0.12, 0.12)
        let sidebar: IRCPalette.RGB = (0.22, 0.22, 0.22)
        for color in IRCPalette.nicks + [IRCPalette.own] {
            for surface in [transcript, sidebar] {
                XCTAssertGreaterThanOrEqual(contrast(color, surface), 4.5, "\(color) on \(surface)")
            }
        }
    }

    private func contrast(_ a: IRCPalette.RGB, _ b: IRCPalette.RGB) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func luminance(_ c: IRCPalette.RGB) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
    }
}
