import AppKit
import XCTest
@testable import WhatsAppWork

/// The state behind the UI: undo, failed transcripts, moving through the chat
/// list, and the preview cache.
final class UXStateTests: XCTestCase {
    private static let chat = "254700000001@s.whatsapp.net"
    private static let conversation = InboxConversation(
        chat_jid: chat, chat_name: "Sample AC Service", kind: "direct", is_work: false, is_starred: false,
        last_message_id: "m1", last_rowid: 1, last_sender_jid: chat, last_text: "Hello", last_kind: "text",
        last_timestamp: 1_700_000_000, has_mention: false, count: 2)

    @MainActor
    private func makeState() throws -> AppState {
        AppState(runtimeClient: try makeClient())
    }

    @MainActor
    private func makeClient() throws -> AppRuntimeClient {
        RecordingURLProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordingURLProtocol.self]
        let api = APIClient(base: try XCTUnwrap(URL(string: "http://127.0.0.1:43125")),
                            token: "ux-test", sessionConfiguration: configuration)
        return AppRuntimeClient(api: api)
    }

    @MainActor
    func testDoneOffersAnUndoThatReopensOnlyWhatItCompleted() async throws {
        let state = try makeState()
        let before = Int64(Date().timeIntervalSince1970)

        let done = await state.markConversationDone(Self.conversation)

        XCTAssertTrue(done)
        XCTAssertEqual(state.toast?.contains("Sample AC Service"), true)
        let undo = try XCTUnwrap(state.toastAction)
        undo.perform()
        XCTAssertNil(state.toast, "the undo button closes its own message")

        let body = try await waitForRequest("/chats/\(Self.chat)/done", number: 2)
        XCTAssertEqual(body["done"] as? Bool, false)
        XCTAssertGreaterThanOrEqual((body["since"] as? NSNumber)?.int64Value ?? 0, before)
    }

    @MainActor
    func testSnoozeUndoWakesTheConversation() async throws {
        let state = try makeState()

        let snoozed = await state.snoozeConversation(Self.conversation, until: 4_000_000_000)
        XCTAssertTrue(snoozed)
        try XCTUnwrap(state.toastAction).perform()

        let undo = try await waitForRequest("/chats/\(Self.chat)/snooze", number: 2)
        XCTAssertEqual((undo["until"] as? NSNumber)?.int64Value, 0)
        XCTAssertNil(undo["messages"], "messages snoozed one by one before keep their own time")

        await state.wakeConversation(Self.chat)
        let wake = try await waitForRequest("/chats/\(Self.chat)/snooze", number: 3)
        XCTAssertEqual(wake["messages"] as? Bool, true)
    }

    @MainActor
    func testAPlainToastHasNoUndo() async throws {
        let state = try makeState()
        _ = await state.markConversationDone(Self.conversation)
        XCTAssertNotNil(state.toastAction)
        state.toast = "Something else"
        XCTAssertNil(state.toastAction, "a later message must not undo an earlier action")
    }

    @MainActor
    func testFailedActionSaysWhyWithoutACode() async throws {
        let state = try makeState()
        RecordingURLProtocol.failure = #"{"error":{"code":"bad_request","message":"the chat is gone"}}"#

        let done = await state.markConversationDone(Self.conversation)

        XCTAssertFalse(done)
        XCTAssertNil(state.toastAction)
        let toast = try XCTUnwrap(state.toast)
        XCTAssertTrue(toast.contains("the chat is gone"), toast)
        XCTAssertFalse(toast.contains("bad_request"), toast)
    }

    @MainActor
    func testFailedTranscriptIsMarkedAndRetryClearsIt() async throws {
        let state = try makeState()
        state.selectedChat = Self.chat
        RecordingURLProtocol.failure = #"{"error":{"code":"internal","message":"no"}}"#
        await state.loadSelectedChat(Self.chat)
        XCTAssertTrue(state.failedPages.contains(Self.chat))

        RecordingURLProtocol.failure = nil
        await state.retryTranscript(Self.chat)
        XCTAssertFalse(state.failedPages.contains(Self.chat))
        XCTAssertNotNil(state.messagesByChat[Self.chat], "an empty chat is loaded, not loading")
    }

    @MainActor
    func testMovingThroughTheChatListStopsAtItsEnds() throws {
        let state = try makeState()
        state.chats = (1...3).map {
            Chat(jid: "25470000000\($0)@s.whatsapp.net", kind: "direct", display_name: "Chat \($0)",
                 unread_count: 0, mentioned_unread: 0, is_pinned: false, is_muted: false)
        }
        _ = state.selectAdjacentChat(1)
        XCTAssertEqual(state.selectedChat, state.chats[0].jid)
        _ = state.selectAdjacentChat(1)
        _ = state.selectAdjacentChat(1)
        _ = state.selectAdjacentChat(1)
        XCTAssertEqual(state.selectedChat, state.chats[2].jid)
        _ = state.selectAdjacentChat(-1)
        XCTAssertEqual(state.selectedChat, state.chats[1].jid)
    }

    /// From the inbox tab the chat list is not on screen, and it was the only
    /// one to load the chat: the transcript stayed on "Loading messages…".
    @MainActor
    func testMovingToAChatLoadsItWithoutTheChatListOnScreen() async throws {
        let state = try makeState()
        state.chats = [Self.listed(Self.chat)]
        state.sidebarTab = .inbox
        state.selectAdjacentChat(1)
        for _ in 0..<200 where state.messagesByChat[Self.chat] == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(state.messagesByChat[Self.chat])
    }

    /// Browsing with ⌥⌘↓ marks nothing read, but only that one chat.
    @MainActor
    func testBrowsingMarkBelongsToOneChat() throws {
        let state = try makeState()
        state.markSelectionBrowsing(Self.chat)
        XCTAssertFalse(state.consumeSelectionBrowsing("254700000002@s.whatsapp.net"))
        XCTAssertFalse(state.consumeSelectionBrowsing(Self.chat), "consumed, whoever it was for")
        state.markSelectionBrowsing(Self.chat)
        XCTAssertTrue(state.consumeSelectionBrowsing(Self.chat))
    }

    /// Without a core there is no answer to wait for.
    @MainActor
    func testWithoutACoreNothingKeepsLoading() async {
        let state = AppState()
        state.selectedChat = Self.chat
        await state.loadSelectedChat(Self.chat)
        XCTAssertTrue(state.failedPages.contains(Self.chat))

        let photo = Message(id: 7, message_id: "m7", chat_jid: Self.chat, sender_jid: Self.chat, from_me: false,
                            timestamp: 1_700_000_000, kind: "image", has_mention: false, revoked: false,
                            media: MessageMedia(id: "p", kind: "image", mime: "image/jpeg", size: 10,
                                                state: "downloaded"))
        await state.showLocalPreview(photo)
        XCTAssertEqual(state.mediaPreviews.missing, [7], "a button to click, not an empty box")
        state.mediaPreviews.retryMissing()
        XCTAssertTrue(state.mediaPreviews.missing.isEmpty)
    }

    /// A chat opened while the core was away is opened again with the new
    /// core, not only filled with messages: the member list kept spinning.
    @MainActor
    func testReconnectOpensTheChatThatFailed() async throws {
        let group = "120363000000000001@g.us"
        let state = AppState()
        state.selectedChat = group
        await state.loadSelectedChat(group)
        XCTAssertTrue(state.failedPages.contains(group))
        state.mediaPreviews.markMissing(7)

        let client = try makeClient()
        state.installRuntimeClient(client)
        await state.startConnectionRefresh(.initial, client: client).value

        XCTAssertFalse(state.failedPages.contains(group))
        XCTAssertNotNil(state.messagesByChat[group])
        XCTAssertTrue(state.mediaPreviews.missing.isEmpty)
        for _ in 0..<200 where RecordingURLProtocol.bodies(of: "/groups/\(group)/members").isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(RecordingURLProtocol.bodies(of: "/groups/\(group)/members").count, 1)
    }

    private static func listed(_ jid: String) -> Chat {
        Chat(jid: jid, kind: "direct", display_name: "Sample AC Service",
             unread_count: 0, mentioned_unread: 0, is_pinned: false, is_muted: false)
    }

    @MainActor
    func testPreviewCacheEvictsTheOldestLoad() {
        let store = MediaPreviewStore()
        let third = AppState.DecodedImage(image: NSImage(size: .zero), bytes: MediaPreviewStore.byteBudget / 3)
        // Newer messages were on screen first, then the reader scrolled up
        // to two old photos.
        for id in [Int64(900), 901, 902] { store.store(third, for: id) }
        store.store(third, for: 10)
        store.store(third, for: 11)
        XCTAssertEqual(Set(store.images.keys), [902, 10, 11],
                       "the two on screen stay: evicting by age of the message made them replace each other")
    }

    @MainActor
    func testAnImageLargerThanTheBudgetStillShows() {
        let store = MediaPreviewStore()
        store.markMissing(1)
        store.store(.init(image: NSImage(size: .zero), bytes: MediaPreviewStore.byteBudget * 2), for: 1)
        XCTAssertNotNil(store.images[1])
        XCTAssertFalse(store.missing.contains(1))
    }

    /// The body of the `number`-th request to `path`; undo runs in its own task.
    private func waitForRequest(_ path: String, number: Int) async throws -> [String: Any] {
        for _ in 0..<200 {
            let bodies = RecordingURLProtocol.bodies(of: path)
            if bodies.count >= number {
                return try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[number - 1]) as? [String: Any])
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("request \(number) to \(path) never came")
        return [:]
    }
}

/// Answers every route of a healthy, empty core and keeps what was sent.
private final class RecordingURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sent: [(path: String, body: Data)] = []
    nonisolated(unsafe) private static var failureBody: String?

    /// JSON answered with HTTP 400 to every request (nil: succeed).
    static var failure: String? {
        get { lock.withLock { failureBody } }
        set { lock.withLock { failureBody = newValue } }
    }

    static func reset() {
        lock.withLock {
            sent = []
            failureBody = nil
        }
    }

    static func bodies(of path: String) -> [Data] {
        lock.withLock { sent.filter { $0.path == path }.map(\.body) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        Self.lock.withLock { Self.sent.append((url.path, body)) }
        let failure = Self.failure
        let answer: String
        switch url.path {
        case _ where failure != nil: answer = failure ?? ""
        case "/inbox": answer = #"{"counts":{"mentions":0,"direct_messages":0,"work_groups":0,"total":0}}"#
        case "/chats": answer = #"{"chats":[]}"#
        case let path where path.hasSuffix("/messages"): answer = #"{"messages":[]}"#
        default: answer = "{}"
        }
        guard let response = HTTPURLResponse(url: url, statusCode: failure == nil ? 200 : 400,
                                             httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(buffer, count: count)
        }
    }
}
