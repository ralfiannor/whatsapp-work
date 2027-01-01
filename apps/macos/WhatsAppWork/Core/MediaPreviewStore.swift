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
    /// "downloaded" rows whose file turned out to be gone: these go back to
    /// the click-to-load button.
    @Published private(set) var missing: Set<Int64> = []

    /// Decoded-image RAM budget: ~48 MB of bitmaps, evicting the ones loaded
    /// longest ago first. Previews load by themselves as rows appear, so the
    /// order must be the load order: with "lowest rowid first", two old photos
    /// on screen evicted each other for ever. A count-only cap let 240
    /// × 720 px bitmaps accumulate to hundreds of MB. `bytes`, `loadOrder` and
    /// `images` change together on every path.
    static let byteBudget = 48 << 20
    private var bytes: [Int64: Int] = [:]
    private var loadOrder: [Int64] = []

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
        loadOrder.removeAll { $0 == rowID }
        loadOrder.append(rowID)
        if missing.contains(rowID) { missing.remove(rowID) }
        trim()
    }

    func markMissing(_ rowID: Int64) {
        missing.insert(rowID)
    }

    /// The core answers again: what failed while it was down may load now.
    func retryMissing() {
        if !missing.isEmpty { missing = [] }
    }

    /// Chat switch: bound decoded-image RAM per chat.
    func removeAllImages() {
        guard !images.isEmpty else { return }
        images.removeAll(keepingCapacity: false)
        bytes.removeAll()
        loadOrder.removeAll()
    }

    /// Logout: nothing account-scoped survives.
    func reset() {
        removeAllImages()
        loading = []
        missing = []
    }

    /// The image that was just loaded always stays.
    private func trim() {
        var total = bytes.values.reduce(0, +)
        while total > Self.byteBudget, loadOrder.count > 1 {
            let id = loadOrder.removeFirst()
            total -= bytes.removeValue(forKey: id) ?? 0
            images.removeValue(forKey: id)
        }
    }
}
