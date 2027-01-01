// Work inbox panel: actionable CONVERSATIONS (one row per chat — busy groups
// are one Done, not fifty), what is snoozed, starred chats and a
// recently-done audit trail. Rows deep-link to the newest pending message.
import SwiftUI

struct InboxView: View {
    @EnvironmentObject var state: AppState
    /// Keyboard row: D and S act on it, Return opens it.
    @State private var selected: String?

    var body: some View {
        Group {
            if let inbox = state.inbox {
                if inbox.counts.total == 0 && inbox.starred_chats.isEmpty
                    && inbox.done_recent.isEmpty && inbox.snoozed.isEmpty {
                    zeroState
                } else {
                    list(inbox)
                }
            } else if state.inboxLoadFailed {
                loadFailedState
            } else {
                DelayedView { ProgressView() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            // Fetch immediately on appear: the segmented control switches
            // tabs without going through showInbox() (⌘4), so the panel
            // itself must load its data — on the WHOLE panel, not the
            // populated list, or a nil inbox spins forever. No refresh loop:
            // the core emits inbox.changed when a snooze lapses, and
            // AppState refetches on every inbox event, reconnect and wake.
            await state.refreshInbox()
        }
    }

    private var loadFailedState: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text("Couldn't load the inbox").font(.title3.bold())
            Text("The WhatsApp core didn't answer. Try again in a moment.")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Try Again") {
                state.inboxLoadFailed = false
                Task { await state.refreshInbox() }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var zeroState: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text("Inbox Zero").font(.title3.bold())
            Text("Nothing needs your attention.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Direct messages, @mentions and work-group traffic land here.\nMark a group as Work (right-click it in Chats) to route its traffic in.\nDone clears a whole conversation; reading a chat keeps it.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func list(_ inbox: Inbox) -> some View {
        let inputs = InboxRowInputs(state)
        return List(selection: $selected) {
            if inbox.counts.total == 0 {
                Label("Nothing needs your attention", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                    .selectionDisabled()
            }
            section("Mentions", "at", IRCPalette.ownColor, inbox.mentions, inputs)
            section("Work Groups", "briefcase", .orange, inbox.work_groups, inputs)
            section("Direct", "person", .accentColor, inbox.direct_messages, inputs)
            if !inbox.snoozed.isEmpty {
                Section {
                    ForEach(inbox.snoozed) { SnoozedRow(conversation: $0, state: state, inputs: inputs).selectionDisabled() }
                } header: {
                    Label("Snoozed · \(inbox.snoozed.count)", systemImage: "moon.zzz")
                        .foregroundStyle(.secondary)
                }
            }
            if !inbox.starred_chats.isEmpty {
                Section {
                    ForEach(inbox.starred_chats) { StarredRow(chat: $0, state: state, inputs: inputs).selectionDisabled() }
                } header: {
                    Label("Starred, unread", systemImage: "star.fill").foregroundStyle(.yellow)
                }
            }
            if !inbox.done_recent.isEmpty {
                Section {
                    ForEach(inbox.done_recent) { DoneRow(item: $0, state: state, inputs: inputs).selectionDisabled() }
                } header: {
                    Label("Done, last 7 days", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.sidebar)
        // A held key acts once: the selection moves on, so each repeat would
        // finish a conversation nobody has looked at.
        .onKeyPress("d", phases: [.down, .repeat]) { press in
            press.phase == .repeat ? .handled : actOnSelection { await state.markConversationDone($0) }
        }
        .onKeyPress("s", phases: [.down, .repeat]) { press in
            press.phase == .repeat ? .handled : actOnSelection {
                await state.snoozeConversation($0, until: AppState.snoozeOneHour)
            }
        }
        .onKeyPress(.return) {
            guard let conversation = selectedConversation else { return .ignored }
            ConversationRow.open(conversation, in: state)
            return .handled
        }
        .refreshable { await state.refreshInbox() }
    }

    @ViewBuilder
    private func section(_ title: String, _ icon: String, _ tint: Color,
                         _ items: [InboxConversation], _ inputs: InboxRowInputs) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { ConversationRow(conversation: $0, state: state, inputs: inputs) }
            } header: {
                Label("\(title) · \(items.count)", systemImage: icon).foregroundStyle(tint)
            }
        }
    }

    private var conversations: [InboxConversation] {
        guard let inbox = state.inbox else { return [] }
        return inbox.mentions + inbox.work_groups + inbox.direct_messages
    }

    private var selectedConversation: InboxConversation? {
        conversations.first { $0.chat_jid == selected }
    }

    /// The row leaves the list; its neighbour takes the selection, so an
    /// inbox can be worked through with one key.
    private func actOnSelection(_ action: @escaping (InboxConversation) async -> Bool) -> KeyPress.Result {
        let rows = conversations
        guard let index = rows.firstIndex(where: { $0.chat_jid == selected }) else { return .ignored }
        let neighbour = index + 1 < rows.count ? rows[index + 1] : (index > 0 ? rows[index - 1] : nil)
        Task {
            if await action(rows[index]), selected == rows[index].chat_jid {
                selected = neighbour?.chat_jid
            }
        }
        return .handled
    }
}

/// What an inbox row reads besides its item. The List rebuilds a row only
/// when a stored value changes: without these, a name that arrived later or
/// the turn of the day ("14:05", "until tomorrow") never reached it.
struct InboxRowInputs: Equatable {
    let namesVersion: Int
    let today: Date

    @MainActor init(_ state: AppState) {
        namesVersion = state.contactNamesVersion
        today = Calendar.current.startOfDay(for: Date())
    }
}

/// One actionable conversation in the chat list's own dress: name, pending
/// count, newest message. Done and Snooze act on the WHOLE conversation.
struct ConversationRow: View {
    let conversation: InboxConversation
    let state: AppState
    let inputs: InboxRowInputs

    private var isGroup: Bool { conversation.kind == "group" }
    private var name: String {
        conversation.chat_name.isEmpty ? state.nameFor(conversation.chat_jid) : conversation.chat_name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(isGroup ? "#" : "@")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                ListName(text: name,
                         color: isGroup ? nil : IRCPalette.nickColor(state.nickColorKey(for: conversation.chat_jid)))
                Spacer(minLength: 4)
                if conversation.count > 1 {
                    CountBadge(text: "\(conversation.count)", tone: conversation.has_mention ? .mention : .quiet)
                        .help("\(conversation.count) messages waiting")
                }
                Text(DisplayDate.list(conversation.last_timestamp))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .modifier(opensOnTap)
            HStack(alignment: .top, spacing: 4) {
                HStack(spacing: 0) {
                    Text(snippet)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                }
                .modifier(opensOnTap)
                actionButtons
            }
        }
        .padding(.vertical, 2)
        .contextMenu { menu }
        // Give assistive tech the button role and the same actions the
        // inline icons and the context menu offer.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { Self.open(conversation, in: state) }
        .accessibilityAction(named: "Mark done", done)
        .accessibilityAction(named: "Snooze 1 hour") { snooze(until: AppState.snoozeOneHour) }
    }

    /// On the texts, never on the whole row: a simultaneous gesture there also
    /// fires for the buttons, and Done opened the chat and marked it read.
    private var opensOnTap: OpensOnTap {
        OpensOnTap {
            state.openFromInbox(conversation.chat_jid, anchorMessageID: conversation.last_message_id, toWrite: true)
        }
    }

    static func open(_ conversation: InboxConversation, in state: AppState) {
        state.openFromInbox(conversation.chat_jid, anchorMessageID: conversation.last_message_id)
    }

    private var accessibilityText: String {
        [(isGroup ? "Group " : "") + name,
         "\(conversation.count) waiting",
         conversation.has_mention ? "mentions you" : "",
         snippet,
         DisplayDate.list(conversation.last_timestamp)]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// The sender matters in a group; in a direct chat it repeats the name.
    private var snippet: String {
        let body: String
        if let text = conversation.last_text, !text.isEmpty {
            body = state.previewLine(text)
        } else {
            body = MediaText.label(kind: conversation.last_kind)
        }
        return isGroup ? "\(state.nameFor(conversation.last_sender_jid)): \(body)" : body
    }

    private var actionButtons: some View {
        HStack(spacing: 2) {
            Button(action: done) { icon("checkmark") }
                .buttonStyle(.plain)
                .help("Mark the conversation done (D)")
            Menu {
                snoozeItems
            } label: {
                icon("clock")
            }
            // The borderless style paints its label black here.
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Snooze the conversation (S: 1 hour)")
        }
        .foregroundStyle(.secondary)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 12, weight: .semibold))
            .frame(width: 24, height: 22)
            .contentShape(Rectangle())
    }

    private var snoozeItems: some View {
        ForEach(SnoozeOption.all) { option in
            Button(option.title) { snooze(until: option.until()) }
        }
    }

    private func done() {
        Task { await state.markConversationDone(conversation) }
    }

    private func snooze(until: Int64) {
        Task { await state.snoozeConversation(conversation, until: until) }
    }

    private var menu: some View {
        Group {
            Button("Open Conversation") { Self.open(conversation, in: state) }
            Divider()
            Button("Done", action: done)
            Menu("Snooze") { snoozeItems }
        }
    }
}

/// A conversation a snooze hides, with the time it comes back.
struct SnoozedRow: View {
    let conversation: SnoozedConversation
    let state: AppState
    let inputs: InboxRowInputs

    private var name: String {
        conversation.chat_name.isEmpty ? state.nameFor(conversation.chat_jid) : conversation.chat_name
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                Text("until \(DisplayDate.upcoming(conversation.until))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            InboxLinkButton(title: "Wake", help: "Put it back in the inbox now") {
                Task { await state.wakeConversation(conversation.chat_jid) }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { state.openFromInbox(conversation.chat_jid, toWrite: true) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { state.openFromInbox(conversation.chat_jid) }
        .accessibilityAction(named: "Wake") { Task { await state.wakeConversation(conversation.chat_jid) } }
    }
}

/// A starred chat with unread messages.
struct StarredRow: View {
    let chat: Chat
    let state: AppState
    let inputs: InboxRowInputs

    var body: some View {
        Button {
            state.openFromInbox(chat.jid, toWrite: true)
        } label: {
            HStack(spacing: 4) {
                Text(chat.kind == "group" ? "#" : "@")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(chat.display_name.isEmpty ? state.nameFor(chat.jid) : chat.display_name)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                Spacer(minLength: 4)
                CountBadge(text: "\(chat.unread_count)", tone: .unread)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2)
    }
}

/// Completed item: quiet audit row with a Reopen button — done must be
/// visible and reversible, not a black hole.
struct DoneRow: View {
    let item: InboxItem
    let state: AppState
    let inputs: InboxRowInputs

    private var name: String { item.chat_name.isEmpty ? state.nameFor(item.chat_jid) : item.chat_name }
    private var text: String {
        guard let text = item.text, !text.isEmpty else { return MediaText.label(kind: item.kind ?? "") }
        return state.previewLine(text)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            InboxLinkButton(title: "Reopen", help: "Put this item back in the inbox", action: reopen)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { openItem() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Done: \(name), \(text)")
        .accessibilityAction { openItem() }
        .accessibilityAction(named: "Reopen") { reopen() }
    }

    private func openItem() {
        state.openFromInbox(item.chat_jid, anchorMessageID: item.message_id, toWrite: true)
    }

    private func reopen() {
        Task {
            _ = await state.markDone(carrier, done: false)
            await state.refreshInbox()
        }
    }

    private var carrier: Message {
        Message(id: item.rowid, message_id: item.message_id, chat_jid: item.chat_jid,
                sender_jid: item.sender_jid, from_me: false, timestamp: item.timestamp,
                kind: "text", text: item.text, reply_to_id: nil, reply_to_sender: nil,
                quoted_text: nil, has_mention: item.has_mention, receipt_status: nil,
                revoked: false, forwarded: nil, edited_ts: nil, raw_kind: nil,
                media: nil, reactions: nil)
    }
}

/// Simultaneous, so the click also selects the List row.
private struct OpensOnTap: ViewModifier {
    let action: () -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded(action))
    }
}

private struct InboxLinkButton: View {
    let title: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.vertical, 3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .fixedSize()
        .help(help)
    }
}
