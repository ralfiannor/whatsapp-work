import AppKit

/// Decoded bubble previews and in-flight media loads.
///
/// Its own ObservableObject, observed only by `MediaBubble`: the transcript
/// List (macOS 14) rebuilds a row only when the row's `Message` or the list's
/// stored values change, so a preview read from AppState inside the row
/// closure never reached the bubble — downloads finished and the image never
/// appeared (v0.3.2). AppState traffic still skips the rows; only a load
/// starting, finishing or decoding re-renders the visible media bubbles.
@MainActor
final class MediaPreviewStore: ObservableObject {
    @Published private(set) var images: [Int64: NSImage] = [:]
    @Published private(set) var loading: Set<Int64> = []

    /// Decoded-image RAM budget: ~48 MB of bitmaps, evicting oldest-media
    /// entries (rowids grow with recency) first. A count-only cap let 240
    /// × 720 px bitmaps accumulate to hundreds of MB. `bytes` and `images`
    /// change together on every path.
    private static let byteBudget = 48 << 20
    private var bytes: [Int64: Int] = [:]

    /// Claims the load for `rowID`; false while one is already running.
    func beginLoad(_ rowID: Int64) -> Bool {
        loading.insert(rowID).inserted
    }

    func endLoad(_ rowID: Int64) {
        loading.remove(rowID)
    }

    func store(_ decoded: AppState.DecodedImage, for rowID: Int64) {
        images[rowID] = decoded.image
        bytes[rowID] = decoded.bytes
        trim(keeping: rowID)
    }

    /// Chat switch: bound decoded-image RAM per chat.
    func removeAllImages() {
        guard !images.isEmpty else { return }
        images.removeAll(keepingCapacity: false)
        bytes.removeAll()
    }

    /// Logout: nothing account-scoped survives.
    func reset() {
        removeAllImages()
        loading = []
    }

    /// `keeping`: the image that was just loaded. In old history its rowid is
    /// the lowest, and evicting it right away made tapping it do nothing.
    private func trim(keeping loaded: Int64) {
        var total = bytes.values.reduce(0, +)
        guard total > Self.byteBudget else { return }
        for id in bytes.keys.sorted(by: <) where id != loaded {
            guard total > Self.byteBudget else { break }
            total -= bytes[id] ?? 0
            images.removeValue(forKey: id)
            bytes.removeValue(forKey: id)
        }
    }
}
