import AppKit
import XCTest
@testable import WhatsAppWork

/// Click-to-load through the real REST adapter: download, fetch bytes,
/// decode, and the bubble's image lands in the preview store.
final class MediaLoadTests: XCTestCase {
    @MainActor
    func testTapToLoadDecodesDownloadedImage() async throws {
        let chat = "120363000000000001@g.us"
        let pending = Self.imageMessage(id: 7, chat: chat, state: "not_downloaded")
        MediaRouteURLProtocol.routes = [
            "POST /media/7/download": try Self.messageEnvelope(
                Self.imageMessage(id: 7, chat: chat, state: "downloaded")),
            "GET /media/7/file": try Self.pngBytes(),
        ]
        defer { MediaRouteURLProtocol.routes = [:] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MediaRouteURLProtocol.self]
        let api = APIClient(base: try XCTUnwrap(URL(string: "http://127.0.0.1:43124")),
                            token: "media-test", sessionConfiguration: configuration)
        let state = AppState(runtimeClient: AppRuntimeClient(api: api))

        await state.ensureMedia(pending)

        XCTAssertNotNil(state.mediaPreviews.images[7])
        XCTAssertFalse(state.mediaPreviews.loading.contains(7))
    }

    /// A picture this Mac has shows without a click, and only from the local
    /// file: when that is gone, nothing is downloaded behind the user's back.
    @MainActor
    func testLocalPreviewShowsTheFileAndNeverDownloads() async throws {
        let chat = "120363000000000001@g.us"
        MediaRouteURLProtocol.routes = [
            "GET /media/8/file": try Self.pngBytes(),
            "POST /media/9/download": try Self.messageEnvelope(
                Self.imageMessage(id: 9, chat: chat, state: "downloaded")),
        ]
        defer { MediaRouteURLProtocol.routes = [:] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MediaRouteURLProtocol.self]
        let api = APIClient(base: try XCTUnwrap(URL(string: "http://127.0.0.1:43124")),
                            token: "media-test", sessionConfiguration: configuration)
        let state = AppState(runtimeClient: AppRuntimeClient(api: api))
        state.selectedChat = chat

        await state.showLocalPreview(Self.imageMessage(id: 8, chat: chat, state: "downloaded"))
        await state.showLocalPreview(Self.imageMessage(id: 9, chat: chat, state: "downloaded"))
        await state.showLocalPreview(Self.imageMessage(id: 10, chat: chat, state: "not_downloaded"))

        XCTAssertNotNil(state.mediaPreviews.images[8])
        XCTAssertEqual(state.mediaPreviews.missing, [9], "back to the click-to-load button")
        XCTAssertNil(state.mediaPreviews.images[9])
    }

    private static func imageMessage(id: Int64, chat: String, state: String) -> Message {
        Message(id: id, message_id: "media-\(id)", chat_jid: chat,
                sender_jid: "6285000000001@s.whatsapp.net", from_me: false,
                timestamp: 1_700_000_000, kind: "image", has_mention: false,
                revoked: false,
                media: MessageMedia(id: "m\(id)", kind: "image", mime: "image/jpeg",
                                    size: 178_348, state: state))
    }

    private static func messageEnvelope(_ message: Message) throws -> Data {
        var data = Data("{\"message\":".utf8)
        data.append(try JSONEncoder().encode(message))
        data.append(Data("}".utf8))
        return data
    }

    private static func pngBytes() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}

private final class MediaRouteURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: Data] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let key = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
        guard let url = request.url,
              let body = Self.routes[key],
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

