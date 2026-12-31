// Main three-pane layout: sidebar (chats) + transcript + composer.
// Lists use `List` (NSTableView-backed virtualization) per R7 — never
// LazyVStack-in-ScrollView for long data.
import SwiftUI

struct MainView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        NavigationSplitView {
            ChatListView()
                .safeAreaInset(edge: .bottom, spacing: 0) { UpdateBar(updater: state.updater) }
                .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 380)
        } detail: {
            if let chat = state.selectedChat {
                TranscriptView(chatJID: chat)
            } else if state.notesOpen {
                NotesView(notes: state.notes)
            } else {
                VStack(spacing: 6) {
                    Text("Select a conversation")
                        .font(.title3).foregroundStyle(.secondary)
                    Text("⌘K search · ⌘J next unread · ⌘1–⌘4 filters & inbox · ⌘5 notes")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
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
                .frame(maxWidth: .infinity)
                Button {
                    state.toggleFocusMode()
                } label: {
                    Image(systemName: state.focusMode ? "moon.fill" : "moon")
                        .foregroundStyle(state.focusMode ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help(state.focusMode
                      ? "Focus Mode on — only work chats notify"
                      : "Focus Mode off — all chats notify")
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

    /// J/K: next/previous conversation (fires only while the list has key
    /// focus — typing in the composer is never captured). The Notes row sits
    /// at index -1, above the first chat.
    private func moveSelection(_ delta: Int) -> KeyPress.Result {
        guard !state.chats.isEmpty else { return .ignored }
        let current = state.notesOpen ? -1 : state.selectedChat.flatMap { jid in
            state.chats.firstIndex(where: { $0.jid == jid })
        }
        let next: Int
        switch current {
        case let idx?: next = min(max(idx + delta, -1), state.chats.count - 1)
        case nil: next = delta > 0 ? 0 : state.chats.count - 1
        }
        guard next >= 0 else {
            state.openNotes()
            return .handled
        }
        let jid = state.chats[next].jid
        // At the end of the list nothing changes, and a leftover mark would
        // swallow the next click's read.
        if state.selectedChat != jid {
            state.markSelectionBrowsing()
            state.selectedChat = jid
        }
        return .handled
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
    /// Start of the current day: flips the time column from "HH:mm" to a
    /// date at midnight without any change to the chat itself.
    let today: Date
    /// Action target only. A plain reference, deliberately not
    /// @EnvironmentObject: reading it never subscribes the row to updates.
    let actions: AppState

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
            .opacity(focusMode && !isWork ? 0.45 : 1)
            .contextMenu { menu }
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
        let time = Self.timeString(chatData.last_message_ts ?? 0)
        if !time.isEmpty { parts.append(time) }
        return parts.joined(separator: ", ")
    }

    private var menu: some View {
        Group {
            Button("Mark Read") { Task { await actions.commitRead(chat, source: .mouse) } }
            Divider()
            Button(chatData.is_pinned ? "Unpin" : "Pin") {
                Task { await actions.setChatPinned(chat, pinned: !chatData.is_pinned) }
            }
            if muted {
                Button("Unmute") { Task { await actions.setChatMuted(chat, muted: false) } }
            } else {
                Menu("Mute") {
                    Button("For 8 Hours") { mute(for: 8 * 3600) }
                    Button("For 1 Week") { mute(for: 7 * 24 * 3600) }
                    Button("Always") { Task { await actions.setChatMuted(chat, muted: true) } }
                }
            }
            Divider()
            Button((chatData.is_starred ?? false) ? "Unstar" : "Star as Work Contact") {
                Task { await actions.setChatStarred(chat, starred: !(chatData.is_starred ?? false)) }
            }
            if chatData.kind == "group" {
                Button((chatData.is_work ?? false) ? "Remove from Work Groups" : "Mark as Work Group") {
                    Task { await actions.setChatWork(chat, work: !(chatData.is_work ?? false)) }
                }
            }
            if chatData.kind != "group" {
                Button("Copy wa.me Link") { actions.copyWaMeLink(forChat: chat) }
            }
        }
    }

    private func mute(for duration: TimeInterval) {
        let until = Date().addingTimeInterval(duration)
        Task { await actions.setChatMuted(chat, muted: true, until: until) }
    }

    private var chatTitle: String {
        chatData.display_name.isEmpty ? AppState.prettyJID(chatData.jid) : chatData.display_name
    }

    private var rowBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text(chatData.kind == "group" ? "#" : "@")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(chatTitle)
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(chatData.kind == "group" ? .primary : IRCPalette.nickColor(nickKey))
                    .lineLimit(1)
                if chatData.is_pinned {
                    Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary)
                }
                if muted {
                    Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.secondary)
                }
                if chatData.is_starred == true {
                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                }
                if chatData.is_work ?? false {
                    Image(systemName: "briefcase.fill").font(.caption2).foregroundStyle(.orange)
                }
                Spacer()
                if chatData.mentioned_unread > 0 {
                    // Mention state must be scannable without switching to
                    // the Mentions filter: glyph + number, not color alone.
                    Text("@\(chatData.mentioned_unread)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 0)
                        .background(Capsule().fill(Color.accentColor.opacity(0.25)))
                        .foregroundStyle(Color.accentColor)
                }
                if chatData.unread_count > 0 {
                    Text("\(chatData.unread_count)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 0)
                        .background(Capsule().fill(Color(red: 0.75, green: 0.15, blue: 0.15)))
                        .foregroundStyle(.white)
                }
            }
            HStack {
                Text(preview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(Self.timeString(chatData.last_message_ts ?? 0))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 1)
        .simultaneousGesture(TapGesture().onEnded {
            Task { await actions.openChatRow(chat, source: .mouse) }
        })
    }

    static func timeString(_ ts: Int64) -> String {
        guard ts > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(ts))
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

struct CircleAvatar: View {
    let name: String
    let kind: String

    var body: some View {
        ZStack {
            Circle().fill(avatarColor.opacity(0.25))
            Text(String(name.prefix(1)).uppercased())
                .font(.headline)
        }
        .frame(width: 34, height: 34)
        .accessibilityHidden(true) // decorative: the name is always beside it
    }

    private var avatarColor: Color {
        kind == "group" ? .blue : .green
    }
}
