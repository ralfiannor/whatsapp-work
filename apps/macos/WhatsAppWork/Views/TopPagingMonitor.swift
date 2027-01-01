import AppKit
import SwiftUI

/// Where "at top" begins, as a fraction of the visible transcript height.
/// Preloading one viewport-quarter before the hard top is the standard
/// infinite-scroll feel, and it keeps the trigger working when a layout
/// (e.g. DM rows without the nick column) can never quite reach offset 0.
enum TopPagingThreshold {
    static func atTopBound(visibleHeight: CGFloat) -> CGFloat {
        max(2, visibleHeight * 0.25)
    }
}

/// Lets every transcript path that prepends older rows (scroll paging, the
/// Load Earlier button) keep the reader's place. The probe registers itself
/// here; the view calls `holdPositionForPrepend()` right after the older page
/// was merged into state — same main-actor turn, before SwiftUI lays the new
/// rows out.
///
/// It also knows whether the reader is at the latest message. Only the jump
/// button observes that: in the list's own state, each change would build
/// every loaded row again.
@MainActor
final class TranscriptScrollBridge: ObservableObject {
    fileprivate weak var probe: TopPagingMonitor.ProbeView?

    /// Is the latest message in sight right now? Decisions ask here; the
    /// published copy is a turn behind.
    var isAtBottom: Bool { probe?.atBottom ?? true }
    /// Same, but false while a jump to a message is landing.
    var followsEnd: Bool { probe?.followsEnd ?? true }

    @Published private(set) var isReadingHistory = false
    /// The newest message when others began to arrive below the reader; nil
    /// while nothing new is waiting.
    @Published private(set) var seenThrough: Int64?

    /// Messages were added after the row `last`, out of the reader's sight.
    func messagesArrived(after last: Int64?) {
        if seenThrough == nil { seenThrough = last }
    }

    func resetForNewTranscript() {
        seenThrough = nil
        isReadingHistory = false // until the probe says otherwise
    }

    /// Next turn: a jump to a message scrolls in the middle of SwiftUI's own
    /// update, and a change made to view state there does not arrive.
    fileprivate func positionChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let atBottom = self.isAtBottom
            if self.isReadingHistory == atBottom { self.isReadingHistory = !atBottom }
            if atBottom, self.seenThrough != nil { self.seenThrough = nil }
        }
    }

    func holdPositionForPrepend() {
        probe?.holdBottomDistance()
    }

    /// Call right before scrolling to a message: nothing may pull the reader
    /// back to the end, or to the row they came from, while the jump lands.
    func willJump() {
        probe?.willJump()
    }

    /// Call right before scrolling to the latest message, for the same reason.
    func willShowLatest() {
        probe?.willShowLatest()
    }
}

/// Scroll-position trigger for older-message paging.
///
/// macOS SwiftUI `List` does not fire `onAppear` for an offscreen top-sentinel
/// row when the user scrolls up, so this probe observes the List's
/// `NSScrollView` clip offset directly. SwiftUI hosts a `.background`
/// representable NEXT TO the List's scroll view, not inside it
/// (`enclosingScrollView` is nil on macOS 14), so the probe locates the
/// scroll view that occupies its own frame.
///
/// Level-triggered: any scroll inside the top region fetches a page unless
/// one is in flight; a fetch that brings nothing (start of history, failure)
/// parks the trigger until the reader leaves the top region.
struct TopPagingMonitor: NSViewRepresentable {
    /// The probe outlives chat switches (MessageList keeps its identity);
    /// a new chat re-arms the initial-layout guard.
    var chatJID: String
    /// Changes with what makes every row another height (text size, spacing).
    var rowMetrics: [Double]
    var bridge: TranscriptScrollBridge
    /// Fetches one older page; true when rows were prepended.
    var onReachTop: @MainActor () async -> Bool

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        update(view)
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        update(view)
    }

    private func update(_ view: ProbeView) {
        view.onReachTop = onReachTop
        view.bridge = bridge
        bridge.probe = view
        if view.chatJID != chatJID {
            view.chatJID = chatJID
            view.resetForNewTranscript()
        }
        if view.rowMetrics != rowMetrics {
            view.rowMetrics = rowMetrics
            view.holdEnd()
        }
        // The List's scroll view may not exist yet when the probe first
        // lands in the window; retry after this update pass.
        DispatchQueue.main.async { [weak view] in view?.attachIfNeeded() }
    }

    final class ProbeView: NSView {
        var onReachTop: @MainActor () async -> Bool = { false }
        weak var bridge: TranscriptScrollBridge?
        /// Only scrolling changes it: a message arriving at the end does not,
        /// so the transcript knows whether to follow.
        private(set) var atBottom = true
        /// About two lines: close enough to keep following new messages.
        private static let bottomTolerance: CGFloat = 40
        /// How far from the end the reader stopped, within that tolerance.
        /// Kept as it is when the content grows: pinning to the very end
        /// would take back the first points of a slow scroll up.
        private var endDistance: CGFloat = 0
        private var endCheckScheduled = false
        /// Until then a jump is landing, and the end is not kept in sight.
        private var jumpDeadline = Date.distantPast
        var followsEnd: Bool { atBottom && Date() > jumpDeadline }
        var chatJID = ""
        var rowMetrics: [Double] = []

        private weak var observedClip: NSClipView?
        private weak var observedDocument: NSView?
        /// Stays false until the first non-top observation: suppresses firing
        /// during the initial layout pass that precedes the open-chat
        /// scroll-to-bottom (the clip view briefly sits at offset 0).
        private var hasSeenScrolledAway = false
        private var loading = false
        private var exhausted = false
        /// Distance from the viewport top to the document bottom, pinned
        /// while a prepended page lays out. Rows above the viewport grow the
        /// document; rows below it do not move, so keeping this distance
        /// keeps the row under the reader fixed. SwiftUI does not do this
        /// for List (verified: the offset stays put and the content jumps),
        /// and NSTableView settles row heights over several passes.
        private var heldBottomDistance: CGFloat?
        private var holdDeadline = Date.distantPast
        private var holdRelease: DispatchWorkItem?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { detach() } else { attachIfNeeded() }
        }

        func resetForNewTranscript() {
            hasSeenScrolledAway = false
            exhausted = false
            atBottom = true
            endDistance = 0
            jumpDeadline = .distantPast
            endHold()
        }

        func attachIfNeeded() {
            if let clip = observedClip, clip.window != nil, observedDocument != nil { return }
            detach()
            guard window != nil,
                  let scrollView = enclosingScrollView ?? siblingScrollView(),
                  let document = scrollView.documentView else { return }
            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            document.postsFrameChangedNotifications = true
            observedClip = clip
            observedDocument = document
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipBoundsChanged),
                name: NSView.boundsDidChangeNotification, object: clip)
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipFrameChanged),
                name: NSView.frameDidChangeNotification, object: clip)
            NotificationCenter.default.addObserver(
                self, selector: #selector(documentFrameChanged),
                name: NSView.frameDidChangeNotification, object: document)
        }

        private func detach() {
            NotificationCenter.default.removeObserver(self)
            observedClip = nil
            observedDocument = nil
            endHold()
        }

        /// The scroll view covering at least half of our frame, searched
        /// from the nearest ancestor outwards. Scroll views nested inside
        /// another scroll view (rows, text fields) are skipped.
        private func siblingScrollView() -> NSScrollView? {
            let mine = convert(bounds, to: nil)
            let myArea = mine.width * mine.height
            guard myArea > 0 else { return nil }
            var ancestor = superview
            while let container = ancestor {
                var best: (view: NSScrollView, overlap: CGFloat)?
                var stack = container.subviews
                while let view = stack.popLast() {
                    guard let scrollView = view as? NSScrollView else {
                        stack.append(contentsOf: view.subviews)
                        continue
                    }
                    let overlap = scrollView.convert(scrollView.bounds, to: nil).intersection(mine)
                    let area = overlap.isNull ? 0 : overlap.width * overlap.height
                    if area > (best?.overlap ?? 0) { best = (scrollView, area) }
                }
                if let best, best.overlap >= myArea / 2 { return best.view }
                ancestor = container.superview
            }
            return nil
        }

        private var documentHeight: CGFloat {
            observedDocument?.frame.height ?? 0
        }

        @objc private func clipBoundsChanged() {
            guard let clip = observedClip else { return }
            if heldBottomDistance != nil {
                // NSTableView re-anchors on its own while it measures the
                // new rows; keep overriding it until the layout settles.
                applyHold()
                return
            }
            updatePosition()
            let atTop = clip.bounds.minY <= TopPagingThreshold.atTopBound(visibleHeight: clip.bounds.height)
            guard atTop else {
                hasSeenScrolledAway = true
                exhausted = false
                return
            }
            guard hasSeenScrolledAway, !loading, !exhausted else { return }
            loading = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = await self.onReachTop()
                self.loading = false
                if !loaded { self.exhausted = true }
            }
        }

        private func updatePosition() {
            guard let clip = observedClip else { return }
            let distance = documentHeight - clip.bounds.maxY
            let nowAtBottom = distance < Self.bottomTolerance
            if nowAtBottom { endDistance = max(0, distance) }
            if nowAtBottom != atBottom {
                atBottom = nowAtBottom
                bridge?.positionChanged()
            }
        }

        /// The viewport changed size: the composer grew by a reply or a second
        /// line, or the window was resized. AppKit keeps the top edge, which
        /// pushed the latest message, often the one being answered, out of
        /// sight. Held, not moved once: a new width wraps the rows again over
        /// several passes.
        @objc private func clipFrameChanged() {
            if followsEnd {
                holdEnd()
            } else if heldBottomDistance == nil {
                // A taller viewport may have reached the end without a scroll.
                updatePosition()
            }
        }

        /// Keeps the end in sight while the rows settle into new heights.
        func holdEnd() {
            guard let clip = observedClip, followsEnd else { return }
            hold(clip.bounds.height + endDistance)
            applyHold()
        }

        @objc private func documentFrameChanged() {
            if heldBottomDistance != nil {
                applyHold()
                scheduleHoldRelease()
                return
            }
            // A row grew below or inside the viewport (a photo loaded, larger
            // text). Next turn: in a jump the rows are measured, and this
            // called, before the new position is announced.
            guard !endCheckScheduled else { return }
            endCheckScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.endCheckScheduled = false
                self?.checkEnd()
            }
        }

        private func checkEnd() {
            guard let clip = observedClip, heldBottomDistance == nil else { return }
            if followsEnd {
                scroll(toBottomDistance: clip.bounds.height + endDistance)
            } else if !atBottom {
                updatePosition() // the rows may have shrunk until all fit
            }
        }

        func willJump() {
            endHold()
            jumpDeadline = Date().addingTimeInterval(0.5)
            // The jump may have ended at the latest message, and another one
            // may have arrived meanwhile: nothing followed it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                guard let self, self.followsEnd else { return }
                self.checkEnd()
                self.bridge?.positionChanged()
            }
        }

        func willShowLatest() {
            endHold()
            endDistance = 0
            jumpDeadline = .distantPast
        }

        func holdBottomDistance() {
            guard let clip = observedClip else { return }
            hold(documentHeight - clip.bounds.minY)
        }

        private func hold(_ bottomDistance: CGFloat) {
            heldBottomDistance = bottomDistance
            // Hard cap: a hold must never fight the reader's own scrolling
            // for longer than a layout pass or two.
            holdDeadline = Date().addingTimeInterval(1)
            scheduleHoldRelease()
        }

        private func applyHold() {
            if let heldBottomDistance { scroll(toBottomDistance: heldBottomDistance) }
        }

        /// Puts the top of the viewport this far above the document's end.
        private func scroll(toBottomDistance distance: CGFloat) {
            guard let clip = observedClip else { return }
            let target = max(0, documentHeight - distance)
            guard abs(clip.bounds.minY - target) > 0.5 else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: target))
            clip.enclosingScrollView?.reflectScrolledClipView(clip)
        }

        /// Releases the hold once the document height stops changing.
        private func scheduleHoldRelease() {
            holdRelease?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.endHold() }
            holdRelease = item
            let delay = min(0.3, max(0, holdDeadline.timeIntervalSinceNow))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }

        private func endHold() {
            holdRelease?.cancel()
            holdRelease = nil
            heldBottomDistance = nil
        }
    }
}
