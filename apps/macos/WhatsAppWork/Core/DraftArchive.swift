// What was typed or picked and not sent, kept over a quit or an update. One
// owner-only JSON file, written when the app quits and deleted when it is
// read or the account logs out.
import Foundation

struct DraftArchive: Codable, Equatable {
    var drafts: [String: String] = [:]
    /// Chat, then mentioned JID to the label in the draft.
    var mentions: [String: [String: String]] = [:]
    /// Paths of the files waiting above the composer.
    var files: [String: [String]] = [:]

    var isEmpty: Bool { drafts.isEmpty && files.isEmpty }

    static let defaultURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("WhatsAppWork/drafts.json")

    func save(to url: URL) throws {
        guard !isEmpty else { return Self.delete(url) }
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        // Created owner-only, then filled: written first, the text would be
        // readable to others for a moment.
        Self.delete(url)
        guard manager.createFile(atPath: url.path, contents: try JSONEncoder().encode(self),
                                 attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Reads the archive once: from here on the app holds the drafts.
    static func take(from url: URL) -> DraftArchive? {
        defer { delete(url) }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DraftArchive.self, from: data)
    }

    static func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
