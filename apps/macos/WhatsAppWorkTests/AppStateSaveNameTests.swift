import XCTest
@testable import WhatsAppWork

final class AppStateSaveNameTests: XCTestCase {
    func testStoredFilenameWins() {
        XCTAssertEqual(
            AppState.suggestedSaveName(filename: "report.pdf", kind: "document", mime: "application/pdf", rowID: 7),
            "report.pdf")
    }

    func testMissingFilenameDerivesKindRowIDAndMIMEExtension() {
        XCTAssertEqual(
            AppState.suggestedSaveName(filename: nil, kind: "image", mime: "image/jpeg", rowID: 42),
            "Image-42.jpg")
    }

    func testPathSeparatorsAreSanitized() {
        XCTAssertEqual(
            AppState.suggestedSaveName(filename: "a/b.png", kind: "image", mime: "image/png", rowID: 1),
            "a_b.png")
    }

    func testUnknownMIMEFallsBackToBin() {
        XCTAssertEqual(
            AppState.suggestedSaveName(filename: nil, kind: "document", mime: "x-widget/nothing", rowID: 3),
            "Document-3.bin")
    }

    /// Shown as "invoicednammoc.pdf" with the override left in.
    func testDirectionOverridesAreRemovedFromNames() {
        let name = "invoice\u{202E}fdp.command"
        XCTAssertEqual(
            AppState.suggestedSaveName(filename: name, kind: "document", mime: "application/pdf", rowID: 1),
            "invoicefdp.command")
        XCTAssertEqual(MediaText.label(kind: "document", filename: name), "invoicefdp.command")
        XCTAssertEqual(MediaText.label(kind: "document", filename: "\u{2066}\u{2069}"), "Document")
        XCTAssertEqual(MediaText.plainName("👩‍💻 عرض.pdf"), "👩‍💻 عرض.pdf")
    }

    #if canImport(Darwin)
    /// Without the mark macOS opens an app or a script without a question.
    func testReceivedFileIsMarkedAsDownloaded() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("received-\(UUID()).command")
        defer { try? FileManager.default.removeItem(at: file) }
        try AppState.writeReceivedFile(Data("echo hi".utf8), to: file)
        let mark = try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        XCTAssertEqual(mark?[kLSQuarantineAgentNameKey as String] as? String, "WhatsApp Work")
    }
    #endif
}
