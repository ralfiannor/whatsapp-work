import AppKit
import SwiftUI
import XCTest
@testable import WhatsAppWork

/// Renders the real views with fictional data into PNG files, so layout,
/// contrast and wording can be reviewed without a linked account. CI uploads
/// them as the `ui-snapshots` artifact. Nothing is compared: the pictures are
/// for a person to look at.
///
/// Skipped unless `WW_UI_SNAPSHOTS` names an output folder:
///
///     TEST_RUNNER_WW_UI_SNAPSHOTS=/tmp/ui xcodebuild test -scheme WhatsAppWork …
@MainActor
final class UISnapshotTests: XCTestCase {
    private static let regular = NSSize(width: 1180, height: 740)
    private static let minimum = NSSize(width: 900, height: 560)

    func testRenderScreens() async throws {
        guard let path = ProcessInfo.processInfo.environment["WW_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set WW_UI_SNAPSHOTS to an output folder to render the screens")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSApp.activate(ignoringOtherApps: true)

        try await renderLogin(into: folder)
        try await renderConversations(into: folder)
        try await renderComposer(into: folder)
        try await renderSidebar(into: folder)
        try await renderPanels(into: folder)
    }

    /// Main-thread cost of the transcript, for comparing two revisions on the
    /// same kind of machine: opening a full window of rows, and applying one
    /// more message to it. Printed, not asserted — CI machines vary up to
    /// twofold, so "machine" times fixed text layout on the same one: compare
    /// two runs by their ratio to it.
    func testMeasureTranscript() async throws {
        guard ProcessInfo.processInfo.environment["WW_UI_SNAPSHOTS"]?.isEmpty == false else {
            throw XCTSkip("Set WW_UI_SNAPSHOTS to measure the transcript")
        }
        let state = try await openState(chat: Fixture.group)
        let rows = Fixture.manyMessages(300)
        let window = makeWindow(NSHostingView(rootView: RootView().environmentObject(state)), size: Self.regular)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .seconds(1))

        func cost(_ change: () -> Void) -> Double {
            let start = CFAbsoluteTimeGetCurrent()
            change()
            // Two passes: SwiftUI commits the change, then List lays out rows.
            for _ in 0..<2 {
                RunLoop.main.run(until: Date())
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            return (CFAbsoluteTimeGetCurrent() - start) * 1_000
        }
        let sample = NSAttributedString(
            string: String(repeating: "words that wrap over the line ", count: 40),
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)])
        var machine: [Double] = []
        var open: [Double] = []
        var append: [Double] = []
        for round in 0..<12 {
            machine.append(cost {
                for width in 200..<300 {
                    _ = sample.boundingRect(with: NSSize(width: width, height: 10_000),
                                            options: [.usesLineFragmentOrigin])
                }
            })
            _ = cost { state.messagesByChat[Fixture.group] = [] }
            open.append(cost { state.messagesByChat[Fixture.group] = Array(rows.prefix(200)) })
            for extra in 0..<5 {
                let index = 200 + (round * 5 + extra) % 100
                append.append(cost { state.messagesByChat[Fixture.group]?.append(rows[index]) })
            }
        }
        window.close()
        func median(_ values: [Double]) -> String { String(format: "%.1f ms", values.sorted()[values.count / 2]) }
        print("WW-MEASURE open 200 rows: \(median(open)) · append 1 row: \(median(append)) · "
              + "machine: \(median(machine))")
    }

    /// Where the transcript stands after the things that used to move it.
    /// Needs a real window and List, so it runs with the snapshots.
    func testTranscriptKeepsItsPlace() async throws {
        guard ProcessInfo.processInfo.environment["WW_UI_SNAPSHOTS"]?.isEmpty == false else {
            throw XCTSkip("Set WW_UI_SNAPSHOTS to test the transcript in a window")
        }
        let state = try await openState(chat: Fixture.group)
        state.messagesByChat[Fixture.group] = Fixture.manyMessages(120)
        let window = makeWindow(NSHostingView(rootView: RootView().environmentObject(state)), size: Self.regular)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .seconds(1.5))
        let clip = try XCTUnwrap(Self.transcriptClip(in: window), "no transcript scroll view")
        func belowViewport() -> CGFloat { (clip.documentView?.frame.height ?? 0) - clip.bounds.maxY }

        XCTAssertLessThan(belowViewport(), 40, "a chat opens on its latest message")

        state.messagesByChat[Fixture.group]?.append(Fixture.lateMessage)
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertLessThan(belowViewport(), 40, "at the end, a new message is followed")

        let shortViewport = clip.bounds.height
        state.setReply(Fixture.lateMessage, for: Fixture.group)
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertLessThan(clip.bounds.height, shortViewport, "the reply banner takes room")
        XCTAssertLessThan(belowViewport(), 40, "the message being answered stays in sight")

        window.setContentSize(Self.minimum)
        try await Task.sleep(for: .seconds(1))
        XCTAssertLessThan(belowViewport(), 40, "a narrower window wraps the rows again and keeps the end")

        let height = clip.documentView?.frame.height ?? 0
        let last = try XCTUnwrap(state.messagesByChat[Fixture.group]?.indices.last)
        state.messagesByChat[Fixture.group]?[last].text = String(repeating: "One more line.\n", count: 12)
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertGreaterThan(clip.documentView?.frame.height ?? 0, height + 100, "the last row grew")
        XCTAssertLessThan(belowViewport(), 40, "a row that grows at the end stays in sight")

        UserDefaults.standard.set(16.5, forKey: TranscriptTextSize.key)
        defer { UserDefaults.standard.removeObject(forKey: TranscriptTextSize.key) }
        try await Task.sleep(for: .seconds(1))
        XCTAssertLessThan(belowViewport(), 40, "larger text keeps the end in sight")
        UserDefaults.standard.removeObject(forKey: TranscriptTextSize.key)
        try await Task.sleep(for: .seconds(1))
        XCTAssertLessThan(belowViewport(), 40, "and so does the standard size again")

        // The composer shrinks in the same turn: that must not undo the jump.
        state.clearReply(for: Fixture.group)
        state.pendingAnchor = .init(chatJID: Fixture.group, messageID: "FIXTURE10040")
        state.messagesByChat[Fixture.group]?.removeFirst()
        try await Task.sleep(for: .seconds(0.8))
        XCTAssertGreaterThan(belowViewport(), 500, "jumped to an older message")
        let probe = try XCTUnwrap(Self.views(TopPagingMonitor.ProbeView.self, in: window).first)
        let bridge = try XCTUnwrap(probe.bridge)
        XCTAssertFalse(probe.atBottom, "the monitor saw the reader leave the end")
        XCTAssertTrue(bridge.isReadingHistory, "the jump button shows")
        XCTAssertNil(bridge.seenThrough, "and nothing new waits below")
        let place = clip.bounds.minY
        let moves = ScrollTrace(clip)
        state.messagesByChat[Fixture.group]?.append(Fixture.laterMessage)
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(clip.bounds.minY, place, accuracy: 2,
                       "reading history, a new message moves nothing. Moved by:\n" + moves.report)
        XCTAssertEqual(bridge.seenThrough, Fixture.lateMessage.id, "the button counts from the last one seen")
        XCTAssertEqual(NewMessagesBelow.count(after: bridge.seenThrough,
                                              in: state.messagesByChat[Fixture.group] ?? []), 1)

        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + belowViewport()))
        try await Task.sleep(for: .seconds(0.4))
        XCTAssertTrue(probe.atBottom, "the monitor saw the reader come back")
        XCTAssertFalse(bridge.isReadingHistory)
        XCTAssertNil(bridge.seenThrough)
        state.messagesByChat[Fixture.group]?.append(Fixture.latestMessage)
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertLessThan(belowViewport(), 40, "back at the end, new messages are followed again")
    }

    /// A closed window must not count as there, and a shown one must: menu
    /// items and notifications would do nothing, or open a second one.
    func testMainWindowIsKnownWhileItIsOpen() throws {
        let window = makeWindow(NSHostingView(rootView: Color.clear.background(MainWindowReader())), size: Self.minimum)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(MainWindow.window === window)
        window.close()
        XCTAssertNil(MainWindow.window)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertTrue(MainWindow.window === window, "SwiftUI brought the same window back")
        window.close()
    }

    /// Real clicks on an inbox row: its text opens the chat, its buttons do
    /// not (they once did both, and Done sent read receipts).
    func testInboxDoneDoesNotOpenTheChat() async throws {
        guard ProcessInfo.processInfo.environment["WW_UI_SNAPSHOTS"]?.isEmpty == false else {
            throw XCTSkip("Set WW_UI_SNAPSHOTS to click in a window")
        }
        let state = try await openState(chat: nil)
        state.showInbox()
        await state.refreshInbox()
        let window = makeWindow(NSHostingView(rootView: RootView().environmentObject(state)), size: Self.regular)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .seconds(1.2))

        // Positions in 32-inbox.png; skipped, not failed, when they move.
        try await click(window, x: 246, fromTop: 127)
        guard state.toast != nil else { throw XCTSkip("Done is not where 32-inbox.png had it") }
        XCTAssertNil(state.selectedChat, "Done must not open the chat")
        try await click(window, x: 90, fromTop: 128)
        XCTAssertEqual(state.selectedChat, Fixture.group, "the text opens it")
        XCTAssertTrue(state.composerFieldFocused, "typing goes to the reply, not to the list's D and S keys")
    }

    private func click(_ window: NSWindow, x: CGFloat, fromTop y: CGFloat) async throws {
        let height = window.contentView?.bounds.height ?? 0
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: height - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        // A List tracks the mouse in its own loop: the release must be queued
        // before the press is delivered.
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        window.sendEvent(try event(.leftMouseDown))
        try await Task.sleep(for: .seconds(0.8))
    }

    /// The transcript's clip view: the largest scroll view in the window.
    private static func transcriptClip(in window: NSWindow) -> NSClipView? {
        views(NSScrollView.self, in: window)
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }?.contentView
    }

    private static func views<V: NSView>(_ type: V.Type, in window: NSWindow) -> [V] {
        var found: [V] = []
        var stack = [window.contentView].compactMap { $0 }
        while let view = stack.popLast() {
            if let match = view as? V { found.append(match) }
            stack.append(contentsOf: view.subviews)
        }
        return found
    }

    // MARK: scenes

    private func renderLogin(into folder: URL) async throws {
        let linking = makeState()
        linking.screen = .login
        linking.connectionState = "linking"
        linking.qrCode = "FICTIONAL-QR-FOR-SNAPSHOTS-ONLY"
        try await render("01-login-qr", RootView().environmentObject(linking), into: folder)

        let connecting = makeState()
        connecting.screen = .login
        connecting.connectionState = "connecting"
        try await render("02-login-connecting", RootView().environmentObject(connecting), into: folder)
    }

    private func renderConversations(into folder: URL) async throws {
        let group = try await openState(chat: Fixture.group)
        try await render("10-group", RootView().environmentObject(group), into: folder)
        group.profileRequest = .init(chatJID: Fixture.group, jid: Fixture.ann)
        try await render("11-group-profile", RootView().environmentObject(group), into: folder)
        let defaults = UserDefaults.standard
        defaults.set(16.5, forKey: TranscriptTextSize.key)
        try await render("12-group-large-text", RootView().environmentObject(group), into: folder)
        defaults.removeObject(forKey: TranscriptTextSize.key)
        try await render("13-group-minimum-size", RootView().environmentObject(group),
                         size: Self.minimum, into: folder)

        let direct = try await openState(chat: Fixture.ann)
        try await render("14-direct", RootView().environmentObject(direct), into: folder)
        try await render("17-direct-contact-info", RootView().environmentObject(direct), into: folder) {
            direct.openProfileRequest(for: Fixture.ann, in: Fixture.ann)
        }

        let empty = try await openState(chat: Fixture.emptyChat)
        try await render("15-empty-chat", RootView().environmentObject(empty), into: folder)

        let none = try await openState(chat: nil)
        try await render("16-nothing-selected", RootView().environmentObject(none), into: folder)

        let failing = try await openState(chat: Fixture.failingChat)
        try await render("18-load-failed", RootView().environmentObject(failing), into: folder)

        let long = try await openState(chat: Fixture.group)
        long.messagesByChat[Fixture.group] = Fixture.manyMessages(200)
        try await render("19-new-messages-below", RootView().environmentObject(long), into: folder, settle: 2) {
            long.pendingAnchor = .init(chatJID: Fixture.group, messageID: "FIXTURE10060")
            long.messagesByChat[Fixture.group]?.removeFirst() // a new count resolves the anchor
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                long.messagesByChat[Fixture.group]?.append(Fixture.lateMessage)
            }
        }
    }

    private func renderComposer(into folder: URL) async throws {
        let state = try await openState(chat: Fixture.group)
        state.connectionState = "connecting"
        if let message = state.messagesByChat[Fixture.group]?.first(where: { !$0.from_me }) {
            state.setReply(message, for: Fixture.group)
        }
        state.draftStore[Fixture.group] = "Thanks @Ben Carter, I will look at the rollout plan after lunch and "
            + "send the numbers before the call.\nSecond line of the draft."
        state.setMentionTarget(Fixture.ben, label: "Ben Carter", for: Fixture.group)
        state.toast = "Couldn't pin the chat: only 3 chats can be pinned; unpin one first"
        try await render("20-composer-reply-toast", RootView().environmentObject(state), into: folder)

        let mention = try await openState(chat: Fixture.group)
        mention.draftStore[Fixture.group] = "Hi @"
        try await render("21-composer-mention-popup", RootView().environmentObject(mention), into: folder) {
            // The popup opens on an edit, not on a restored draft.
            mention.draftStore[Fixture.group] = "Hi @b"
            mention.draftPrefillRequest += 1
        }

        let files = try await openState(chat: Fixture.ann)
        try await render("22-composer-attachments", RootView().environmentObject(files), into: folder) {
            files.pendingAttachments = ["Quarterly report.pdf", "site-photo.heic", "walkthrough.mov"]
                .map { URL(fileURLWithPath: "/tmp/fictional/\($0)") }
        }
    }

    private func renderSidebar(into folder: URL) async throws {
        let focus = try await openState(chat: Fixture.ann)
        let wasFocused = focus.focusMode
        if !wasFocused { focus.toggleFocusMode() }
        try await render("30-focus-mode", RootView().environmentObject(focus), into: folder)
        if !wasFocused { focus.toggleFocusMode() }

        let mentions = try await openState(chat: nil)
        await mentions.applyFilter("mentions")
        try await render("31-mentions-empty", RootView().environmentObject(mentions), into: folder)

        let inbox = try await openState(chat: Fixture.group)
        inbox.showInbox()
        await inbox.refreshInbox()
        try await render("32-inbox", RootView().environmentObject(inbox), into: folder)
        if let conversation = inbox.inbox?.work_groups.first {
            try await render("33-inbox-undo", RootView().environmentObject(inbox), into: folder) {
                Task { await inbox.markConversationDone(conversation) }
            }
        }
    }

    private func renderPanels(into folder: URL) async throws {
        let search = try await openState(chat: nil)
        try await render("40-search-sheet", RootView().environmentObject(search), into: folder) {
            search.searchOpen = true
        }
        try await render("44-search-results", RootView().environmentObject(search), into: folder) {
            search.searchOpen = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { Self.type("+254700000042") }
        }
        search.searchOpen = false
        try await render("45-shortcuts", RootView().environmentObject(search), into: folder) {
            search.shortcutsOpen = true
        }

        let notes = try await openState(chat: nil)
        for body in [Fixture.shoppingNote, Fixture.meetingNote] {
            notes.notes.create()
            if let id = notes.notes.selectedID { notes.notes.setBody(body, for: id) }
        }
        notes.openNotes()
        try await render("41-notes", RootView().environmentObject(notes), into: folder)

        try await render("42-settings", SettingsView(updater: notes.updater).environmentObject(notes),
                         size: nil, into: folder)

        let logout = try await openState(chat: Fixture.ann)
        try await render("43-logout-alert", RootView().environmentObject(logout), into: folder) {
            logout.confirmingLogout = true
        }
    }

    /// Types into whatever field has the keyboard (a sheet's, if one is open).
    private static func type(_ text: String) {
        for window in NSApp.windows {
            (window.attachedSheet?.firstResponder as? NSTextView)?
                .insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    // MARK: rendering

    /// Hosts the view in a real window, lets it settle, runs `change`, lets it
    /// settle again and saves the window (and its sheet, if one is open).
    private func render(_ name: String, _ view: some View, size: NSSize? = UISnapshotTests.regular,
                        into folder: URL, settle: Double = 1.2,
                        change: (() -> Void)? = nil) async throws {
        let host = NSHostingView(rootView: view)
        let window = makeWindow(host, size: size ?? host.fittingSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .seconds(1.2))
        if let change {
            change()
            try await Task.sleep(for: .seconds(settle))
        }
        try save(window, as: name, into: folder)
        if let sheet = window.attachedSheet {
            try save(sheet, as: name + "-sheet", into: folder)
            window.endSheet(sheet)
        }
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    private func makeWindow(_ host: NSView, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = host
        window.setContentSize(size)
        return window
    }

    private func save(_ window: NSWindow, as name: String, into folder: URL) throws {
        let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                            [.boundsIgnoreFraming, .bestResolution])
        let bitmap: NSBitmapImageRep
        if let image, image.width > 1 {
            bitmap = NSBitmapImageRep(cgImage: image)
        } else {
            let view = try XCTUnwrap(window.contentView)
            bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent(name + ".png"))
    }

    // MARK: state

    private func makeState() -> AppState {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureCore.self]
        let base = URL(string: "http://127.0.0.1:1")!
        let api = APIClient(base: base, token: "fictional", sessionConfiguration: configuration)
        let notes = FileManager.default.temporaryDirectory
            .appendingPathComponent("ww-ui-snapshots-\(UUID().uuidString)/notes.json")
        return AppState(runtimeClient: AppRuntimeClient(api: api),
                        notes: NotesStore(fileURL: notes),
                        dockBadgeSink: { _ in },
                        notificationSink: { _ in },
                        clearNotifications: {})
    }

    private func openState(chat: String?) async throws -> AppState {
        let state = makeState()
        state.screen = .main
        state.connectionState = "connected"
        state.ownJIDValue = Fixture.own
        await state.refreshChats()
        await state.loadContacts(force: true)
        XCTAssertEqual(state.chats.count, Fixture.chats.count)
        if let chat {
            await state.loadMembers(for: chat)
            await state.open(chat, source: .mouse)
        }
        return state
    }
}

/// Who scrolled, and from where: a transcript that moves by itself can be
/// our own code, SwiftUI's List or AppKit's table, and only the call stack
/// tells them apart.
@MainActor
private final class ScrollTrace: NSObject {
    private weak var clip: NSClipView?
    private var last: CGFloat
    private var moves: [String] = []

    init(_ clip: NSClipView) {
        self.clip = clip
        last = clip.bounds.minY
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(moved),
                                               name: NSView.boundsDidChangeNotification, object: clip)
    }

    var report: String { moves.isEmpty ? "nothing seen" : moves.joined(separator: "\n") }

    @objc private func moved() {
        guard let clip, abs(clip.bounds.minY - last) > 1 else { return }
        let height = clip.documentView?.frame.height ?? 0
        // "3   AppKit   0x0000000184f5c0f8 -[NSClipView scrollToPoint:] + 236"
        let callers = Thread.callStackSymbols.dropFirst(2).prefix(45).map { line in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            return "    \(parts.dropFirst().first ?? "?") \(parts.dropFirst(3).joined(separator: " ").prefix(150))"
        }
        moves.append("\(Int(last)) to \(Int(clip.bounds.minY)) of \(Int(height))\n" + callers.joined(separator: "\n"))
        last = clip.bounds.minY
    }
}

/// Answers the core's REST routes from `Fixture`.
private final class FixtureCore: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Fixture.response(path: url.path, query: url.query ?? "")
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200,
                                       httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Fictional people, groups and messages.
private enum Fixture {
    static let own = "254700000099@s.whatsapp.net"
    static let ann = "254700000001@s.whatsapp.net"
    static let ben = "254700000002@s.whatsapp.net"
    static let chloe = "254700000003@s.whatsapp.net"
    static let unnamed = "254700000004@s.whatsapp.net"
    static let emptyChat = "254700000005@s.whatsapp.net"
    /// Its message page answers with an error.
    static let failingChat = "254700000003@s.whatsapp.net"
    static let group = "120363000000000001@g.us"
    static let support = "120363000000000002@g.us"
    static let family = "120363000000000003@g.us"
    static let photoRow: Int64 = 203

    static let now = Int64(Date().timeIntervalSince1970)
    static let day: Int64 = 86_400

    private static func chat(_ jid: String, _ name: String, _ age: Int64, _ preview: String,
                             unread: Int = 0, mentions: Int = 0, pinned: Bool = false, muted: Bool = false,
                             starred: Bool = false, work: Bool = false) -> Chat {
        Chat(jid: jid, kind: jid.hasSuffix("@g.us") ? "group" : "direct", display_name: name,
             last_message_ts: age < 0 ? 0 : now - age, last_preview: preview,
             unread_count: unread, mentioned_unread: mentions, is_pinned: pinned, is_muted: muted,
             is_starred: starred, is_work: work,
             lid: jid == ann ? "170000000000001@lid" : nil)
    }

    static let chats: [Chat] = [
        chat(group, "Platform Rollout", 120, "@254700000099 can you confirm the window?",
             unread: 4, mentions: 1, pinned: true, work: true),
        chat(ann, "Ann Lee", 900, "Photo", unread: 2, starred: true),
        chat(support, "Customer Support Escalations Europe and Africa", 4_000,
             "Ticket 4821 is back: the customer still sees the old invoice", unread: 128, muted: true, work: true),
        chat(ben, "Ben Carter", 30_000, "Sounds good, talk tomorrow"),
        chat(family, "Weekend Hiking", day + 4_000, "Who brings the tent?", unread: 12, muted: true),
        chat(chloe, "Chloe Martin", 3 * day, "Voice message"),
        chat(unnamed, "", 40 * day, "Hello, is this still available?"),
        chat("254700000006@s.whatsapp.net", "Sample AC Service", 400 * day, "Invoice 2025-118.pdf"),
        chat(emptyChat, "Dana Novak", 500 * day, ""),
    ]

    private static func message(_ id: Int64, _ chat: String, _ sender: String, _ age: Int64, _ text: String?,
                                kind: String = "text", mentioned: [String]? = nil, status: String? = nil,
                                change: (inout Message) -> Void = { _ in }) -> Message {
        var message = Message(id: id, message_id: "FIXTURE\(id)", chat_jid: chat, sender_jid: sender,
                              from_me: sender == own, timestamp: now - age, kind: kind, text: text,
                              has_mention: mentioned?.contains(own) ?? false, mentioned_jids: mentioned,
                              receipt_status: sender == own ? (status ?? "read") : nil, revoked: false)
        change(&message)
        return message
    }

    private static func media(_ kind: String, _ mime: String, _ size: Int64, _ state: String,
                              name: String? = nil, width: Int? = nil, height: Int? = nil,
                              milliseconds: Int64? = nil) -> MessageMedia {
        MessageMedia(id: "media", kind: kind, mime: mime, size: size, filename: name, state: state,
                     width: width, height: height, duration_ms: milliseconds)
    }

    static let groupMessages: [Message] = [
        message(101, group, ben, 2 * day, "Morning all. The staging rollout finished overnight without errors."),
        message(102, group, ann, 2 * day - 60, "Nice. Numbers are in https://example.com/reports/rollout-42 if "
            + "anyone wants to compare them with last week's run."),
        message(103, group, own, 2 * day - 200, "Thanks both, I will read it *today* and comment in the doc."),
        message(104, group, chloe, day + 300, "Who owns the `cleanup_jobs` table? Found _three_ stale rows, "
            + "see the query below:\n```SELECT id, state FROM cleanup_jobs\nWHERE updated < now() - 7```"),
        message(105, group, ben, day + 200, "That is mine, will fix.") {
            $0.reply_to_id = "FIXTURE104"
            $0.reply_to_sender = chloe
            $0.quoted_text = "Who owns the `cleanup_jobs` table? Found three stale rows"
            $0.reactions = [Reaction(reactor_jid: own, emoji: "👍"), Reaction(reactor_jid: ann, emoji: "👍"),
                            Reaction(reactor_jid: chloe, emoji: "✅")]
        },
        message(106, group, own, day + 100, "Forwarding the customer's summary.") { $0.forwarded = true },
        message(107, group, chloe, day + 60, nil) { $0.revoked = true },
        message(108, group, ann, 4_000, "Plan for today:\n1. freeze at 14:00\n2. deploy to production\n"
            + "3. watch the dashboards for an hour") {
            $0.starred = true
            $0.edited_ts = now - 3_900
        },
        message(109, group, own, 3_000, "I will take the dashboards.", status: "delivered"),
        message(110, group, unnamed, 900, "Joining from another number today."),
        message(111, group, ben, 600, "Runbook attached", kind: "document") {
            $0.media = media("document", "application/pdf", 842_000, "not_downloaded", name: "runbook-v3.pdf")
        },
        message(112, group, ann, 120, "@254700000099 can you confirm the window?", mentioned: [own]),
    ]

    /// A long, varied transcript for the render measurement.
    static func manyMessages(_ count: Int) -> [Message] {
        (0..<count).map { index in
            let sender = [ann, ben, chloe, own, unnamed][index % 5]
            let text = "Message \(index): " + String(repeating: "words that wrap over the line ", count: index % 7)
            return message(Int64(10_000 + index), group, sender, Int64((count - index) * 400), text,
                           mentioned: index % 17 == 0 ? [own] : nil) {
                if index % 6 == 0 {
                    $0.reactions = [Reaction(reactor_jid: own, emoji: "👍"), Reaction(reactor_jid: ann, emoji: "❤️")]
                }
                if index % 9 == 0 {
                    $0.reply_to_id = "FIXTURE\(10_000 + index - 1)"
                    $0.reply_to_sender = ben
                    $0.quoted_text = "An earlier message"
                }
            }
        }
    }

    static let lateMessage = message(10_500, group, ben, 5, "One more thing: the window moved to 15:00.")
    static let laterMessage = message(10_501, group, ann, 2, "Noted.")
    static let latestMessage = message(10_502, group, ben, 1, "See you there.")

    static let directMessages: [Message] = [
        message(201, ann, ann, day + 500, "Did the invoice go out?"),
        message(202, ann, own, day + 300, "Yes, this morning. Copy attached.", kind: "document") {
            $0.media = media("document", "application/pdf", 120_400, "downloaded", name: "invoice-0042.pdf")
        },
        message(photoRow, ann, ann, 2_000, nil, kind: "image") {
            $0.media = media("image", "image/jpeg", 340_000, "downloaded", width: 1_440, height: 960)
            $0.reactions = [Reaction(reactor_jid: own, emoji: "❤️")]
        },
        message(204, ann, ann, 1_900, "The new office, almost done", kind: "image") {
            $0.media = media("image", "image/jpeg", 512_000, "not_downloaded")
        },
        message(205, ann, ann, 1_800, nil, kind: "audio") {
            $0.media = media("audio", "audio/ogg; codecs=opus", 42_000, "not_downloaded", milliseconds: 17_300)
        },
        message(206, ann, own, 1_000, "Looks great!", status: "sent"),
        message(207, ann, own, 950, "Can I drop by on Thursday?", status: "failed"),
        message(208, ann, own, 920, "Around ten.", status: "pending"),
        message(209, ann, ann, 900, nil, kind: "video") {
            $0.media = media("video", "video/mp4", 18_400_000, "failed")
        },
    ]

    private struct Members: Encodable { let members: [APIClient.GroupMember] }

    private static let members = Members(members: [
        .init(jid: own, display_name: "Riley", role: "member"),
        .init(jid: ann, display_name: "Ann Lee", role: "superadmin"),
        .init(jid: ben, display_name: "Ben Carter", role: "admin"),
        .init(jid: chloe, display_name: "Chloe Martin", role: "member"),
        .init(jid: unnamed, display_name: nil, role: "member"),
        .init(jid: "254700000007@s.whatsapp.net", display_name: "Bartholomew Featherstonehaugh", role: "member"),
    ])

    private struct Contacts: Encodable { let contacts: [Contact] }

    private static let contacts = Contacts(contacts: [
        Contact(jid: own, full_name: "Riley Quinn"),
        Contact(jid: ann, full_name: "Ann Lee", push_name: "Annie"),
        Contact(jid: ben, full_name: "Ben Carter"),
        Contact(jid: chloe, full_name: "Chloe Martin"),
        Contact(jid: "254700000007@s.whatsapp.net", full_name: nil, push_name: "Bartholomew Featherstonehaugh"),
    ])

    private struct InboxResponse: Encodable {
        let mentions: [InboxConversation]
        let direct_messages: [InboxConversation]
        let work_groups: [InboxConversation]
        let starred_chats: [Chat]
        let done_recent: [InboxItem]
        let snoozed: [SnoozedConversation]
        let counts: InboxCounts
    }

    private static func conversation(_ jid: String, _ name: String, _ sender: String, _ text: String?,
                                     _ age: Int64, count: Int, mention: Bool = false,
                                     kind: String = "text") -> InboxConversation {
        InboxConversation(chat_jid: jid, chat_name: name, kind: jid.hasSuffix("@g.us") ? "group" : "direct",
                          is_work: false, is_starred: false, last_message_id: "FIXTURE112", last_rowid: 112,
                          last_sender_jid: sender, last_text: text, last_kind: kind,
                          last_timestamp: now - age, has_mention: mention, count: count)
    }

    private static let inbox = InboxResponse(
        mentions: [conversation(group, "Platform Rollout", ann, "@254700000099 can you confirm the window?",
                                120, count: 4, mention: true)],
        direct_messages: [conversation(ann, "Ann Lee", ann, nil, 900, count: 2, kind: "image"),
                          conversation(unnamed, "", unnamed, "Hello, is this still available?", 40 * day, count: 1)],
        work_groups: [conversation(support, "Customer Support Escalations Europe and Africa", chloe,
                                   "Ticket 4821 is back: the customer still sees the old invoice", 4_000, count: 128)],
        starred_chats: [chats[1]],
        done_recent: [InboxItem(message_id: "FIXTURE301", rowid: 301, chat_jid: ben, chat_name: "Ben Carter",
                                sender_jid: ben, timestamp: now - 30_000, text: "Sounds good, talk tomorrow",
                                has_mention: false, starred: false)],
        snoozed: [SnoozedConversation(chat_jid: chloe, chat_name: "Chloe Martin", kind: "direct",
                                      until: now + day, count: 2)],
        counts: InboxCounts(total: 4, mentions: 1, direct: 2, work: 1)
    )

    private static let profile = APIClient.UserProfile(
        jid: ann, lid: "170000000000001@lid", full_name: "Ann Lee", push_name: "Annie",
        business_name: nil, role: "superadmin", picture_url: nil)

    static let shoppingNote = "Groceries\n\n- [x] coffee\n- [ ] oat milk\n- [ ] batteries"
    static let meetingNote = "# Rollout review\n\nDecisions from **Monday**:\n\n- freeze at `14:00`\n"
        + "- [ ] send the numbers\n\n| Step | Owner |\n|---|---|\n| Deploy | Ben |\n| Watch | Riley |"

    static func response(path: String, query: String) -> Data? {
        let encoder = JSONEncoder()
        switch path {
        case "/chats":
            let shown = query.contains("filter=mentions") ? [] : chats
            return try? encoder.encode(ChatsResponse(chats: shown, next_cursor: nil))
        case "/contacts": return try? encoder.encode(contacts)
        case "/inbox": return try? encoder.encode(inbox)
        case "/search": return try? encoder.encode(search)
        case "/media/\(photoRow)/file": return picture
        case "/chats/\(failingChat)/messages": return nil
        case "/chats/\(group)/messages":
            return try? encoder.encode(MessagesResponse(messages: groupMessages, next_cursor: nil))
        case "/chats/\(ann)/messages":
            return try? encoder.encode(MessagesResponse(messages: directMessages, next_cursor: nil))
        case let other where other.hasSuffix("/messages"):
            return try? encoder.encode(MessagesResponse(messages: [], next_cursor: nil))
        case let other where other.hasSuffix("/members"): return try? encoder.encode(members)
        case let other where other.hasSuffix("/profile"): return try? encoder.encode(profile)
        case let other where ["/read", "/done", "/snooze"].contains { other.hasSuffix($0) }:
            return Data("{}".utf8)
        default: return nil
        }
    }

    private static let search = SearchResponse(
        messages: [
            .init(rowid: 108, message_id: "FIXTURE108", chat_jid: group, timestamp: now - 4_000, kind: "text",
                  snippet: "Plan for today: call ⟪254700000042⟫ *before* the freeze, then deploy"),
            .init(rowid: 201, message_id: "FIXTURE201", chat_jid: ann, timestamp: now - 9 * day, kind: "text",
                  snippet: "New number of the office: ⟪254700000042⟫"),
        ],
        chats: [chats[0], chats[7]],
        contacts: [Contact(jid: ben, full_name: "Ben Carter")])

    /// A drawn stand-in for a photo.
    private static let picture = photo().tiffRepresentation

    private static func photo() -> NSImage {
        NSImage(size: NSSize(width: 480, height: 320), flipped: false) { rect in
            NSGradient(starting: .systemTeal, ending: .systemIndigo)?.draw(in: rect, angle: 60)
            NSColor.white.withAlphaComponent(0.85).setStroke()
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: 140, dy: 60))
            path.lineWidth = 3
            path.stroke()
            return true
        }
    }
}
