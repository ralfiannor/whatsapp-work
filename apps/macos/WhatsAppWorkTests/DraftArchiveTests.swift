import XCTest
@testable import WhatsAppWork

final class DraftArchiveTests: XCTestCase {
    private let chat = "254700000001@s.whatsapp.net"
    private let group = "120363000000000001@g.us"
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    @MainActor
    func testUnsentDraftsSurviveAQuit() throws {
        let url = folder.appendingPathComponent("App/drafts.json")
        let file = folder.appendingPathComponent("report.pdf")
        try Data([1]).write(to: file)
        let before = AppState(dockBadgeSink: { _ in })
        before.draftStore = [chat: "half a sentence", group: "hi @Ann", "254700000002@s.whatsapp.net": ""]
        before.mentionTargetStore = [group: ["254700000009@s.whatsapp.net": "Ann"]]
        before.stagedFiles = [chat: [file, folder.appendingPathComponent("gone.pdf")]]
        try before.draftArchive().save(to: url)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.int16Value, 0o600)

        let after = AppState(dockBadgeSink: { _ in })
        after.restoreDrafts(try XCTUnwrap(DraftArchive.take(from: url)))
        XCTAssertEqual(after.draftStore, [chat: "half a sentence", group: "hi @Ann"])
        XCTAssertEqual(after.mentionTargetStore, before.mentionTargetStore)
        XCTAssertEqual(after.stagedFiles[chat]?.map(\.path), [file.path], "a file that is gone is not offered")
        XCTAssertNil(DraftArchive.take(from: url), "read once")
    }

    func testNothingToKeepRemovesAnOldArchive() throws {
        let url = folder.appendingPathComponent("drafts.json")
        try DraftArchive(drafts: [chat: "old"]).save(to: url)
        try DraftArchive().save(to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testQuitWarningNamesWhatIsLost() {
        XCTAssertNil(QuitWarning.text(messages: 0, sendingFile: false))
        XCTAssertEqual(QuitWarning.text(messages: 1, sendingFile: false),
                       "One message has not been sent. Quitting deletes it.")
        XCTAssertEqual(QuitWarning.text(messages: 2, sendingFile: true),
                       "2 messages have not been sent. Quitting deletes them.\nA file is still being sent.")
        XCTAssertNotNil(QuitWarning.text(messages: 0, sendingFile: false, syncing: true))
    }
}
