// Transcript: paginated history + composer. Loads older pages on scroll-top.
import SwiftUI
import UniformTypeIdentifiers

struct TranscriptView: View {
    let chatJID: String
    @EnvironmentObject var state: AppState

    @State private var nickColWidth: CGFloat = 90
    @State private var dropTargeted = false
    /// mIRC-style nick panel visibility (groups only), persisted.
    @AppStorage("showMemberPanel") var showMemberPanel = true
    /// Transcript typography (persisted): body size + vertical density.
    /// Passed DOWN as plain values so the MessageList Equatable wall sees
    /// changes — @AppStorage inside the wall would bypass `==`.
    @AppStorage(TranscriptTextSize.key) var fontSize: Double = TranscriptTextSize.standard
    @AppStorage("transcriptDensity") var density: String = "compact"
    /// Direct chats: the contact's profile beside the transcript. Not
    /// persisted — it is something to look up, not a layout choice.
    @State private var showsContact = false
    /// Narrow windows: the same panel in a popover.
    @State private var showsPanelPopover = false
    @State private var popoverClosedAt = Date.distantPast

    /// Below this width a side panel would squeeze the message text into a
    /// column of a few words.
    private static let minimumWidthWithPanel: CGFloat = 640

    /// Density presets: only spacing metrics — same layout, no architecture
    /// switch (§36). Compact stays the default: this is an IRC client.
    private var rowPadding: CGFloat {
        switch density {
        case "comfortable": return 3
        case "spacious": return 6
        default: return 0.5
        }
    }

    private var isGroup: Bool { chatJID.hasSuffix("@g.us") }

    private var messages: [Message] { state.messagesByChat[chatJID] ?? [] }

    private var phase: TranscriptPhase {
        if state.messagesByChat[chatJID] != nil { return .loaded }
        return state.failedPages.contains(chatJID) ? .failed : .loading
    }

    var body: some View {
        GeometryReader { geometry in
            layout(hasRoomForPanel: geometry.size.width >= Self.minimumWidthWithPanel)
        }
        // Appearance lives at RootView (app-wide dark); no per-view override.
        .background(Color(white: 0.07))
        // Transcript links route in-app when they are WhatsApp "Continue
        // to Chat" links (wa.me / api.whatsapp.com / whatsapp://send —
        // chat opens with the ?text= prefilled); everything else opens in
        // the browser as before. Applies to Text links inside MessageList
        // without touching the Equatable wall.
        .environment(\.openURL, OpenURLAction { url in
            state.openLink(url)
            return .handled
        })
        .sheet(isPresented: previewBinding) { ImagePreviewSheet() }
        // Delete confirmation lives OUTSIDE the MessageList Equatable wall:
        // inside it, deleteTarget changes either skip the list body (alert
        // never presents) or force the wall to watch all of AppState.
        .alert("Delete for everyone?", isPresented: Binding(
            get: { state.deleteTarget != nil },
            set: { if !$0 { state.deleteTarget = nil } })) {
            Button("Delete", role: .destructive) {
                if let m = state.deleteTarget { Task { await state.deleteMessage(m) } }
                state.deleteTarget = nil
            }
            Button("Cancel", role: .cancel) { state.deleteTarget = nil }
        } message: {
            Text("The message will be removed for everyone in this chat.")
        }
        .onAppear { recomputeNickColumn() }
        .onChange(of: chatJID) { _, _ in
            showsContact = false
            showsPanelPopover = false
            recomputeNickColumn()
        }
        .onChange(of: fontSize) { _, _ in recomputeNickColumn() }
        .onChange(of: messages.count) { _, _ in recomputeNickColumn() }
        .onChange(of: state.contactNames) { _, _ in
            // Names landed after connect: nick text changes (and may get
            // longer than the JID-sized column) — recompute width. Rows pick
            // up the new labels through MessageList's namesVersion.
            recomputeNickColumn()
        }
    }

    private func layout(hasRoomForPanel: Bool) -> some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                header(hasRoomForPanel: hasRoomForPanel)
                Divider()
                MessageList(chatJID: chatJID, messages: messages, phase: phase, nickColumn: nickColWidth,
                            unreadBoundary: state.unreadBoundaries[chatJID],
                            fontSize: fontSize, rowPadding: rowPadding,
                            pageRenderVersion: state.selectedMessagePageRenderVersion,
                            anchorRequest: state.anchorRequest,
                            namesVersion: state.contactNamesVersion, ownJID: state.ownJID,
                            ownReactors: state.ownReactorJIDs(in: chatJID))
                    .overlay(alignment: .bottom) { ToastView() }
                Divider()
                ComposerBar(chatJID: chatJID, fontSize: fontSize)
            }
            // Files dragged anywhere over the chat stage as attachments
            // (the composer field routes its own drops the same way).
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                state.pendingAttachments = files
                return true
            } isTargeted: { dropTargeted = $0 }
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.08)))
                        .overlay(
                            Text("Drop files to attach")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color.accentColor)
                        )
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            if hasRoomForPanel && (isGroup ? showMemberPanel : showsContact) {
                Divider()
                sidePanel.frame(width: isGroup ? 190 : 230)
            }
        }
        .onChange(of: state.profileRequest) { _, request in
            // A nick was clicked while its panel is hidden: open the panel.
            guard request?.chatJID == chatJID else { return }
            if !hasRoomForPanel {
                showsPanelPopover = true
            } else if isGroup {
                showMemberPanel = true
            } else {
                showsContact = true
            }
        }
        .onChange(of: state.sidePanelRequest) { _, _ in toggleSidePanel(hasRoomForPanel: hasRoomForPanel) }
        .onChange(of: hasRoomForPanel) { _, _ in showsPanelPopover = false }
        .onChange(of: showsPanelPopover) { _, shown in if !shown { popoverClosedAt = Date() } }
    }

    private var sidePanel: some View {
        SidePanel(chatJID: chatJID) {
            showsContact = false
            showsPanelPopover = false
        }
    }

    /// Nick width only changes when the page set changes — never per keystroke.
    private func recomputeNickColumn() {
        let maxLen = messages.map { state.ircNick(for: $0).count }.max() ?? 6
        let f = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let charW = ("M" as NSString).size(withAttributes: [.font: f]).width
        nickColWidth = charW * CGFloat(max(9, min(18, maxLen)))
    }

    /// Header typography menu: size steps and density presets, both
    /// persisted via @AppStorage.
    private var typographyMenu: some View {
        Menu {
            Button("Bigger Text") { fontSize = TranscriptTextSize.bigger(fontSize) }
                .disabled(fontSize >= TranscriptTextSize.range.upperBound)
            Button("Smaller Text") { fontSize = TranscriptTextSize.smaller(fontSize) }
                .disabled(fontSize <= TranscriptTextSize.range.lowerBound)
            Button("Default Text Size") { fontSize = TranscriptTextSize.standard }
                .disabled(fontSize == TranscriptTextSize.standard)
            Divider()
            Picker("Density", selection: $density) {
                Text("Compact").tag("compact")
                Text("Comfortable").tag("comfortable")
                Text("Spacious").tag("spacious")
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "textformat.size")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Text size and density (⌘+ and ⌘−)")
        .accessibilityLabel("Text size and density")
    }

    private var previewBinding: Binding<Bool> {
        Binding(get: { state.previewImage != nil },
                set: { if !$0 { state.previewImage = nil } })
    }

    /// Name, size of the group, and what can be done with the chat. The raw
    /// JID and LID live in the chat menu: nobody reads them here, and in a
    /// narrow window they pushed the name out.
    private func header(hasRoomForPanel: Bool) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(isGroup ? "#" : "@")
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(state.chatTitle(chatJID))
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if isGroup, let count = state.chatMembers[chatJID]?.count, count > 0 {
                Text("\(count) member\(count == 1 ? "" : "s")")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 8)
            typographyMenu
            Menu {
                ChatMenuItems(chat: state.chatRecord(chatJID) ?? Self.unlistedChat(chatJID),
                              actions: state, identifiers: true)
            } label: {
                Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Mute, pin, mark as work, copy identifiers")
            .accessibilityLabel("Chat actions")
            panelButton(hasRoomForPanel: hasRoomForPanel)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    private func toggleSidePanel(hasRoomForPanel: Bool) {
        if !hasRoomForPanel {
            // The click on the button has already closed an open popover.
            guard Date().timeIntervalSince(popoverClosedAt) > 0.3 else { return }
            showsPanelPopover.toggle()
        } else if isGroup {
            showMemberPanel.toggle()
        } else {
            showsContact.toggle()
        }
    }

    private func panelButton(hasRoomForPanel: Bool) -> some View {
        let shown = hasRoomForPanel ? (isGroup ? showMemberPanel : showsContact) : showsPanelPopover
        let icon = isGroup ? "person.2" : "person.crop.circle"
        let what = isGroup ? "members" : "contact info"
        return Button {
            toggleSidePanel(hasRoomForPanel: hasRoomForPanel)
        } label: {
            Image(systemName: shown ? icon + ".fill" : icon)
                .foregroundStyle(shown ? Color.accentColor : .secondary)
                .frame(minWidth: 24, minHeight: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help((shown ? "Hide " : "Show ") + what + " (⇧⌘M)")
        .accessibilityLabel(isGroup ? "Members panel" : "Contact info panel")
        .accessibilityValue(shown ? "shown" : "hidden")
        .popover(isPresented: $showsPanelPopover, arrowEdge: .bottom) {
            sidePanel
                .environmentObject(state)
                .frame(width: 250, height: 420)
        }
    }

    /// A chat the list does not hold (opened from a wa.me link).
    private static func unlistedChat(_ jid: String) -> Chat {
        Chat(jid: jid, kind: jid.hasSuffix("@g.us") ? "group" : "direct", display_name: "",
             unread_count: 0, mentioned_unread: 0, is_pinned: false, is_muted: false)
    }
}

/// Back to the latest message, with the number that arrived meanwhile.
private struct JumpButton: View {
    @ObservedObject var bridge: TranscriptScrollBridge
    let messages: [Message]
    let jump: () -> Void

    var body: some View {
        if bridge.isReadingHistory {
            let newBelow = NewMessagesBelow.count(after: bridge.seenThrough, in: messages)
            Button(action: jump) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down")
                    if newBelow > 0 { Text("\(newBelow) new") }
                }
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(newBelow > 0 ? Color.accentColor : .secondary)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Capsule().fill(.regularMaterial)
                    .overlay(Capsule().strokeBorder(.quaternary)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 18).padding(.bottom, 10)
            .help("Jump to the latest message")
            .accessibilityLabel(newBelow > 0 ? "\(newBelow) new messages, jump to latest" : "Jump to latest message")
        }
    }
}

/// Why a transcript has no rows.
enum TranscriptPhase { case loading, failed, loaded }

/// Equatable list wrapper: skips re-diffing 200 rows when nothing relevant
/// changed (receipt storms, media decodes, inbox polls re-render the parent —
/// this wall keeps typing and scrolling smooth on old Intel).
private struct MessageList: View, Equatable {
    let chatJID: String
    let messages: [Message]
    let phase: TranscriptPhase
    let nickColumn: CGFloat
    // Passed as a value (not read from state here): this struct is Equatable,
    // and environment reads inside body would bypass the == wall.
    var unreadBoundary: UnreadBoundary?
    var fontSize: Double
    var rowPadding: CGFloat
    var pageRenderVersion: UInt64
    var anchorRequest: UInt64
    // Row labels (nick, colors, quotes, mentions) come from these. The List
    // rebuilds rows only when a stored value here changes, so a rename that
    // keeps the nick column width would otherwise never reach the rows.
    var namesVersion: Int
    var ownJID: String?
    /// Arrives with the member list, after the rows: marks own reactions.
    var ownReactors: Set<String>

    @EnvironmentObject private var state: AppState
    @State private var loadingOlder = false
    @State private var jumping = false
    @State private var flashID: Int64?
    /// Increments on every flash; the expiry task only clears the flash if
    /// no newer flash (re-click on the same quote) superseded it.
    @State private var flashGeneration = 0
    /// Keyboard row selection (List selection; arrow keys move it when the
    /// list has focus). D/S/R/E act on it.
    @State private var selectedRowID: Int64?
    @State private var snoozeFor: Int64?
    @State private var reactFor: Int64?
    @State private var scrollBridge = TranscriptScrollBridge()
    @FocusState private var listFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: MessageList, rhs: MessageList) -> Bool {
        lhs.chatJID == rhs.chatJID && lhs.phase == rhs.phase && lhs.nickColumn == rhs.nickColumn
            && lhs.messages == rhs.messages && lhs.unreadBoundary == rhs.unreadBoundary
            && lhs.fontSize == rhs.fontSize && lhs.rowPadding == rhs.rowPadding
            && lhs.pageRenderVersion == rhs.pageRenderVersion
            && lhs.anchorRequest == rhs.anchorRequest
            && lhs.namesVersion == rhs.namesVersion && lhs.ownJID == rhs.ownJID
            && lhs.ownReactors == rhs.ownReactors
    }

    /// "HH:mm" — seconds carried no scanning value and cost column width.
    private var timeColumnWidth: CGFloat {
        let f = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        return ("M" as NSString).size(withAttributes: [.font: f]).width * 5
    }

    private var unreadMarker: UnreadMarkerPresentation? {
        UnreadMarkerPresenter.presentation(
            for: unreadBoundary,
            loadedMessageCount: messages.count
        )
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: $selectedRowID) {
                Group {
                    if loadingOlder { ProgressView().frame(maxWidth: .infinity) }
                    if case let .some(.boundedTop(label, actionTitle)) = unreadMarker {
                        BoundedUnreadDivider(label: label, actionTitle: actionTitle) {
                            Task { await loadOlderAnchored(proxy) }
                        }
                    }
                    ForEach(Array(messages.enumerated()), id: \.element.id) { idx, m in
                        VStack(spacing: 0) {
                            if idx == 0 || !Self.sameDay(messages[idx - 1].timestamp, m.timestamp) {
                                DateDivider(timestamp: m.timestamp)
                            }
                            if case let .some(.row(rowID, count)) = unreadMarker,
                               rowID == m.id {
                                UnreadDivider(count: count) {
                                    scrollBridge.willShowLatest()
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                                        proxy.scrollTo("bottom", anchor: .bottom)
                                    }
                                }
                            }
                            MessageBubble(message: m, highlighted: m.id == flashID,
                                          timeColumn: timeColumnWidth, nickColumn: nickColumn,
                                          fontSize: fontSize, rowPadding: rowPadding,
                                          labels: MessageBubble.Labels(m, from: state, ownReactors: ownReactors),
                                          actions: state,
                                          onJumpQuote: { id in jumpToMessage(id, proxy: proxy) })
                                .equatable()
                        }
                        .tag(m.id)
                        .id(m.id)
                    }
                    // Scroll target for "the latest message".
                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                }
            }
            .listStyle(.plain)
            // Older-message paging trigger: the List's clip-view offset, not
            // a sentinel row's onAppear (which never fires on macOS).
            .background(
                TopPagingMonitor(chatJID: chatJID, rowMetrics: [fontSize, Double(rowPadding)], bridge: scrollBridge,
                                 onReachTop: { await automaticTopPaging(proxy) })
            )
            .focused($listFocused)
            .simultaneousGesture(TapGesture().onEnded {
                Task { await state.commitRead(chatJID, source: .transcriptFocus) }
            })
            .defaultScrollAnchor(.bottom)
            .onKeyPress("d") { actOnSelection { await state.markDone($0) } }
            .onKeyPress("s") { if selectedRowID != nil { snoozeFor = selectedRowID; reactFor = nil }
                return selectedRowID != nil ? .handled : .ignored }
            .onKeyPress("e") { if selectedRowID != nil { reactFor = selectedRowID; snoozeFor = nil }
                return selectedRowID != nil ? .handled : .ignored }
            .onKeyPress("r") { replyToSelection() }
            // Open Snooze / React panels answer to the keys they display.
            .onKeyPress(keys: ["h", "t", "w", "1", "2", "3", "4", "5", "6"]) { press in
                panelKey(press.characters)
            }
            .onKeyPress(.escape) {
                guard selectedRowID != nil || snoozeFor != nil || reactFor != nil else { return .ignored }
                selectedRowID = nil
                snoozeFor = nil
                reactFor = nil
                return .handled
            }
            .overlay {
                if messages.isEmpty { placeholder }
            }
            .overlay(alignment: .bottomTrailing) {
                if !messages.isEmpty && snoozeFor == nil && reactFor == nil {
                    JumpButton(bridge: scrollBridge, messages: messages) {
                        scrollBridge.willShowLatest()
                        withAnimation(reduceMotion ? nil : .default) {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let id = snoozeFor {
                    SnoozePanel(rowID: id) { snoozeFor = nil }
                        .padding(12)
                } else if let id = reactFor {
                    ReactionPanel(rowID: id, mine: ownReaction(to: id)) { reactFor = nil }
                        .padding(12)
                }
            }
            // New message while reading at the bottom: snap (no animation —
            // a busy group must not make the transcript swim).
            .onChange(of: messages.last?.id) { old, _ in
                // Negative ids are messages just sent from here: always show.
                if scrollBridge.followsEnd || (messages.last?.id ?? 0) < 0 {
                    scrollBridge.willShowLatest()
                    proxy.scrollTo("bottom", anchor: .bottom)
                } else {
                    scrollBridge.messagesArrived(after: NewMessagesBelow.lastSeen(endingAt: old, in: messages))
                }
            }
            .onAppear {
                showLatestUnlessAnchored(proxy)
                resolvePendingAnchor(proxy)
                finishSelectedPageAtViewUpdateProxy()
            }
            .onChange(of: messages.count) { _, _ in resolvePendingAnchor(proxy) }
            .onChange(of: anchorRequest) { _, _ in resolvePendingAnchor(proxy) }
            .onChange(of: pageRenderVersion) { _, _ in
                finishSelectedPageAtViewUpdateProxy()
            }
            .onChange(of: listFocused) { _, focused in
                guard focused else { return }
                Task { await state.commitRead(chatJID, source: .transcriptFocus) }
            }
            .onChange(of: chatJID) { _, _ in
                // Rowids are globally unique, but a leftover selection would
                // still scroll-highlight a random row — clear it.
                selectedRowID = nil
                snoozeFor = nil
                reactFor = nil
                scrollBridge.resetForNewTranscript()
                // The list outlives chat switches: reading history in one
                // chat must not leave the next one parked mid-transcript.
                showLatestUnlessAnchored(proxy)
            }
        }
    }

    /// An empty transcript always says why.
    @ViewBuilder
    private var placeholder: some View {
        switch phase {
        case .loading:
            // The local core answers in milliseconds: a spinner at once
            // would only flash on every chat switch.
            DelayedView { ProgressView("Loading messages…").controlSize(.small) }
        case .failed:
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28)).foregroundStyle(.orange).accessibilityHidden(true)
                Text("Couldn't load the messages").font(.title3)
                Button("Try Again") { Task { await state.retryTranscript(chatJID) } }
            }
        case .loaded:
            VStack(spacing: 6) {
                Text("No messages yet").font(.title3).foregroundStyle(.secondary)
                Text("Write the first one below.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func ownReaction(to rowID: Int64) -> String? {
        let own = state.ownReactorJIDs(in: chatJID)
        return messages.first { $0.id == rowID }?.reactions?.first { own.contains($0.reactor_jid) }?.emoji
    }

    /// Opens on the latest messages. `defaultScrollAnchor(.bottom)` does not
    /// position a macOS 14 List, and the bottom-follow in onChange(of:
    /// last id) only runs at the end of the transcript.
    private func showLatestUnlessAnchored(_ proxy: ScrollViewProxy) {
        guard state.pendingAnchor?.chatJID != chatJID else { return }
        DispatchQueue.main.async {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }

    /// Correlation marker after the fetched generation reaches MessageList.
    /// Instruments remains authoritative for presented-frame latency.
    private func finishSelectedPageAtViewUpdateProxy() {
        let version = pageRenderVersion
        DispatchQueue.main.async {
            state.selectedMessagePageDidReachViewUpdateProxy(
                chatJID: chatJID,
                renderVersion: version
            )
        }
    }

    /// Keyboard action on the selected row; closure receives the message.
    private func actOnSelection(_ action: @escaping (Message) async -> Void) -> KeyPress.Result {
        guard let id = selectedRowID,
              let m = messages.first(where: { $0.id == id }) else { return .ignored }
        Task { await action(m) }
        return .handled
    }

    private func panelKey(_ characters: String) -> KeyPress.Result {
        if let id = snoozeFor,
           let option = SnoozeOption.all.first(where: { String($0.key) == characters }) {
            Task {
                if await state.snoozeMessage(rowID: id, until: option.until()) {
                    snoozeFor = nil
                }
            }
            return .handled
        }
        if let id = reactFor, let number = Int(characters),
           ReactionPanel.emojis.indices.contains(number - 1) {
            let emoji = ReactionPanel.emojis[number - 1]
            let removes = ownReaction(to: id) == emoji
            reactFor = nil
            Task { await state.react(rowID: id, emoji: removes ? "" : emoji) }
            return .handled
        }
        return .ignored
    }

    private func replyToSelection() -> KeyPress.Result {
        guard let id = selectedRowID,
              let m = messages.first(where: { $0.id == id }),
              m.id > 0, !m.revoked else { return .ignored } // nothing to quote yet, or any more
        state.setReply(m, for: m.chat_jid)
        state.composerFocusRequest += 1
        return .handled
    }

    private static func sameDay(_ a: Int64, _ b: Int64) -> Bool {
        Calendar.current.isDate(Date(timeIntervalSince1970: TimeInterval(a)),
                                inSameDayAs: Date(timeIntervalSince1970: TimeInterval(b)))
    }

    /// Flashes a row for the quote-jump / anchor jump: the reader must be
    /// able to tell WHICH message was being replied to. Re-jumps restart the
    /// window (generation guard) instead of letting the first expiry cut a
    /// fresh flash short.
    private func flash(_ id: Int64) {
        flashID = id
        flashGeneration += 1
        let gen = flashGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            guard gen == flashGeneration else { return }
            flashID = nil
        }
    }

    /// Quote-tap jump: scroll to the quoted message; if it predates the
    /// loaded pages, page history in until it appears (anchor mechanism).
    private func jumpToMessage(_ messageID: String, proxy: ScrollViewProxy) {
        guard !messageID.isEmpty else { return }
        guard let m = messages.first(where: { $0.message_id == messageID }) else {
            state.pendingAnchor = .init(chatJID: chatJID, messageID: messageID)
            resolvePendingAnchor(proxy)
            return
        }
        flash(m.id)
        jumping = true
        // scrollTo from inside a gesture handler needs the next runloop
        // pass — called synchronously the List ignores it.
        DispatchQueue.main.async {
            scrollBridge.willJump()
            // At once while a page is on its way: landing in the middle of
            // the animation, it would hold the row passing by.
            withAnimation(reduceMotion || loadingOlder ? nil : .easeOut(duration: 0.25)) {
                proxy.scrollTo(m.id, anchor: .center)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            jumping = false // top region may now be visible; resume paging
        }
    }

    /// Scrolls to the message an inbox row / quote / search hit pointed at;
    /// pages older history in until it appears, then flashes the row. When
    /// the history genuinely ends without it, says so instead of doing
    /// nothing.
    private func resolvePendingAnchor(_ proxy: ScrollViewProxy) {
        // Anchors from other chats are not ours to resolve (user switched
        // before it landed) — leave them untouched.
        guard let anchor = state.pendingAnchor, anchor.chatJID == chatJID else { return }
        // Nothing loaded yet: the page in flight resolves it. Giving up here
        // said "older than the loaded history" on every jump to a new chat.
        guard !messages.isEmpty else { return }
        guard let m = messages.first(where: { $0.message_id == anchor.messageID }) else {
            // A page already in flight re-resolves via onChange(of: count);
            // its busy "false" is not the end of history.
            guard !loadingOlder else { return }
            Task {
                let loaded = await loadOlder(holdingPosition: true)
                if !loaded, state.pendingAnchor == anchor {
                    // loadOlder made no progress: end of history, target absent.
                    state.pendingAnchor = nil
                    state.toast = "Message is older than the loaded history — try ⌘K search"
                }
            }
            return
        }
        state.pendingAnchor = nil
        flash(m.id)
        DispatchQueue.main.async {
            scrollBridge.willJump()
            proxy.scrollTo(m.id, anchor: .center)
        }
    }

    /// Fetches one older page; true when rows were prepended. With
    /// `holdingPosition` the probe pins the reader's row while the page lays
    /// out above it — the hold must start in the same main-actor turn as the
    /// state merge, before SwiftUI applies it.
    private func loadOlder(holdingPosition: Bool = false) async -> Bool {
        // A short first page means the whole history is already loaded.
        guard !loadingOlder, messages.count >= 50 else { return false }
        loadingOlder = true
        let loaded = await state.loadOlderMessages(for: chatJID)
        // The probe outlives chat switches: a page that lands after one must
        // not hold the next chat in place.
        if loaded && holdingPosition && state.selectedChat == chatJID { scrollBridge.holdPositionForPrepend() }
        loadingOlder = false
        return loaded
    }

    /// Scroll-driven paging entry: one shared decision for every automatic
    /// trigger. The visible Load Earlier divider stays for explicit paging
    /// and as the unread-count affordance.
    private func automaticTopPaging(_ proxy: ScrollViewProxy) async -> Bool {
        guard AutomaticTopPagingDecision.shouldLoad(
            jumping: jumping,
            loadingOlder: loadingOlder,
            messageCount: messages.count
        ) else { return false }
        return await loadOlderAnchored(proxy)
    }

    /// Paging for manual scroll-up and Load Earlier: the reader's row stays
    /// visually fixed while older rows land above it, leaving offset room
    /// for the next reach-top to fire.
    @discardableResult
    private func loadOlderAnchored(_ proxy: ScrollViewProxy) async -> Bool {
        let loaded = await loadOlder(holdingPosition: true)
        if loaded { resolvePendingAnchor(proxy) }
        return loaded
    }
}

/// Centered typographic day marker — the only separator between days.
struct DateDivider: View {
    let timestamp: Int64

    var body: some View {
        Text(DisplayDate.day(timestamp))
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Shows its content only when the wait is long enough to notice.
struct DelayedView<Content: View>: View {
    var after: Duration = .milliseconds(350)
    @ViewBuilder let content: () -> Content
    @State private var visible = false

    var body: some View {
        ZStack { if visible { content() } }
            .task {
                try? await Task.sleep(for: after)
                if !Task.isCancelled { visible = true }
            }
    }
}

/// "── N unread ──" boundary above the first unread incoming message.
/// Click scrolls to the latest (the usual "caught up" action).
struct UnreadDivider: View {
    let count: Int
    var onCatchUp: () -> Void = {}

    var body: some View {
        Button(action: onCatchUp) {
            HStack(spacing: 8) {
                Rectangle().fill(Color.accentColor.opacity(0.45)).frame(height: 1)
                Text("\(count) unread")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                    .fixedSize()
                Rectangle().fill(Color.accentColor.opacity(0.45)).frame(height: 1)
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, 3)
        .help("Jump to latest")
        .accessibilityLabel("\(count) unread messages")
    }
}

/// Honest marker for a captured unread count whose first row is older than
/// the bounded transcript window. Its action requests one older page; the
/// boundary is recomputed after that merge and remains bounded if necessary.
struct BoundedUnreadDivider: View {
    let label: String
    let actionTitle: String
    let onLoadEarlier: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color.accentColor.opacity(0.45)).frame(height: 1)
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(Color.accentColor)
                .lineLimit(1)
                .fixedSize()
            Button(actionTitle, action: onLoadEarlier)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .buttonStyle(.borderless)
            Rectangle().fill(Color.accentColor.opacity(0.45)).frame(height: 1)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityHint("Loads one earlier message page")
    }
}

/// Compact snooze chooser for the selected row (S key). Keyboard-native:
/// each option carries its letter, matching the work-inbox shortcuts.
/// Deadlines are absolute — "tomorrow" means the next 09:00 local, not +16 h.
struct SnoozePanel: View {
    let rowID: Int64
    let onDismiss: () -> Void
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("SNOOZE")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.top, 8)
                .accessibilityAddTraits(.isHeader)
            ForEach(SnoozeOption.all) { option($0) }
        }
        .padding(.bottom, 4)
        .frame(width: 210)
        .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary)))
    }

    private func option(_ option: SnoozeOption) -> some View {
        Button {
            Task {
                if await state.snoozeMessage(rowID: rowID, until: option.until()) { onDismiss() }
            }
        } label: {
            HStack {
                Text(option.title).font(.system(size: 12, design: .monospaced))
                Spacer()
                Text(String(option.key).uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Snooze \(option.label)")
    }
}

/// Reaction picker for the selected row (E key); 1–6 pick by keyboard.
struct ReactionPanel: View {
    let rowID: Int64
    /// The reaction already given: picking it again takes it back.
    let mine: String?
    let onDismiss: () -> Void
    @EnvironmentObject var state: AppState

    /// Quick reactions — shared with the row context menu and MessageList's
    /// number-key handling.
    static let emojis = ["👍", "❤️", "😂", "✅", "🙏", "😮"]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(Self.emojis.enumerated()), id: \.element) { index, emoji in
                Button {
                    Task {
                        await state.react(rowID: rowID, emoji: emoji == mine ? "" : emoji)
                        onDismiss()
                    }
                } label: {
                    VStack(spacing: 1) {
                        Text(emoji)
                            .font(.system(size: 18))
                        Text("\(index + 1)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(emoji == mine ? Color.accentColor.opacity(0.35) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(emoji == mine ? "Remove your reaction" : "React with \(emoji)")
                .accessibilityAddTraits(emoji == mine ? .isSelected : [])
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary)))
    }
}

/// Isolated composer: keystrokes re-render only this view, never the
/// 200-row transcript list above it. Typing "@…" in a group opens a member
/// mention popup (↑/↓ to choose, Tab / Return / click to accept).
struct ComposerBar: View {
    /// Owning chat: switching chats must clear the mention popup, but the
    /// DRAFT is preserved per chat in state.draftStore — peeking at another
    /// conversation must not lose a half-typed message.
    let chatJID: String
    /// Same size as the transcript above: what is typed reads like what is sent.
    let fontSize: Double
    @EnvironmentObject var state: AppState
    @State private var draft = ""
    @State private var fieldFocused = false
    /// Picked-but-not-sent files. Two-step attach: paperclip, paste and
    /// drop only stage; the user types a caption, Enter / send ships them
    /// together (the caption rides on the first file).
    @State private var attachments: [URL] = []
    @StateObject private var mediaSubmitAction = ComposerMediaSubmitAction()
    @State private var mentionMembers: [APIClient.GroupMember] = []
    @State private var mentionPrefix = ""
    @State private var mentionActive = false
    /// Highlighted suggestion: the one Return and Tab accept.
    @State private var mentionIndex = 0

    /// Members matching the typed "@prefix" (empty prefix = first few).
    private var mentionSuggestions: [APIClient.GroupMember] {
        guard mentionActive else { return [] }
        return MentionQuery.matches(mentionPrefix, in: mentionMembers.map { label(for: $0) })
            .map { mentionMembers[$0] }
    }

    private func label(for m: APIClient.GroupMember) -> String {
        state.mentionLabel(for: m.jid, fallback: m.display_name)
    }

    var body: some View {
        VStack(spacing: 6) {
            replyBanner
            attachmentStrip
            inputRow
        }
        .padding(10)
        .onAppear {
            draft = state.draftStore[chatJID] ?? ""
            attachments = state.stagedFiles[chatJID] ?? []
        }
        .onChange(of: attachments) { _, files in
            // Files on their way are not waiting: submit() settles them.
            if !mediaSubmitAction.isSubmitting { state.stagedFiles[chatJID] = files }
        }
        .onChange(of: draft) { _, d in
            if state.draftStore[chatJID] != d {
                mediaSubmitAction.noteCompositionChanged(for: chatJID)
            }
            state.draftStore[chatJID] = d
            updateMentionState(d)
        }
        .onChange(of: state.composerFocusRequest) { _, _ in
            fieldFocused = true
        }
        .onChange(of: state.draftPrefillRequest) { _, _ in
            // wa.me ?text= prefill landed after open(); pick it up even
            // when chatJID didn't change (chat already open).
            let stored = state.draftStore[chatJID] ?? ""
            if draft != stored {
                draft = stored
            }
        }
        .onChange(of: fieldFocused) { _, focused in
            // The ⌘V dispatcher (replaced Edit>Paste command) needs to know
            // whether the composer is the paste target.
            state.composerFieldFocused = focused
            if focused {
                Task { await state.commitRead(chatJID, source: .composerFocus) }
            }
        }
        .onChange(of: state.pendingAttachments) { _, urls in
            guard !urls.isEmpty else { return }
            attach(urls)
            state.pendingAttachments = []
        }
        .onChange(of: state.pendingMentionInsert) { _, label in
            guard let label else { return }
            if let last = draft.last, !last.isWhitespace { draft += " " }
            draft += "@\(label) "
            state.pendingMentionInsert = nil
        }
        .onChange(of: chatJID) { _, newChat in
            draft = state.draftStore[newChat] ?? ""
            // Staged files belong to the chat they were picked in, and wait there.
            attachments = state.stagedFiles[newChat] ?? []
            mentionActive = false
            mentionPrefix = ""
            // Roster MUST follow the chat: mentionMembers is @State fetched
            // lazily (only when empty), so without this the PREVIOUS group's
            // members kept popping up — even in direct chats.
            mentionMembers = []
        }
        .onChange(of: mentionPrefix) { _, _ in mentionIndex = 0 }
        .onDisappear { mentionActive = false }
    }

    @ViewBuilder
    private var replyBanner: some View {
        if let reply = state.reply(for: chatJID) {
            HStack(spacing: 8) {
                Rectangle().fill(Color.accentColor).frame(width: 2, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.nameFor(reply.sender_jid)).font(.caption.bold())
                    Text(Self.quoteText(reply, in: state))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                Spacer()
                Button {
                    state.clearReply(for: chatJID)
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Cancel reply (Esc)")
                .accessibilityLabel("Cancel reply")
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.35)))
        }
    }

    private static func quoteText(_ message: Message, in state: AppState) -> String {
        if let text = message.text, !text.isEmpty { return state.previewLine(text) }
        return message.media.map { MediaText.label(kind: $0.kind, filename: $0.filename) } ?? ""
    }

    /// Icon for a staged attachment, by MIME family (UTType lookup with the
    /// same fallback rules as the send path).
    static func attachIcon(for url: URL) -> String {
        switch AppState.mime(forExtension: url.pathExtension) {
        case let m where m.hasPrefix("image/"): return "photo"
        case let m where m.hasPrefix("video/"): return "film"
        case let m where m.hasPrefix("audio/"): return "waveform"
        default: return "doc"
        }
    }

    /// Staged files waiting to be sent: one chip per file (thumbnail for
    /// images) in the reply banner's quiet style. Chips lock while a send is
    /// in flight — the batch was captured when it started.
    @ViewBuilder
    private var attachmentStrip: some View {
        if !attachments.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if attachments.count > 1 {
                    HStack(spacing: 8) {
                        Text(attachmentStatus)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !mediaSubmitAction.isSubmitting {
                            Button("Remove all") { removeAllAttachments() }
                                .font(.system(size: 10, design: .monospaced))
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(attachments, id: \.self) { url in
                            AttachmentChip(url: url, removable: !mediaSubmitAction.isSubmitting) {
                                removeAttachment(url)
                            }
                        }
                    }
                }
                .frame(height: 30)
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.35)))
        }
    }

    private var attachmentStatus: String {
        if mediaSubmitAction.isSubmitting {
            return "Sending \(mediaSubmitAction.sendingIndex) of \(mediaSubmitAction.sendingTotal)…"
        }
        return "\(attachments.count) files. Your text becomes the first file's caption."
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if mediaSubmitAction.isSubmitting || state.sendingMedia {
                ProgressView().controlSize(.small).padding(.bottom, 10)
            }
            toolButton("paperclip", label: "Attach files",
                       help: "Attach files. You can also paste or drop them here.", action: pickFiles)
            toolButton("face.smiling", label: "Emoji and symbols",
                       help: "Emoji and symbols (⌃⌘Space)", action: showEmojiPicker)
            inputField
            Button(action: { Task { await submit() } }) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(canSend ? Color.accentColor : .secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .help("Send (Return). Shift-Return starts a new line.")
            .accessibilityLabel("Send")
            .padding(.bottom, 3)
        }
    }

    private func toolButton(_ icon: String, label: String, help: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
        .padding(.bottom, 3)
    }

    /// The system picker types into the first responder, so the field takes
    /// focus first.
    private func showEmojiPicker() {
        state.composerFocusRequest += 1
        DispatchQueue.main.async { NSApp.orderFrontCharacterPalette(nil) }
    }

    private var canSend: Bool {
        mediaSubmitAction.isSubmitting == false &&
            state.sendingMedia == false &&
            (!attachments.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// Two-step attach: the panel only PICKS (any files — documents, video,
    /// audio, images; the core maps each MIME to the right WhatsApp kind).
    /// Caption is typed afterwards in the normal composer; Enter (or the
    /// plane) ships files + text together.
    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        attach(panel.urls)
    }

    /// Shared attach path for picker, clipboard paste and drops: stage the
    /// files (deduplicated, folders skipped, capped per send) and drop the
    /// caret into the caption field. Bumping the focus request (instead of
    /// setting fieldFocused directly) is what actually focuses the
    /// NSTextView via MentionTextView's focusRequest.
    private func attach(_ urls: [URL]) {
        guard !mediaSubmitAction.isSubmitting else {
            state.toast = "Wait for the current files to finish sending"
            return
        }
        let files = urls.filter {
            $0.isFileURL && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        }
        guard !files.isEmpty else {
            state.toast = "Folders can't be sent — pick the files inside"
            return
        }
        var staged = attachments
        for url in files where !staged.contains(url) {
            guard staged.count < AppState.maxAttachmentsPerSend else {
                state.toast = "Up to \(AppState.maxAttachmentsPerSend) files per send"
                break
            }
            staged.append(url)
        }
        guard staged != attachments else { return }
        mediaSubmitAction.noteCompositionChanged(for: chatJID)
        attachments = staged
        state.composerFocusRequest += 1
    }

    private func removeAttachment(_ url: URL) {
        mediaSubmitAction.noteCompositionChanged(for: chatJID)
        attachments.removeAll { $0 == url }
    }

    private func removeAllAttachments() {
        mediaSubmitAction.noteCompositionChanged(for: chatJID)
        attachments = []
    }

    private var inputField: some View {
        VStack(spacing: 4) {
            let suggestions = mentionSuggestions
            if !suggestions.isEmpty {
                mentionPopup(suggestions)
            }
            ZStack(alignment: .topLeading) {
                MentionTextView(
                    text: $draft,
                    resolvedLabels: Array(state.mentionTargets.values),
                    font: .monospacedSystemFont(ofSize: fontSize, weight: .regular),
                    spokenLabel: "Message \(state.chatTitle(chatJID))",
                    onCommand: handleCommand,
                    onEnter: { Task { await submit() } },
                    onFocusChange: { fieldFocused = $0 },
                    onFileDrop: { attach($0) },
                    focusRequest: state.composerFocusRequest
                )
                // Placeholder: an NSTextView has none of its own. Offsets
                // mirror TextKit's line-fragment padding.
                if draft.isEmpty {
                    Text("Message \(state.chatTitle(chatJID))…")
                        .font(.system(size: fontSize, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(EdgeInsets(top: 0, leading: 5, bottom: 0, trailing: 10))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.35)))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(fieldFocused ? Color.accentColor.opacity(0.6) : .clear))
        }
    }

    /// Keys the popup and the reply banner use while the field has focus.
    private func handleCommand(_ command: ComposerCommand) -> Bool {
        let suggestions = mentionSuggestions
        switch command {
        case .up where !suggestions.isEmpty:
            mentionIndex = (highlighted(in: suggestions) + suggestions.count - 1) % suggestions.count
        case .down where !suggestions.isEmpty:
            mentionIndex = (highlighted(in: suggestions) + 1) % suggestions.count
        case .accept where !suggestions.isEmpty, .tab where !suggestions.isEmpty:
            acceptMention(suggestions[highlighted(in: suggestions)])
        case .cancel where mentionActive && !suggestions.isEmpty:
            mentionActive = false
        case .cancel where state.reply(for: chatJID) != nil:
            state.clearReply(for: chatJID)
        default:
            return false
        }
        return true
    }

    /// The list can shrink under the highlight while the roster loads.
    private func highlighted(in suggestions: [APIClient.GroupMember]) -> Int {
        min(mentionIndex, suggestions.count - 1)
    }

    /// The popup never takes the keyboard: the field keeps it and passes
    /// ↑ ↓ Return Tab Esc on (`handleCommand`).
    private func mentionPopup(_ suggestions: [APIClient.GroupMember]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.jid) { index, member in
                mentionRow(member, highlighted: index == highlighted(in: suggestions))
            }
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        .padding(.bottom, 2)
    }

    private func mentionRow(_ m: APIClient.GroupMember, highlighted: Bool) -> some View {
        Button {
            acceptMention(m)
        } label: {
            HStack(spacing: 6) {
                Text(mentionRowTitle(m))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(IRCPalette.nickColor(state.nickColorKey(for: m.jid)))
                    .lineLimit(1)
                if let role = GroupRole.label(m.role) {
                    Text(role)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if highlighted {
                    Text("⏎")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(highlighted ? Color.accentColor.opacity(0.25) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }

    private func mentionRowTitle(_ m: APIClient.GroupMember) -> String {
        "@" + label(for: m)
    }

    /// Track the trailing "@token" being typed; (re)try the member load
    /// while it's empty — a failed fetch must not kill autocomplete.
    private func updateMentionState(_ d: String) {
        guard let prefix = MentionQuery.prefix(in: d) else {
            mentionActive = false
            mentionPrefix = ""
            return
        }
        mentionPrefix = prefix
        if !mentionActive {
            mentionActive = true
            mentionIndex = 0 // an empty "@" twice changes no prefix
        }
        if mentionMembers.isEmpty {
            let chat = chatJID
            Task {
                let members = await state.mentionCandidates(for: chat)
                // A slow roster must not land in the next chat's composer.
                guard state.selectedChat == chat else { return }
                mentionMembers = members
            }
        }
    }

    private func acceptMention(_ m: APIClient.GroupMember) {
        let label = label(for: m)
        guard let completed = MentionQuery.completed(draft, with: label) else { return }
        draft = completed
        state.setMentionTarget(m.jid, label: label, for: chatJID)
        mentionActive = false
        mentionPrefix = ""
    }

    private func submit() async {
        guard !mediaSubmitAction.isSubmitting else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty, state.acceptsSend() else { return }
        // Attachment flow: files + caption (draft) leave together.
        if !attachments.isEmpty {
            let ownerChatJID = chatJID
            let files = attachments
            // On their way: reopening the chat meanwhile must not offer them
            // again, or they would go out twice.
            state.stagedFiles[ownerChatJID] = nil
            let outcome = await mediaSubmitAction.submit(
                chatJID: ownerChatJID,
                draft: draft,
                attachmentURLs: attachments,
                caption: text,
                send: { request in
                    await state.sendAttachment(
                        url: request.attachmentURL,
                        caption: request.caption,
                        in: request.chatJID
                    )
                },
                completionState: {
                    ComposerMediaCompositionSnapshot(
                        ownerDraft: state.draftStore[ownerChatJID],
                        visibleChatJID: state.selectedChat ?? "",
                        visibleDraft: draft,
                        visibleAttachmentURLs: attachments
                    )
                }
            )
            if outcome.completion.clearsOwnerDraft {
                state.draftStore[ownerChatJID] = ""
            }
            if outcome.completion.clearsVisibleDraft {
                draft = ""
                mentionActive = false
            }
            let unsent = files.filter { !outcome.sentURLs.contains($0) }
            if state.selectedChat == ownerChatJID {
                attachments.removeAll { outcome.sentURLs.contains($0) }
                // Left and came back while they were sent: the strip is empty.
                if attachments.isEmpty { attachments = unsent }
                state.stagedFiles[ownerChatJID] = attachments
            } else if state.screen == .main {
                state.stagedFiles[ownerChatJID] = unsent
            }
            return
        }
        draft = ""
        mentionActive = false
        if state.reply(for: chatJID) != nil {
            await state.sendReply(text, in: chatJID)
        } else {
            await state.send(text, in: chatJID)
        }
    }
}

/// One staged file in the composer strip: image thumbnail (ImageIO
/// downsample in a detached task, never full pixels) or a kind icon, the
/// file name, and a remove button.
private struct AttachmentChip: View {
    let url: URL
    let removable: Bool
    let onRemove: () -> Void
    @State private var thumbnail: NSImage?

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().scaledToFill()
                } else {
                    Image(systemName: ComposerBar.attachIcon(for: url)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 24, height: 24)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            Text(url.lastPathComponent)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160, alignment: .leading)
            if removable {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove \(url.lastPathComponent)")
                .accessibilityLabel("Remove \(url.lastPathComponent)")
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary.opacity(0.5)))
        .task(id: url) {
            guard AppState.mime(forExtension: url.pathExtension).hasPrefix("image/") else { return }
            let decoded = await Task.detached(priority: .utility) {
                AppState.downsampledImage(url: url, maxPixel: 64)
            }.value
            thumbnail = decoded?.image
        }
    }
}

/// Equatable row, fed values only: a bubble that observed AppState re-ran its
/// body (and its text and media children) on every state change — every
/// incoming event in any chat re-rendered every visible row of the open one.
struct MessageBubble: View, Equatable {
    /// Everything a row shows that comes from the contact directory.
    struct Labels: Equatable {
        var nick: String
        var nickColorKey: String
        /// Quoted text with bare mention tokens resolved (nil: no quote).
        var quote: String?
        var replyAuthor: String
        var ownUserPart: String
        var reactions: [ReactionChip]
        /// Bumps when contact names reload: re-renders mention labels.
        var namesVersion: Int

        @MainActor init(_ m: Message, from state: AppState, ownReactors: Set<String>) {
            nick = state.ircNick(for: m)
            nickColorKey = m.from_me ? "" : state.nickColorKey(for: m.sender_jid)
            if let quoted = m.quoted_text, !quoted.isEmpty {
                quote = state.previewLine(quoted)
                replyAuthor = state.nameFor(m.reply_to_sender ?? "")
            } else {
                quote = nil
                replyAuthor = ""
            }
            reactions = ReactionChip.chips(for: m, own: ownReactors, in: state)
            ownUserPart = state.ownJID.map { String($0.prefix(while: { $0 != "@" })) } ?? ""
            namesVersion = state.contactNamesVersion
        }
    }

    let message: Message
    var highlighted: Bool = false
    var timeColumn: CGFloat = 62
    var nickColumn: CGFloat = 72
    var fontSize: Double = 12.5
    var rowPadding: CGFloat = 0.5
    let labels: Labels
    /// Between the nick and everything right of it: one character's width, so
    /// "Ann Lee" and the first word never read as one.
    private static let textInset: CGFloat = 8

    /// Action target only: never read while rendering.
    let actions: AppState
    var onJumpQuote: (String) -> Void = { _ in }
    @State private var quoteHover = false

    static func == (lhs: MessageBubble, rhs: MessageBubble) -> Bool {
        lhs.message == rhs.message && lhs.highlighted == rhs.highlighted
            && lhs.timeColumn == rhs.timeColumn && lhs.nickColumn == rhs.nickColumn
            && lhs.fontSize == rhs.fontSize && lhs.rowPadding == rhs.rowPadding
            && lhs.labels == rhs.labels
    }

    /// weechat-style table row: fixed right-aligned time column, fixed
    /// right-aligned nick column, then the text — so every message starts at
    /// the same x and wraps align under the text column.
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(DisplayDate.time(message.timestamp))
                .font(.system(size: fontSize - 1.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: timeColumn, alignment: .trailing)
                .help(DisplayDate.full(message.timestamp))
                .accessibilityHidden(true) // part of the sender's label

            SenderNick(name: labels.nick, color: nickColor, size: fontSize)
                .frame(width: nickColumn + 12, alignment: .topTrailing)
                .padding(.leading, 12)
                .contentShape(Rectangle())
                .onTapGesture { openProfile() }
                .help(message.from_me ? "" : "Show profile")
                .accessibilityLabel(spokenHeader)
                .accessibilityAddTraits(message.from_me ? [] : .isButton)

            VStack(alignment: .leading, spacing: 0) {
                if let quoted = labels.quote {
                    // Quoted text carries raw mention tokens (the quoted
                    // message's own mentioned_jids are gone) — Labels
                    // resolved numeric tokens through the contact index.
                    quoteLine(quoted)
                        .onTapGesture { onJumpQuote(message.reply_to_id ?? "") }
                        .onHover { quoteHover = $0 }
                        .opacity(quoteHover ? 1 : 0.85)
                        .help("Jump to the quoted message")
                        .accessibilityAddTraits(.isButton)
                }
                if hasText { line }
                failedLine
                mediaAttachment
                // A bare photo has no words: its marks go under it, and
                // without marks there is no empty line beside the nick.
                if !hasText && IRCLineText.hasMarks(message) { line }
                reactionChips
            }
        }
        .padding(.vertical, rowPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(highlightBackground)
        .contextMenu { menu }
        .onAppear { actions.messageRowDidAppearProxy(rowID: message.id) }
    }

    private var hasText: Bool { IRCLineText.hasText(message) }

    private var line: some View {
        IRCLineText(message: message, fontSize: fontSize,
                    ownUserPart: labels.ownUserPart,
                    namesVersion: labels.namesVersion, names: actions)
            .padding(.leading, Self.textInset)
    }

    private func openProfile() {
        guard !message.from_me else { return }
        actions.openProfileRequest(for: message.sender_jid, in: message.chat_jid)
    }

    /// "Ann Lee, 14:05, edited, starred": who, when and the states the line
    /// shows as glyphs. The text itself stays its own element, or VoiceOver
    /// could not reach the links in it.
    private var spokenHeader: String {
        var parts = [message.from_me ? "You" : labels.nick, DisplayDate.time(message.timestamp)]
        if message.has_mention && !message.from_me { parts.append("mentions you") }
        if message.forwarded == true { parts.append("forwarded") }
        if (message.edited_ts ?? 0) > 0 { parts.append("edited") }
        if message.starred == true { parts.append("starred") }
        if message.done == true { parts.append("done") }
        if message.from_me {
            switch message.receipt_status {
            case "pending": parts.append("sending")
            case "failed": parts.append("not sent")
            case let status?: parts.append(status)
            case nil: break
            }
        }
        return parts.joined(separator: ", ")
    }

    private var nickColor: Color {
        message.from_me ? IRCPalette.ownColor : IRCPalette.nickColor(labels.nickColorKey)
    }

    /// weechat highlight: lines that mention you get a full-row tint.
    private var rowTint: Color? {
        message.has_mention && !message.from_me
            ? Color(red: 0.9, green: 0.7, blue: 0.1).opacity(0.14)
            : nil
    }

    /// Jump-flash (quote reply / inbox / search anchor): accent tint PLUS a
    /// 3 pt left bar — unmistakable at a glance, and distinct from the
    /// mention wash and keyboard selection.
    @ViewBuilder
    private var highlightBackground: some View {
        if highlighted {
            HStack(spacing: 0) {
                Rectangle().fill(Color.accentColor).frame(width: 3)
                Color.accentColor.opacity(0.20)
            }
        } else if let tint = rowTint {
            tint
        }
    }

    /// Reply quote: gray `↩ nick: text` above the message, text-column aligned.
    private func quoteLine(_ quoted: String) -> some View {
        (Text("↩ ").foregroundColor(.secondary)
            .font(.system(size: fontSize - 1.5, design: .monospaced))
        + Text(labels.replyAuthor).foregroundColor(.secondary)
            .font(.system(size: fontSize - 1.5, weight: .semibold, design: .monospaced))
        + Text(": ").foregroundColor(.secondary)
            .font(.system(size: fontSize - 1.5, design: .monospaced))
        + Text(quoted).foregroundColor(.secondary)
            .font(.system(size: fontSize - 1.5, design: .monospaced)))
            .lineLimit(1)
            .padding(.leading, Self.textInset)
    }

    @ViewBuilder
    private var mediaAttachment: some View {
        if let media = message.media, !message.revoked {
            MediaBubble(message: message, media: media, previews: actions.mediaPreviews,
                        fontSize: fontSize, actions: actions)
                .padding(.leading, Self.textInset)
                .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private var reactionChips: some View {
        if !labels.reactions.isEmpty {
            HStack(spacing: 4) {
                ForEach(labels.reactions, id: \.emoji) { chip in
                    ReactionChipView(chip: chip) {
                        Task { await actions.react(rowID: message.id, emoji: chip.mine ? "" : chip.emoji) }
                    }
                }
            }
            .padding(.leading, Self.textInset).padding(.vertical, 2)
        }
    }

    /// Failed sends must be unmissable and one-click fixable. Retry only
    /// exists for plain text rows: retrySend re-sends the text, and media
    /// bytes are gone after the first attempt (a captioned image would
    /// resend as bare text — wrong content). Media failures say "re-attach".
    private var canRetry: Bool {
        message.media == nil && !(message.text ?? "").isEmpty
    }

    @ViewBuilder
    private var failedLine: some View {
        if message.from_me && message.receipt_status == "failed" {
            HStack(spacing: 6) {
                Text("✗ not sent")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(red: 1, green: 0.45, blue: 0.42))
                if canRetry {
                    Button("Retry") { Task { await actions.retrySend(message) } }
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        .help("Send again")
                } else {
                    Text("attach the file again to resend it")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, Self.textInset)
            .padding(.top, 1)
        }
    }

    private var menu: some View {
        Group {
            // Media failures get no Retry: bytes are gone after the first
            // attempt; the row's inline line tells the user to re-attach.
            if canRetry && RetryOwnershipPolicy.chat(for: message) != nil {
                Button("Retry Send") { Task { await actions.retrySend(message) } }
                Divider()
            }
            if isStored && !message.revoked {
                Button("Reply") {
                    actions.setReply(message, for: message.chat_jid)
                    actions.composerFocusRequest += 1
                }
                    .keyboardShortcut("r", modifiers: [])
            }
            if let text = message.text, !text.isEmpty {
                Button("Copy Message") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
            if let media = message.media, !message.revoked {
                Button(media.kind == "image" ? "Save Photo…" : "Save File…") {
                    Task { await actions.saveMediaToDisk(message) }
                }
            }
            if message.from_me && !message.revoked && isStored {
                Button("Delete…") { actions.requestDeleteMessage(message) }
            }
            if message.chat_jid.hasSuffix("@g.us") && !message.from_me {
                Button("Mention @\(labels.nick)") {
                    actions.insertMention(from: message)
                }
            }
            if isStored { workItems }
        }
    }

    /// Optimistic rows have negative ids until the core has the message:
    /// every action on one would fail with "not found".
    private var isStored: Bool { message.id > 0 }

    private var workItems: some View {
        Group {
            Divider()
            if !message.revoked {
                Menu("React") {
                    ForEach(ReactionPanel.emojis, id: \.self) { emoji in
                        Button(emoji) { Task { await actions.react(rowID: message.id, emoji: emoji) } }
                    }
                    if labels.reactions.contains(where: \.mine) {
                        Divider()
                        Button("Remove My Reaction") { Task { await actions.react(rowID: message.id, emoji: "") } }
                    }
                }
                Divider()
            }
            Button(message.done == true ? "Mark Not Done" : "Done") {
                Task { await actions.markDone(message, done: !(message.done ?? false)) }
            }
                .keyboardShortcut("d", modifiers: [])
            Menu("Snooze") {
                ForEach(SnoozeOption.all) { option in
                    Button(option.title) {
                        Task { await actions.snoozeMessage(rowID: message.id, until: option.until()) }
                    }
                }
            }
            Button(message.starred == true ? "Unstar" : "Star") {
                Task { await actions.starMessage(message) }
            }
        }
    }

}

/// The sender column. Same rule as `ListName`: on the accent-colored
/// keyboard selection the nick drops its own color.
private struct SenderNick: View {
    let name: String
    let color: Color
    let size: Double
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Text(name)
            .font(.system(size: size, weight: .semibold, design: .monospaced))
            .foregroundStyle(prominence == .increased ? Color.primary : color)
            .lineLimit(2)
            .multilineTextAlignment(.trailing)
    }
}

/// One emoji under a message: how many gave it, who, and whether I did.
struct ReactionChip: Equatable {
    let emoji: String
    let count: Int
    let mine: Bool
    /// "You, Ann Lee"
    let names: String

    @MainActor static func chips(for message: Message, own: Set<String>, in state: AppState) -> [ReactionChip] {
        guard let reactions = message.reactions, !reactions.isEmpty else { return [] }
        return Dictionary(grouping: reactions, by: \.emoji)
            .map { emoji, given in
                let mine = given.contains { own.contains($0.reactor_jid) }
                let others = given.filter { !own.contains($0.reactor_jid) }.map { state.nameFor($0.reactor_jid) }
                return ReactionChip(emoji: emoji, count: given.count, mine: mine,
                                    names: NameList.text((mine ? ["You"] : []) + others.sorted()))
            }
            .sorted { ($0.count, $1.emoji) > ($1.count, $0.emoji) }
    }
}

/// Click adds the same reaction, or takes the own one back.
private struct ReactionChipView: View {
    let chip: ReactionChip
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(chip.count > 1 ? "\(chip.emoji) \(chip.count)" : chip.emoji)
                .font(.system(size: 12, weight: chip.mine ? .bold : .regular, design: .monospaced))
                .padding(.horizontal, 7).padding(.vertical, 1)
                .background(Capsule().fill(chip.mine ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.08)))
                .overlay(Capsule().strokeBorder(chip.mine ? Color.accentColor.opacity(0.8) : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("\(chip.names) · click to \(chip.mine ? "remove yours" : "add yours")")
        .accessibilityLabel("\(chip.emoji), \(chip.names)")
        .accessibilityHint(chip.mine ? "Removes your reaction" : "Adds your reaction")
    }
}

/// Observes the preview store, not AppState: the List never rebuilds this row
/// for a decode or a load starting (only for a Message change), and AppState
/// traffic must not re-render it. AppState is an action target only.
struct MediaBubble: View {
    static let pictureBox = CGSize(width: 220, height: 200)

    let message: Message
    let media: MessageMedia
    @ObservedObject var previews: MediaPreviewStore
    let fontSize: Double
    let actions: AppState

    private var isPicture: Bool { media.kind == "image" || media.kind == "sticker" }

    private var pictureSize: CGSize {
        // Undeclared size: take it from the pixels once they are here.
        let declared = (media.width ?? 0) > 0 && (media.height ?? 0) > 0
        return MediaText.fittedSize(width: declared ? media.width : image.map { Int($0.size.width) },
                                    height: declared ? media.height : image.map { Int($0.size.height) },
                                    in: Self.pictureBox)
    }

    private var image: NSImage? { previews.images[message.id] }
    private var busy: Bool { previews.loading.contains(message.id) }
    /// The file behind a "downloaded" row is gone again.
    private var missing: Bool { previews.missing.contains(message.id) }

    var body: some View {
        if isPicture, let image {
            picture(image)
        } else if busy {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Downloading \(title)…")
                    .font(.system(size: fontSize - 1, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.vertical, 5)
        } else if isPicture, media.state == "downloaded", !missing {
            // Already on this Mac: shown without asking. The space is
            // reserved, so nothing below moves when it arrives.
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.primary.opacity(0.06))
                .frame(width: pictureSize.width, height: pictureSize.height)
                .task(id: message.id) { await actions.showLocalPreview(message) }
                .accessibilityLabel("\(title), loading")
        } else if isPicture {
            fileButton(detail: detail, icon: icon, trailing: failed ? "arrow.clockwise" : "arrow.down.circle",
                       help: failed ? "The download failed. Click to try again." : "Click to show it here") {
                await actions.ensureMedia(message)
            }
        } else {
            fileButton(detail: detail, icon: icon, trailing: failed ? "arrow.clockwise" : "square.and.arrow.down",
                       help: failed ? "The download failed. Click to try again." : "Click to save it to this Mac…") {
                await actions.saveMediaToDisk(message)
            }
        }
    }

    private func picture(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            // Stickers are drawn art; smoothing a photo is what it needs.
            .interpolation(media.kind == "sticker" ? .none : .medium)
            .scaledToFit()
            .frame(width: pictureSize.width, height: pictureSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .onTapGesture { Task { await actions.openPreview(message) } }
            .help("Click to enlarge")
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isButton)
    }

    private func fileButton(detail: String, icon: String, trailing: String, help: String,
                            action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(.secondary)
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .foregroundStyle(failed ? Color.orange : .secondary)
                    .fixedSize()
                Image(systemName: trailing).foregroundStyle(Color.accentColor)
            }
            .font(.system(size: fontSize - 1, design: .monospaced))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 420, alignment: .leading)
        .help(help)
        .accessibilityLabel("\(title), \(detail)")
        .accessibilityHint(help)
    }

    private var failed: Bool { media.state == "failed" }

    private var title: String { MediaText.label(kind: media.kind, filename: media.filename) }

    private var detail: String {
        if failed { return "download failed" }
        return [MediaText.duration(milliseconds: media.duration_ms), MediaText.size(media.size)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var icon: String {
        switch media.kind {
        case "image": return "photo"
        case "sticker": return "face.smiling"
        case "video": return "film"
        case "audio": return "waveform"
        default: return "doc"
        }
    }
}

enum GroupRole {
    static func label(_ role: String?) -> String? {
        switch role {
        case "superadmin": return "owner"
        case "admin": return "admin"
        default: return nil
        }
    }
}

/// The panel beside a transcript. In a group: its members A→Z, mIRC-style; a
/// click drops an @mention into the composer, right-click ▸ View Profile
/// replaces the list until the profile is closed. In a direct chat: the
/// contact's profile.
struct SidePanel: View {
    let chatJID: String
    /// Hides the panel: closing a direct chat's profile leaves nothing in it.
    let onClose: () -> Void
    @EnvironmentObject var state: AppState
    @State private var profile: APIClient.UserProfile?
    /// Number of the latest profile request; slower ones are dropped.
    @State private var profileLoads = 0
    /// Sorted once per roster or name change. Sorting in `body` repeated it
    /// on every AppState change, for groups of up to a thousand people.
    @State private var members: [APIClient.GroupMember] = []
    @State private var query = ""

    /// A filter field is worth its space once the list needs scrolling.
    private static let filterThreshold = 20

    private var isGroup: Bool { chatJID.hasSuffix("@g.us") }

    private func label(_ m: APIClient.GroupMember) -> String {
        state.mentionLabel(for: m.jid, fallback: m.display_name)
    }

    var body: some View {
        Group {
            if let profile {
                ProfileView(profile: profile, chatJID: chatJID) {
                    if isGroup { self.profile = nil } else { onClose() }
                }
            } else if isGroup {
                memberList
            } else {
                DelayedView { ProgressView().controlSize(.small) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if !isGroup && state.profileRequest == nil { loadProfile(chatJID, role: nil) }
        }
        .onChange(of: chatJID) { _, _ in
            profile = nil
            query = ""
        }
        // `initial`: a nick click with the panel hidden creates this view
        // with the request already set — there is no change to observe.
        .onChange(of: state.profileRequest, initial: true) { _, req in
            guard let req, req.chatJID == chatJID else { return }
            state.profileRequest = nil // consume
            loadProfile(req.jid, role: nil)
        }
        .onChange(of: state.chatMembers[chatJID], initial: true) { _, _ in sortMembers() }
        .onChange(of: state.contactNamesVersion) { _, _ in sortMembers() }
    }

    private func sortMembers() {
        members = (state.chatMembers[chatJID] ?? [])
            .map { (label: label($0), member: $0) }
            .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
            .map(\.member)
    }

    private var shownMembers: [APIClient.GroupMember] {
        let wanted = query.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return members }
        return members.filter { label($0).localizedStandardContains(wanted) }
    }

    private var memberList: some View {
        VStack(spacing: 0) {
            HStack {
                Text(members.isEmpty ? "Members" : "Members · \(members.count)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            if members.count > Self.filterThreshold {
                TextField("Filter members", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .padding(.horizontal, 10).padding(.bottom, 6)
            }
            Divider()
            List(shownMembers) { memberRow($0) }
                .listStyle(.plain)
                .overlay { memberPlaceholder }
        }
    }

    @ViewBuilder
    private var memberPlaceholder: some View {
        if members.isEmpty {
            if state.failedMembers.contains(chatJID) {
                VStack(spacing: 8) {
                    Text("Couldn't load the members")
                        .font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Try Again") { Task { await state.loadMembers(for: chatJID) } }
                }
                .padding(12)
            } else if state.chatMembers[chatJID] != nil {
                // WhatsApp lists nobody, such as in a group you have left.
                Text("No members to show").font(.callout).foregroundStyle(.secondary)
            } else {
                DelayedView { ProgressView().controlSize(.small) }
            }
        } else if shownMembers.isEmpty {
            Text("Nobody named “\(query)”")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(12)
        }
    }

    private func loadProfile(_ jid: String, role: String?) {
        let chat = chatJID
        profileLoads += 1
        let load = profileLoads
        Task { @MainActor in
            var p = try? await state.apiClient?.profile(jid: jid, group: isGroup ? chat : nil)
            if p == nil {
                // Network/profile fetch failed: fall back to what we know
                // locally so the panel still opens instead of doing nothing.
                let name = state.nameFor(jid)
                p = APIClient.UserProfile(jid: jid, lid: nil, full_name: name,
                                          push_name: nil, business_name: nil,
                                          role: role, picture_url: nil)
            }
            // Another chat or another member was picked meanwhile.
            guard state.selectedChat == chat, load == profileLoads else { return }
            profile = p
        }
    }

    private var mentionActions: MemberMentionActionRouter {
        MemberMentionActionRouter(
            setMentionTarget: { jid, label, chatJID in
                state.setMentionTarget(jid, label: label, for: chatJID)
            },
            queueInsertion: { state.pendingMentionInsert = $0 }
        )
    }

    private func memberRow(_ m: APIClient.GroupMember) -> some View {
        Button {
            let name = label(m)
            mentionActions.fromMemberRow(
                memberJID: m.jid,
                label: name,
                groupChatJID: chatJID
            )
        } label: {
            HStack(spacing: 4) {
                Text(label(m))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(IRCPalette.nickColor(state.nickColorKey(for: m.jid)))
                    .lineLimit(1)
                Spacer(minLength: 2)
                if let role = GroupRole.label(m.role) {
                    Text(role)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.orange)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(label(m)): click to mention, right-click for the profile")
        .contextMenu {
            Button("View Profile") { loadProfile(m.jid, role: m.role) }
            Button("Mention @\(label(m))") {
                let name = label(m)
                mentionActions.fromMemberContextMenu(
                    memberJID: m.jid,
                    label: name,
                    groupChatJID: chatJID
                )
            }
        }
    }
}

/// Full user profile replacing the nick panel: photo, names, phone, LID,
/// role, quick actions. Close returns to the member list. Tapping the photo
/// opens a full-size preview.
struct ProfileView: View {
    let profile: APIClient.UserProfile
    let chatJID: String
    let onClose: () -> Void
    @EnvironmentObject var state: AppState
    @State private var photoPreview: URL?

    private var isGroup: Bool { chatJID.hasSuffix("@g.us") }

    private var displayName: String {
        [profile.full_name, profile.push_name, profile.business_name]
            .compactMap { $0 }.first { !$0.isEmpty } ?? AppState.prettyJID(profile.jid)
    }

    private var phone: String {
        AppState.prettyJID(profile.jid)
    }

    private var mentionActions: MemberMentionActionRouter {
        MemberMentionActionRouter(
            setMentionTarget: { jid, label, chatJID in
                state.setMentionTarget(jid, label: label, for: chatJID)
            },
            queueInsertion: { state.pendingMentionInsert = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(isGroup ? "Profile" : "Contact info")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(isGroup ? "Back to members" : "Hide contact info")
                .accessibilityLabel("Close profile")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    avatar
                        .frame(maxWidth: .infinity)
                        .padding(.top, 14)

                    Text(displayName)
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundStyle(IRCPalette.nickColor(state.nickColorKey(for: profile.jid)))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)

                    if isGroup, let role = GroupRole.label(profile.role) {
                        Label("Group \(role)", systemImage: "crown")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity)
                    }

                    Divider().padding(.vertical, 4)

                    field("Phone", phone)
                    if let b = profile.business_name, !b.isEmpty { field("Business", b) }
                    if let p = profile.push_name, !p.isEmpty, p != displayName { field("WhatsApp name", p) }
                    field("JID", profile.jid)
                    if let lid = profile.lid, !lid.isEmpty, lid != profile.jid {
                        field("LID", lid)
                    }

                    if isGroup {
                        Divider().padding(.vertical, 4)

                        VStack(spacing: 6) {
                            Button {
                                mentionActions.fromProfile(
                                    memberJID: profile.jid,
                                    label: displayName,
                                    groupChatJID: chatJID
                                )
                            } label: {
                                Label("Mention", systemImage: "at")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)

                            Button {
                                Task {
                                    state.sidebarTab = .chats
                                    await state.open(profile.jid, source: .mouse)
                                }
                            } label: {
                                Label("Message", systemImage: "paperplane")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
        }
    }

    @ViewBuilder
    private var avatar: some View {
        Group {
            if let urlString = profile.picture_url, let url = URL(string: urlString) {
                // CDN URLs expire (R4): a failed fetch must fall back to the
                // initial-letter avatar, not spin forever.
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    case .failure:
                        initialAvatar
                    default:
                        ProgressView()
                    }
                }
                .frame(width: 96, height: 96)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.quaternary))
                .contentShape(Circle())
                .onTapGesture { photoPreview = url }
                .help("Click to enlarge")
                .accessibilityLabel("Profile photo")
                .accessibilityAddTraits(.isButton)
            } else {
                initialAvatar
            }
        }
        .sheet(isPresented: Binding(
            get: { photoPreview != nil },
            set: { if !$0 { photoPreview = nil } })) {
            PhotoPreviewSheet(url: photoPreview, name: displayName)
        }
    }

    private var initialAvatar: some View {
        ZStack {
            Circle().fill(IRCPalette.nickColor(state.nickColorKey(for: profile.jid)).opacity(0.25))
            Text(String(displayName.prefix(1)).uppercased())
                .font(.system(size: 34, weight: .bold, design: .monospaced))
        }
        .frame(width: 96, height: 96)
        .accessibilityHidden(true) // decorative: the name is right below
    }

    /// Full-size photo preview (the 96 pt avatar is a downscaled render).
    private struct PhotoPreviewSheet: View {
        let url: URL?
        let name: String
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            VStack(spacing: 12) {
                if let url {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().interpolation(.medium).scaledToFit()
                        case .failure:
                            // Photo links expire (R4).
                            Text("Couldn't load the photo")
                                .foregroundStyle(.secondary)
                                .frame(width: 240, height: 240)
                        default:
                            ProgressView().frame(width: 240, height: 240)
                        }
                    }
                    .frame(maxWidth: 560, maxHeight: 560)
                }
                HStack {
                    Text(name)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
            .frame(minWidth: 360, minHeight: 300)
            .background(Color(white: 0.09))
        }
    }

    private func field(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Clicked-image preview: big fitted render + open-full-size escape hatch.
struct ImagePreviewSheet: View {
    @EnvironmentObject var state: AppState

    /// Who and when: the sheet covers the message it came from.
    private func caption(_ message: Message) -> String {
        "\(message.from_me ? "You" : state.nameFor(message.sender_jid)), \(DisplayDate.full(message.timestamp))"
    }

    var body: some View {
        VStack(spacing: 12) {
            if let preview = state.previewImage {
                Image(nsImage: preview.image)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFit()
                    .frame(maxWidth: 900, maxHeight: 640)
                HStack {
                    Text(caption(preview.message))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        Task { await state.saveMediaToDisk(preview.message) }
                    } label: {
                        Label("Save…", systemImage: "square.and.arrow.down")
                    }
                    .help("Save the picture to this Mac")
                    Button("Close") { state.previewImage = nil }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        .frame(minWidth: 480, minHeight: 360)
        .background(Color(white: 0.09))
    }
}
