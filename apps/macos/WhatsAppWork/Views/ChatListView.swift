// Main three-pane layout: sidebar (chats) + transcript + composer.
// Lists use `List` (NSTableView-backed virtualization) per R7 — never
// LazyVStack-in-ScrollView for long data.
import SwiftUI

struct MainView: View {
    @EnvironmentObject var state: AppState
    @State private var columns = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            ChatListView()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        ConnectionStatus(sidecar: state.sidecar, style: .bar)
                        UpdateBar(updater: state.updater)
                    }
                }
                .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 380)
        } detail: {
            detail
                .safeAreaInset(edge: .top, spacing: 0) {
                    // No sidebar, no status: never hide trouble with it.
                    if columns == .detailOnly {
                        ConnectionStatus(sidecar: state.sidecar, style: .bar)
                    }
                }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let chat = state.selectedChat {
            TranscriptView(chatJID: chat)
        } else {
            Group {
                if state.notesOpen {
                    NotesView(notes: state.notes)
                } else {
                    nothingSelected
                }
            }
            .overlay(alignment: .bottom) { ToastView() }
        }
    }

    private var nothingSelected: some View {
        VStack(spacing: 14) {
            Text("Select a conversation")
                .font(.title3).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                hint("⌘K", "Search messages, chats and contacts")
                hint("⌘J", "Next unread chat")
                hint("⌘4", "Work inbox")
                hint("⌘5", "Notes")
                hint("⌘/", "All keyboard shortcuts")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func hint(_ keys: String, _ text: String) -> some View {
        GridRow {
            Text(keys)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .gridColumnAlignment(.trailing)
            Text(text)
                .font(.system(size: 12, design: .monospaced))
        }
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

struct ChatListView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Sidebar", selection: $state.sidebarTab) {
                    Text("Chats").tag(SidebarTab.chats)
                    Text("Inbox").tag(SidebarTab.inbox)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                Button {
                    state.searchOpen = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Search messages, chats and contacts (⌘K)")
                .accessibilityLabel("Search")
                Button {
                    state.toggleFocusMode()
                } label: {
                    Image(systemName: state.focusMode ? "moon.fill" : "moon")
                        .foregroundStyle(state.focusMode ? Color.accentColor : .secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(state.focusMode
                      ? "Focus Mode is on: only work chats notify (⇧⌘F)"
                      : "Focus Mode is off: all chats notify (⇧⌘F)")
                .accessibilityLabel("Focus Mode")
                .accessibilityValue(state.focusMode ? "on, only work chats notify" : "off")
            }
            .padding(.horizontal, 10).padding(.top, 6)
            Divider().padding(.top, 6)
            if state.sidebarTab == .inbox {
                InboxView()
            } else {
                Picker("Filter", selection: filterBinding) {
                    Text("All").tag("all")
                    Text("Unread").tag("unread")
                    Text("Mentions").tag("mentions")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 10).padding(.vertical, 6)
                Divider()
                chatList
            }
        }
    }

    private var filterBinding: Binding<String> {
        Binding(get: { state.chatFilter }, set: { f in
            Task { await state.applyFilter(f) }
        })
    }

    /// Selection tag of the pinned Notes row. JIDs always contain "@", so
    /// this can never collide with a chat.
    static let notesTag = "local:notes"

    /// The List selects chats and the Notes row alike; only real JIDs reach
    /// selectedChat (its observer loads pages and commits reads).
    private var selection: Binding<String?> {
        Binding(get: { state.notesOpen ? Self.notesTag : state.selectedChat },
                set: { tag in
                    if tag == Self.notesTag {
                        state.openNotes()
                    } else {
                        state.selectedChat = tag
                    }
                })
    }

    private var chatList: some View {
        // Rows re-render only when their inputs change, and the time column
        // reads "HH:mm" today but a date afterwards — so the day is an input.
        let today = Calendar.current.startOfDay(for: Date())
        return List(selection: selection) {
            NotesChatListRow(notes: state.notes)
                .tag(Self.notesTag)
            // No .tag(chat.jid): selection uses the ForEach ids (Chat.id is
            // the jid). An explicit tag inside the closure made the List
            // build every loaded row on every update just to read its tag.
            ForEach(state.chats) { chat in
                ChatRow(chat: chat,
                        preview: state.resolveBareMentionTokens(in: chat.last_preview ?? ""),
                        nickKey: chat.kind == "group" ? "" : state.nickColorKey(for: chat.jid),
                        focus: state.focusMode,
                        today: today,
                        actions: state)
                    .equatable()
                    .onAppear {
                        if chat.jid == state.chats.last?.jid {
                            Task { await state.loadMoreChats() }
                        }
                    }
            }
        }
        .listStyle(.sidebar)
        .onKeyPress("j") { moveSelection(1) }
        .onKeyPress("k") { moveSelection(-1) }
        .onKeyPress(.return) {
            guard let jid = state.selectedChat else { return .ignored }
            Task { await state.commitRead(jid, source: .enter) }
            return .handled
        }
        .overlay {
            if state.chats.isEmpty {
                if state.chatsLoaded {
                    emptyState
                } else {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("Waiting for sync…").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onChange(of: state.selectedChat) { _, jid in
            guard let jid else { return }
            let browsing = state.consumeSelectionBrowsing()
            Task {
                await state.loadSelectedChat(jid)
                if !browsing {
                    await state.commitRead(jid, source: .selectionChange)
                }
            }
        }
        .onAppear { finishLaunchAtLoadedRunLoopProxy() }
        .onChange(of: state.chatsLoaded) { _, loaded in
            if loaded { finishLaunchAtLoadedRunLoopProxy() }
        }
        .refreshable { await state.refreshChats() }
    }

    /// Correlation marker after SwiftUI has scheduled the loaded list. Actual
    /// first-frame presentation is measured by Instruments App Launch.
    private func finishLaunchAtLoadedRunLoopProxy() {
        guard state.chatsLoaded else { return }
        DispatchQueue.main.async {
            guard state.chatsLoaded else { return }
            state.loadedChatListDidReachRunLoopProxy()
        }
    }

    /// Loaded-but-empty list: an honest per-filter message, not a spinner
    /// that never stops (the old state read as "broken" on empty filters).
    private var emptyState: some View {
        let (icon, title, subtitle): (String, String, String)
        switch state.chatFilter {
        case "mentions":
            icon = "at"
            title = "No unread mentions"
            subtitle = "You're all caught up. New @mentions appear here while unread.\nHandled mentions live in the Inbox (⌘4)."
        case "unread":
            icon = "envelope.open"
            title = "No unread messages"
            subtitle = "You're all caught up."
        default:
            icon = "bubble.left.and.bubble.right"
            title = "No conversations"
            subtitle = "Chats appear here after the first sync."
        }
        return VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(title).font(.title3.bold())
            Text(subtitle)
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// J/K: fires only while the list has key focus — typing in the composer
    /// is never captured.
    private func moveSelection(_ delta: Int) -> KeyPress.Result {
        state.selectAdjacentChat(delta) ? .handled : .ignored
    }
}

/// Equatable row: chats-array writes (every incoming message bumps it) skip
/// identical rows instead of re-diffing 165 mono-styled rows on old Intel.
/// Everything the row renders arrives as a value — it must not observe
/// AppState, or every state change re-runs every visible row's body and the
/// `==` gate never gets a say.
struct ChatRow: View, Equatable {
    let chat: String
    let chatData: Chat
    /// Preview with bare mention tokens resolved through the contact index.
    let preview: String
    /// Nick-color key for direct chats ("" for groups).
    let nickKey: String
    let focusMode: Bool
    let isWork: Bool
    /// Mute state when the row was built. A timed mute ends without any
    /// change to the chat, so `==` on the chat alone kept the bell crossed.
    let muted: Bool
    /// Start of the current day: flips the time column from "14:05" to
    /// "Yesterday" at midnight without any change to the chat itself.
    let today: Date
    /// Action target only. A plain reference, deliberately not
    /// @EnvironmentObject: reading it never subscribes the row to updates.
    let actions: AppState
    @Environment(\.colorSchemeContrast) private var contrast

    init(chat c: Chat, preview: String, nickKey: String, focus: Bool, today: Date, actions: AppState) {
        chat = c.jid
        chatData = c
        self.preview = preview
        self.nickKey = nickKey
        focusMode = focus
        isWork = (c.is_work ?? false) || (c.is_starred ?? false)
        muted = c.isMuted()
        self.today = today
        self.actions = actions
    }

    static func == (lhs: ChatRow, rhs: ChatRow) -> Bool {
        lhs.chatData == rhs.chatData && lhs.focusMode == rhs.focusMode
            && lhs.preview == rhs.preview && lhs.nickKey == rhs.nickKey
            && lhs.today == rhs.today && lhs.muted == rhs.muted
    }

    var body: some View {
        rowBody
            .opacity(focusMode && !isWork ? (contrast == .increased ? 0.85 : 0.6) : 1)
            .contextMenu { ChatMenuItems(chat: chatData, actions: actions) }
            // One VoiceOver stop per chat, counts and states spoken — the
            // badges and icons alone read as bare numbers and glyph names.
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = [(chatData.kind == "group" ? "Group " : "") + chatTitle]
        if chatData.unread_count > 0 { parts.append("\(chatData.unread_count) unread") }
        if chatData.mentioned_unread > 0 { parts.append("\(chatData.mentioned_unread) unread mentions") }
        if chatData.is_pinned { parts.append("pinned") }
        if muted { parts.append("muted") }
        if chatData.is_starred == true { parts.append("starred") }
        if chatData.is_work == true { parts.append("work") }
        if focusMode && !isWork { parts.append("muted in Focus Mode") }
        if !preview.isEmpty {
            parts.append(preview)
        }
        let time = DisplayDate.list(chatData.last_message_ts ?? 0)
        if !time.isEmpty { parts.append(time) }
        return parts.joined(separator: ", ")
    }

    private var chatTitle: String {
        chatData.display_name.isEmpty ? AppState.prettyJID(chatData.jid) : chatData.display_name
    }

    private var isGroup: Bool { chatData.kind == "group" }

    private var rowBody: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(isGroup ? "#" : "@")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                ListName(text: chatTitle, color: isGroup ? nil : IRCPalette.nickColor(nickKey))
                if chatData.is_pinned { mark("pin.fill") }
                if muted { mark("bell.slash.fill") }
                if chatData.is_starred == true { mark("star.fill", .yellow) }
                if chatData.is_work == true { mark("briefcase.fill", .orange) }
                Spacer(minLength: 4)
                if chatData.mentioned_unread > 0 {
                    // Mention state must be scannable without switching to
                    // the Mentions filter: glyph + number, not color alone.
                    CountBadge(text: "@\(chatData.mentioned_unread)", tone: .mention)
                }
                if chatData.unread_count > 0 {
                    // A muted chat counts, but must not shout.
                    CountBadge(text: "\(chatData.unread_count)", tone: muted ? .quiet : .unread)
                }
            }
            HStack(spacing: 6) {
                Text(preview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(DisplayDate.list(chatData.last_message_ts ?? 0))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .padding(.vertical, 2)
        .simultaneousGesture(TapGesture().onEnded {
            Task { await actions.openChatRow(chat, source: .mouse) }
        })
    }

    private func mark(_ icon: String, _ color: Color? = nil) -> some View {
        Image(systemName: icon)
            .font(.caption2)
            .foregroundStyle(color.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
    }
}

/// A chat's name in a sidebar list. On the accent-colored selection a nick
/// color has no contrast left, so a selected row uses the plain text color.
struct ListName: View {
    let text: String
    /// nil: the plain text color (groups).
    let color: Color?
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Text(text)
            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(prominence == .increased ? Color.primary : (color ?? .primary))
            .lineLimit(1)
    }
}

/// A count at the end of a list row. Solid fills: the old accent-on-accent
/// tint disappeared on a selected row.
struct CountBadge: View {
    enum Tone { case unread, mention, quiet }

    let text: String
    let tone: Tone

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(fill))
            .foregroundStyle(tone == .mention ? Color.black : .white)
            .fixedSize()
    }

    private var fill: Color {
        switch tone {
        case .unread: return Color(red: 0.75, green: 0.15, blue: 0.15)
        case .mention: return IRCPalette.ownColor
        case .quiet: return Color(white: 0.40)
        }
    }
}

/// Everything a chat can be told to do: the row's context menu, the
/// transcript header's menu and the menu bar's Chat menu are this one list.
struct ChatMenuItems: View {
    let chat: Chat
    let actions: AppState
    /// Raw identifiers are for the header and the menu bar, where somebody
    /// went looking for them.
    var identifiers = false

    private var jid: String { chat.jid }
    private var isGroup: Bool { jid.hasSuffix("@g.us") }

    var body: some View {
        Button("Mark as Read") { Task { await actions.commitRead(jid, source: .mouse) } }
            .disabled(chat.unread_count == 0)
        Divider()
        Button(chat.is_pinned ? "Unpin" : "Pin") {
            Task { await actions.setChatPinned(jid, pinned: !chat.is_pinned) }
        }
        if chat.isMuted() {
            Button("Unmute") { Task { await actions.setChatMuted(jid, muted: false) } }
        } else {
            Menu("Mute") {
                Button("For 8 Hours") { mute(for: 8 * 3600) }
                Button("For 1 Week") { mute(for: 7 * 24 * 3600) }
                Button("Always") { Task { await actions.setChatMuted(jid, muted: true) } }
            }
        }
        Divider()
        Button(chat.is_starred == true ? "Unstar" : "Star as Work Contact") {
            Task { await actions.setChatStarred(jid, starred: chat.is_starred != true) }
        }
        if isGroup {
            Button(chat.is_work == true ? "Remove from Work Groups" : "Mark as Work Group") {
                Task { await actions.setChatWork(jid, work: chat.is_work != true) }
            }
        }
        if !isGroup || identifiers { Divider() }
        if !isGroup {
            Button("Copy wa.me Link") { actions.copyWaMeLink(forChat: jid) }
        }
        if identifiers {
            Button(isGroup ? "Copy Group ID (JID)" : "Copy JID") { actions.copyIdentifier(jid, named: "JID") }
            if let lid = actions.lid(forChat: jid), lid != jid {
                Button("Copy LID") { actions.copyIdentifier(lid, named: "LID") }
            }
        }
    }

    private func mute(for duration: TimeInterval) {
        let until = Date().addingTimeInterval(duration)
        Task { await actions.setChatMuted(jid, muted: true, until: until) }
    }
}
