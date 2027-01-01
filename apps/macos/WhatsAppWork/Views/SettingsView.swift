// Settings (⌘,) and the keyboard shortcut sheet (⌘/).
import SwiftUI

/// Everything takes effect at once: the values are read where they are used.
struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var updater: UpdateManager
    /// Stored negated: no receipts in direct messages is the default.
    @AppStorage("suppressDMReadReceipts") private var suppressDMReadReceipts = true
    @AppStorage(TranscriptTextSize.key) private var textSize = TranscriptTextSize.standard
    @AppStorage("transcriptDensity") private var density = "compact"
    @AppStorage("showMemberPanel") private var showMemberPanel = true

    /// Said here: a toast would appear in the other window.
    @State private var linksClaimed = false

    private static let notificationSettings =
        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!

    var body: some View {
        Form {
            Section("Messages") {
                LabeledContent("Text size") {
                    HStack(spacing: 6) {
                        Text(textSize.formatted() + " pt").monospacedDigit()
                        Stepper("Text size", value: $textSize, in: TranscriptTextSize.range, step: 1)
                            .labelsHidden()
                    }
                }
                Text("14:05  Ann Lee  This is how messages look.")
                    .font(.system(size: textSize, design: .monospaced))
                    .lineLimit(1)
                    .accessibilityHidden(true)
                Picker("Spacing", selection: $density) {
                    Text("Compact").tag("compact")
                    Text("Comfortable").tag("comfortable")
                    Text("Spacious").tag("spacious")
                }
                Toggle("Show group members beside the chat", isOn: $showMemberPanel)
            }
            Section("Notifications") {
                Toggle(isOn: focusMode) {
                    Text("Focus Mode")
                    Text("Only work groups and starred contacts notify you and count in the Dock badge.")
                }
                LabeledContent("Sounds and banners") {
                    Button("Open System Settings…") { NSWorkspace.shared.open(Self.notificationSettings) }
                }
            }
            Section("Privacy") {
                Toggle(isOn: sendsReceipts) {
                    Text("Send read receipts in direct messages")
                    Text("While off, people don't see blue ticks when you read their messages here. Groups always get them.")
                }
            }
            Section("Links") {
                LabeledContent("wa.me and whatsapp:// links") {
                    if linksClaimed {
                        Text("Now open in this app").foregroundStyle(.secondary)
                    } else {
                        Button("Open in This App") {
                            LinkHandler.claim()
                            linksClaimed = true
                        }
                    }
                }
            }
            Section("About") {
                LabeledContent("Version \(Self.version)") {
                    Button("Check for Updates") { Task { await updater.checkNow(userInitiated: true) } }
                        .disabled(isChecking)
                }
                if let status = updateStatus {
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var focusMode: Binding<Bool> {
        Binding(get: { state.focusMode }, set: { if $0 != state.focusMode { state.toggleFocusMode() } })
    }

    private var sendsReceipts: Binding<Bool> {
        Binding(get: { !suppressDMReadReceipts }, set: { suppressDMReadReceipts = !$0 })
    }

    private static let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"

    private var isChecking: Bool {
        switch updater.status {
        case .checking, .downloading: return true
        default: return false
        }
    }

    private var updateStatus: String? {
        switch updater.status {
        case .idle: return nil
        case .checking: return "Checking…"
        case .downloading(let version): return "Downloading version \(version)…"
        case .ready(let version): return "Version \(version) is ready. It installs when you quit."
        case .manualOnly(let version, _): return "Version \(version) is available on GitHub."
        case .upToDate: return "This is the latest version."
        case .failed(let reason): return "The check failed: \(reason)."
        }
    }
}

/// Every shortcut in one place: half of them work only inside a list and
/// appear in no menu.
struct ShortcutsView: View {
    @Environment(\.dismiss) private var dismiss

    private typealias Entry = (keys: String, action: String)

    private static let columns: [[(title: String, entries: [Entry])]] = [
        [
            ("Everywhere", [
                ("⌘K  ⌘F", "Search"), ("⌘N", "New chat"), ("⌥⌘N", "New note"), ("⌘J", "Next unread chat"),
                ("⌥⌘↓  ⌥⌘↑", "Next, previous chat"), ("⌘1  ⌘2  ⌘3", "All, unread, mentions"),
                ("⌘4", "Work inbox"), ("⌘5", "Notes"), ("⇧⌘F", "Focus Mode"),
                ("⌘+  ⌘−  ⌘0", "Text size"), ("⇧⌘M", "Members, contact info"),
            ]),
            ("Chat list", [("J  K", "Next, previous chat"), ("↩", "Mark as read")]),
        ],
        [
            ("Selected message", [
                ("R", "Reply"), ("E", "React, then 1–6"), ("D", "Done"),
                ("S", "Snooze, then H, T or W"), ("Esc", "Clear the selection"),
            ]),
            ("Writing", [
                ("↩", "Send"), ("⇧↩", "New line"), ("@", "Mention: ↑ ↓ choose, ↩ or ⇥ insert"),
                ("⌘V", "Paste a picture or files"), ("⌃⌘Space", "Emoji"), ("Esc", "Cancel the reply"),
            ]),
            ("Work inbox", [("↩", "Open"), ("D", "Done"), ("S", "Snooze 1 hour")]),
            ("Notes", [("⇧⌘P", "Edit or preview"), ("⌘F", "Find in the note")]),
        ],
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Keyboard shortcuts").font(.title3.bold())
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            HStack(alignment: .top, spacing: 28) {
                ForEach(Self.columns.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(Self.columns[index], id: \.title) { group in
                            section(group.title, group.entries)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(20)
        .frame(width: 660)
        // Esc closes it too; Return already belongs to Done.
        .onExitCommand { dismiss() }
    }

    private func section(_ title: String, _ entries: [Entry]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.callout.bold())
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(entries, id: \.action) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(entry.keys)
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 92, alignment: .leading)
                    Text(entry.action)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
