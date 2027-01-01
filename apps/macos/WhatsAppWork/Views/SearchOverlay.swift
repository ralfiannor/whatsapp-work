// ⌘K global search overlay: FTS messages + chats + contacts over local DB.
import SwiftUI

struct SearchOverlay: View {
    @EnvironmentObject var state: AppState
    @State private var query = ""
    @State private var results: SearchResponse?
    @State private var searching = false
    @State private var request: Task<Void, Never>?
    @State private var failed = false
    /// The query `results` belong to.
    @State private var answered: String?
    @Environment(\.dismiss) private var dismiss
    /// Highlight into the flat results list: ↓/↑ move it, Return opens it.
    /// The first result has it from the start.
    @State private var selection = 0
    @State private var hovered: Int?
    @FocusState private var focused: Bool

    /// Display-order rows, matching the sections: chats, contacts, messages,
    /// and a new chat with a typed number.
    enum SearchRow {
        /// A phone number was typed: digits with the country code.
        case number(String)
        case chat(Chat)
        case contact(Contact)
        case hit(SearchResponse.Hit)
    }

    private var flatRows: [SearchRow] {
        guard let res = results else { return [] }
        // Somebody with a chat is listed there; twice is noise.
        let withChat = Set(res.chats.map(\.jid))
        let found: [SearchRow] = res.chats.map { .chat($0) }
            + res.contacts.filter { !withChat.contains($0.jid) }.map { .contact($0) }
            + res.messages.map { .hit($0) }
        guard let digits = PhoneQuery.digits(in: query),
              !withChat.contains(digits + "@s.whatsapp.net") else { return found }
        // Return opens the first row. Digits alone may be an order number
        // somebody is looking for; only a "+" says it is a phone.
        return trimmedQuery.hasPrefix("+") ? [.number(digits)] + found : found + [.number(digits)]
    }

    var body: some View {
        // The sheet is the panel: no inner card, padding or shadow of its own.
        VStack(spacing: 0) {
            field
            Divider()
            resultList
        }
        .frame(width: 600)
        .onKeyPress(.downArrow) { moveSelection(1) }
        .onKeyPress(.upArrow) { moveSelection(-1) }
        .onAppear { focused = true }
        .onDisappear { request?.cancel() }
        .onChange(of: query) { _, q in
            selection = 0
            // Cancelling reaches the core: ranking a common word for a query
            // nobody waits for any more would delay the next one.
            request?.cancel()
            request = Task {
                // Local FTS answers in ~10 ms; 250 ms of debounce only added
                // perceived lag. Still long enough to swallow fast typing.
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, query == q else { return } // debounce
                await search()
            }
        }
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private func moveSelection(_ delta: Int) -> KeyPress.Result {
        let rows = flatRows
        guard !rows.isEmpty else { return .ignored }
        selection = min(max(selection + delta, 0), rows.count - 1)
        return .handled
    }

    private func open(_ row: SearchRow) {
        switch row {
        case .number(let digits):
            guard let link = URL(string: "https://wa.me/\(digits)") else { return }
            Task { await state.handleWhatsAppLink(link) }
        case .chat(let c):
            Task { await state.jump(toChat: c.jid) }
        case .contact(let c):
            Task { await state.jump(toChat: c.jid) }
        case .hit(let hit):
            // Deep-link: open the chat scrolled to the hit itself.
            // An empty message_id must not send the pager hunting.
            let anchor = hit.message_id.flatMap { $0.isEmpty ? nil : $0 }
            Task { await state.jump(toChat: hit.chat_jid, anchorMessageID: anchor) }
        }
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search messages, chats and contacts, or type a phone number", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($focused)
                .onSubmit {
                    // Return may come before the results of what was just
                    // typed: search first, then open the top one.
                    if answered == trimmedQuery, flatRows.indices.contains(selection) {
                        open(flatRows[selection])
                    } else {
                        request?.cancel()
                        request = Task {
                            await search()
                            guard !Task.isCancelled, answered == trimmedQuery, let first = flatRows.first else { return }
                            // Nobody has seen this row yet, so it must not
                            // turn an order number into a chat.
                            if case .number = first, !trimmedQuery.hasPrefix("+") { return }
                            open(first)
                        }
                    }
                }
            if searching { ProgressView().controlSize(.small) }
            // Sheets close with Esc, but a mouse user had no way out.
            Button { dismiss() } label: {
                Text("esc")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.secondary.opacity(0.6)))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Close search")
            .accessibilityLabel("Close search")
        }
        .padding(12)
    }

    @ViewBuilder
    private var resultList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if failed {
                    statusLine("The search failed: the WhatsApp core didn't answer. Try again in a moment.")
                } else if results != nil {
                    let rows = flatRows
                    if rows.isEmpty {
                        statusLine("No results for “\(trimmedQuery)”")
                    } else {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                                if idx == 0 || sectionName(rows[idx - 1]) != sectionName(row) {
                                    header(sectionName(row))
                                }
                                rowContent(row)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(rowFill(idx)))
                                    .onHover { inside in
                                        if inside { hovered = idx } else if hovered == idx { hovered = nil }
                                    }
                                    .accessibilityAddTraits(selection == idx ? .isSelected : [])
                                    .id(idx)
                            }
                        }
                        .padding(8)
                    }
                } else if trimmedQuery.isEmpty {
                    statusLine("Words, names, or a phone number with its country code.\n"
                               + "↑ ↓ to move, Return to open, Esc to close.")
                }
            }
            // ↑/↓ past the visible rows must bring the highlight along.
            .onChange(of: selection) { _, idx in proxy.scrollTo(idx) }
        }
        // A sheet sizes itself once, from the content it opens with, and a
        // ScrollView has no ideal height — `maxHeight` alone left the results
        // a one-hint-line slit. A fixed height also keeps the panel from
        // jumping as the result count changes while typing. Fits the
        // window's 560 pt minimum with the field above it.
        .frame(height: 380)
    }

    private func statusLine(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24).padding(.horizontal, 16)
    }

    private func sectionName(_ row: SearchRow) -> String {
        switch row {
        case .number: "New chat"
        case .chat: "Chats"
        case .contact: "Contacts"
        case .hit: "Messages"
        }
    }

    @ViewBuilder
    private func rowContent(_ row: SearchRow) -> some View {
        switch row {
        case .number(let digits):
            plainRow(text: "Message +\(digits)", subtitle: "Start a chat with this number",
                     icon: "square.and.pencil") {
                open(row)
            }
        case .chat(let c):
            plainRow(text: c.display_name.isEmpty ? state.nameFor(c.jid) : c.display_name,
                     subtitle: chatSubtitle(c), icon: c.kind == "group" ? "person.2" : "bubble.left") {
                open(row)
            }
        case .contact(let c):
            plainRow(text: contactName(c),
                     subtitle: AppState.prettyJID(c.jid), icon: "person") {
                open(row)
            }
        case .hit(let hit):
            hitRow(hit) {
                open(row)
            }
        }
    }

    private func rowFill(_ index: Int) -> Color {
        if selection == index { return Color.accentColor.opacity(0.28) }
        return hovered == index ? Color.primary.opacity(0.07) : .clear
    }

    private func chatSubtitle(_ chat: Chat) -> String? {
        let preview = state.previewLine(chat.last_preview ?? "")
        return [DisplayDate.list(chat.last_message_ts ?? 0), preview]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func header(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.bold())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 8).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func plainRow(text: String, subtitle: String?, icon: String,
                          action: @escaping () -> Void) -> some View {
        row(label: Text(text).lineLimit(1), subtitle: subtitle, icon: icon, action: action)
    }

    private func hitRow(_ hit: SearchResponse.Hit, action: @escaping () -> Void) -> some View {
        row(label: Text(SearchSnippet.attributed(hit.snippet)).lineLimit(2),
                   subtitle: hitSubtitle(hit), icon: "text.bubble", action: action)
    }

    /// "10:36 · Backend Team" — a hit without its when/where is half a result.
    private func hitSubtitle(_ hit: SearchResponse.Hit) -> String {
        let time = DisplayDate.list(hit.timestamp)
        let chat = state.chatTitle(hit.chat_jid)
        return time.isEmpty ? chat : "\(time) · \(chat)"
    }

    private func row(label: any View, subtitle: String?, icon: String,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 22).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    AnyView(label)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func search() async {
        let q = trimmedQuery
        guard !q.isEmpty else {
            results = nil
            answered = ""
            failed = false
            searching = false
            return
        }
        searching = true
        // A cancelled search leaves the spinner to the one that replaced it.
        defer { if !Task.isCancelled { searching = false } }
        let res: SearchResponse?
        do {
            res = try await state.runSearch(q)
        } catch {
            res = nil
        }
        // A slower stale response (Enter racing the debounce) must not
        // overwrite results for a newer query.
        guard !Task.isCancelled, trimmedQuery == q else { return }
        results = res
        answered = res == nil ? nil : q
        failed = res == nil
    }

    /// The core sends "" for a missing name, not null.
    private func contactName(_ c: Contact) -> String {
        let names = [c.full_name, c.push_name, c.business_name].compactMap { $0 }
        return names.first { !$0.isEmpty } ?? AppState.prettyJID(c.jid)
    }
}
