// App entry + root scenes.
import SwiftUI
import UserNotifications
import CoreServices

@main
struct WhatsAppWorkApp: App {
    @StateObject private var state = AppState()
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @AppStorage(TranscriptTextSize.key) private var textSize = TranscriptTextSize.standard
    private let responderActions = ResponderActionDispatcher()

    init() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Hosted unit tests launch this app; XCTest marks the host's environment.
    static func isUnitTestHost(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
    }

    var body: some Scene {
        WindowGroup(id: MainWindow.id) {
            RootView()
                .environmentObject(state)
                .frame(minWidth: 900, minHeight: 560)
                // wa.me "Continue to Chat" → whatsapp://send?phone=&text=
                // (we register the scheme; see Info.plist CFBundleURLTypes).
                .onOpenURL { url in
                    Task { @MainActor in await state.handleWhatsAppLink(url) }
                }
                // Without this, every inbound URL makes the WindowGroup open
                // a second window; the open window takes the link instead.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .background {
                    // Second keys for menu items, without listing those twice:
                    // the one everybody tries for search, and ⌘+ without ⇧.
                    Group {
                        Button("Search") {
                            if let note = NSApp.keyWindow?.firstResponder as? NoteTextView {
                                note.showFindBar()
                            } else {
                                state.searchOpen = true
                            }
                        }
                            .keyboardShortcut("f", modifiers: .command)
                        Button("Bigger Text") { textSize = TranscriptTextSize.bigger(textSize) }
                            .keyboardShortcut("=", modifiers: .command)
                    }
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    Task { await state.updater.checkNow(userInitiated: true) }
                }
            }
            CommandGroup(replacing: .pasteboard) {
                Button("Cut") { responderActions.perform(.cut) }
                    .keyboardShortcut("x", modifiers: .command)
                Button("Copy") { responderActions.perform(.copy) }
                    .keyboardShortcut("c", modifiers: .command)
                Button("Paste") {
                    // With a sheet open the composer behind it still counts
                    // as focused, but the text goes into the sheet.
                    let composing = NSApp.keyWindow?.firstResponder is ComposerTextView
                    if !composing || !state.handlePaste() { responderActions.perform(.paste) }
                }
                    .keyboardShortcut("v", modifiers: .command)
                Button("Paste and Match Style") { responderActions.perform(.pasteAndMatchStyle) }
                    .keyboardShortcut("v", modifiers: [.command, .option, .shift])
                // Replacing the group also removed the system's Select All,
                // so ⌘A did nothing in the search and note fields.
                Button("Select All") { responderActions.perform(.selectAll) }
                    .keyboardShortcut("a", modifiers: .command)
            }
            // Replacing, not adding: the system's New Window opened a second
            // window on the same selection, draft and sheets.
            CommandGroup(replacing: .newItem) {
                WindowButton("New Chat…") { state.searchOpen = true }
                    .keyboardShortcut("n", modifiers: .command)
                WindowButton("New Note") {
                    state.openNotes()
                    state.notes.create()
                }
                    .keyboardShortcut("n", modifiers: [.command, .option])
                Divider()
                Button("Refresh Chats") { Task { await state.refreshChats() } }
                    .keyboardShortcut("r", modifiers: .command)
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                WindowButton("Search…") { state.searchOpen = true }
                    .keyboardShortcut("k", modifiers: .command)
            }
            CommandGroup(before: .toolbar) {
                Button("Bigger Text") { textSize = TranscriptTextSize.bigger(textSize) }
                    .keyboardShortcut("+", modifiers: .command)
                    .disabled(textSize >= TranscriptTextSize.range.upperBound)
                Button("Smaller Text") { textSize = TranscriptTextSize.smaller(textSize) }
                    .keyboardShortcut("-", modifiers: .command)
                    .disabled(textSize <= TranscriptTextSize.range.lowerBound)
                Button("Default Text Size") { textSize = TranscriptTextSize.standard }
                    .keyboardShortcut("0", modifiers: .command)
                Divider()
                Button("Group Members / Contact Info") { state.sidePanelRequest += 1 }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(state.selectedChat == nil)
                Divider()
            }
            CommandMenu("Go") {
                WindowButton("All Chats") { Task { await state.applyFilter("all") } }
                    .keyboardShortcut("1", modifiers: .command)
                WindowButton("Unread") { Task { await state.applyFilter("unread") } }
                    .keyboardShortcut("2", modifiers: .command)
                WindowButton("Mentions") { Task { await state.applyFilter("mentions") } }
                    .keyboardShortcut("3", modifiers: .command)
                WindowButton("Inbox") { state.showInbox() }
                    .keyboardShortcut("4", modifiers: .command)
                WindowButton("Notes") { state.openNotes() }
                    .keyboardShortcut("5", modifiers: .command)
                Divider()
                WindowButton("Next Unread") { Task { await state.jumpNextUnread() } }
                    .keyboardShortcut("j", modifiers: .command)
                WindowButton("Next Chat") { state.selectAdjacentChat(1) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                WindowButton("Previous Chat") { state.selectAdjacentChat(-1) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            }
            CommandMenu("Chat") {
                if let jid = state.selectedChat, let chat = state.chatRecord(jid) {
                    ChatMenuItems(chat: chat, actions: state, identifiers: true)
                } else {
                    Text("No chat selected")
                }
            }
            CommandMenu("Account") {
                Button(state.focusMode ? "Disable Focus Mode" : "Enable Focus Mode") {
                    state.toggleFocusMode()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                Divider()
                Button("Open wa.me Links in This App") {
                    LinkHandler.claim()
                    state.toast = "wa.me links now open in WhatsApp Work"
                }
                Divider()
                WindowButton("Log Out (wipes local data)…") { state.confirmingLogout = true }
            }
            CommandGroup(replacing: .help) {
                WindowButton("Keyboard Shortcuts") { state.shortcutsOpen = true }
                    .keyboardShortcut("/", modifiers: .command)
                Divider()
                Link("WhatsApp Work on GitHub", destination: ProjectLinks.home)
                Link("Report a Problem…", destination: ProjectLinks.issues)
            }
        }
        Settings {
            SettingsView(updater: state.updater).environmentObject(state)
        }
    }
}

/// The app keeps running, and notifying, with its window closed. Whatever
/// shows something there must bring the window back first.
@MainActor
enum MainWindow {
    nonisolated static let id = "main"
    fileprivate(set) static weak var window: NSWindow?
    fileprivate static var open: OpenWindowAction?
    private static var openedAt = Date.distantPast

    static func show() {
        // Hidden with the app, a window reports "not visible", as a closed
        // one does. Only closing it clears `window`.
        if NSApp.isHidden { NSApp.unhide(nil) }
        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            } else if !window.isKeyWindow, window.attachedSheet == nil { // a sheet keeps the keyboard
                window.makeKeyAndOrderFront(nil)
            }
        } else if Date().timeIntervalSince(openedAt) > 1 {
            // A held shortcut repeats before the window is there.
            openedAt = Date()
            open?.callAsFunction(id: id)
        }
    }
}

/// Reports the window its view is in while that window is open.
struct MainWindowReader: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            MainWindow.window = window
            NotificationCenter.default.addObserver(
                self, selector: #selector(closed), name: NSWindow.willCloseNotification, object: window)
            // SwiftUI may bring the same window back after closing it.
            NotificationCenter.default.addObserver(
                self, selector: #selector(shown), name: NSWindow.didBecomeKeyNotification, object: window)
        }

        @objc private func closed() {
            if MainWindow.window === window { MainWindow.window = nil }
        }

        @objc private func shown() {
            MainWindow.window = window
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}

struct WindowButton: View {
    let title: String
    let action: () -> Void
    @Environment(\.openWindow) private var openWindow

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(title) {
            MainWindow.open = openWindow
            MainWindow.show()
            action()
        }
    }
}

enum ProjectLinks {
    static let home = URL(string: "https://github.com/ralfiannor/whatsapp-work")!
    static let issues = URL(string: "https://github.com/ralfiannor/whatsapp-work/issues")!
}

/// Claims the whatsapp:// scheme so "Continue to Chat" (wa.me) links open
/// here — needed when the official Desktop client is also installed.
enum LinkHandler {
    static func claim() {
        let bundle = (Bundle.main.bundleIdentifier ?? "dev.whatsappwork.WhatsAppWork") as CFString
        LSSetDefaultHandlerForURLScheme("whatsapp" as CFString, bundle)
        LSSetDefaultHandlerForURLScheme("whatsappwork" as CFString, bundle)
    }
}

/// Ensures the sidecar dies with the app — no orphaned lock holders.
/// Also the notification-center delegate: clicking a notification opens its
/// conversation (previously the click only activated the app).
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static var state: AppState?
    /// The click that started the app comes before its state exists.
    static var clickedChat: String?

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    /// The app is a dark terminal whatever the system theme. Forcing only
    /// SwiftUI's colorScheme left sheets, alerts, menus and Settings light on
    /// a light-mode Mac: a white search panel over a black window.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftUI restores the window AFTER this callback — a synchronous
        // clamp would see no windows. Retry past restoration (fast and slow
        // paths; first pass wins, second is a no-op when the frame is fine).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            Self.clampWindowsToScreens(forceMainScreen: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            Self.clampWindowsToScreens(forceMainScreen: true)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Self.clampWindowsToScreens(forceMainScreen: false)
    }

    /// A restored window frame can land on a monitor that is no longer
    /// attached (or outside every screen entirely) — the app then "runs with
    /// no window". At LAUNCH, also pull windows parked on a secondary screen
    /// back to the main one: the user repeatedly launched to "no window"
    /// because the frame restored onto the other monitor. While merely
    /// activating, only fully-invisible windows are moved (during use, a
    /// secondary screen is a valid user choice).
    static func clampWindowsToScreens(forceMainScreen: Bool) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        // screens.first is the PRIMARY screen (menu bar). NSScreen.main is
        // the screen WITH FOCUS — when the restored window sits on the
        // secondary display, that IS "main", and the clamp would no-op.
        let main = screens[0].visibleFrame
        for window in NSApp.windows where window.isVisible && window.isMovable {
            let frame = window.frame
            let visible = screens
                .map(\.visibleFrame)
                .reduce(0) { $0 + $1.intersection(frame).width }
            let barelyVisible = visible < 100 // < ~100 pt of the window on any screen
            let offMain = forceMainScreen && !main.intersects(frame)
            guard barelyVisible || offMain else { continue }
            window.setFrame(clampedFrame(frame, to: main), display: true)
        }
    }

    /// `frame` moved near the top left of `main`, shrunk first when it does
    /// not fit: placing it by its old height pushed a too-tall window's
    /// bottom edge below the screen.
    static func clampedFrame(_ frame: NSRect, to main: NSRect) -> NSRect {
        let size = NSSize(width: min(frame.width, main.width - 40),
                          height: min(frame.height, main.height - 40))
        let inset = NSSize(width: min(60, main.width - size.width),
                           height: min(60, main.height - size.height))
        return NSRect(x: main.minX + inset.width,
                      y: main.maxY - size.height - inset.height,
                      width: size.width, height: size.height)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let state = AppDelegate.state {
            if let warning = QuitWarning.text(messages: state.unsentMessageCount(), sendingFile: state.sendingMedia,
                                              syncing: state.syncProgress != nil) {
                let alert = NSAlert()
                alert.messageText = "Quit now?"
                alert.informativeText = warning
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
                guard alert.runModal() == .alertSecondButtonReturn else {
                    state.updater.restartCancelled()
                    return .terminateCancel
                }
            }
            state.keepDrafts()
        }
        // Note edits are saved on a short debounce; don't lose the last one.
        AppDelegate.state?.notes.flush()
        // Synchronous: an async stop loses the race with process exit and
        // orphans a core holding the DB lock.
        AppDelegate.state?.sidecar.stopBlocking()
        // A verified, staged update replaces this bundle only now, with the
        // core stopped (and reopens it after "Restart to Update").
        AppDelegate.state?.updater.installPendingUpdate()
        return .terminateNow
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let chat = info[AppState.notificationChatKey] as? String {
            Task { @MainActor in
                guard let state = AppDelegate.state else {
                    AppDelegate.clickedChat = chat
                    return
                }
                MainWindow.show()
                await state.openChat(fromNotification: chat)
            }
        }
        completionHandler()
    }
}

struct RootView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Dark app-wide; AppDelegate forces the same on sheets and panels.
        Group {
            switch state.screen {
            case .login: LoginView()
            case .main: MainView()
            }
        }
        .environment(\.colorScheme, .dark)
        .background(Color(white: 0.07))
        .overlay(alignment: .top) {
            // The main screen shows its status in the sidebar, where it
            // covers nothing.
            if state.screen == .login { ConnectionStatus(sidecar: state.sidecar, style: .capsule) }
        }
        .overlay(alignment: .bottom) {
            if state.screen == .login { ToastView() }
        }
        .sheet(isPresented: $state.searchOpen) { SearchOverlay() }
        .sheet(isPresented: $state.shortcutsOpen) { ShortcutsView() }
        .alert("Log out and wipe local data?", isPresented: $state.confirmingLogout) {
            Button("Log Out", role: .destructive) { Task { await state.logout() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This Mac is unlinked from WhatsApp and its local message history and media cache are deleted. Your phone keeps everything; linking again re-syncs history.")
        }
        .background(MainWindowReader())
        .onAppear {
            MainWindow.open = openWindow
            AppDelegate.state = state
            // Booting a test host would spawn a real core on the developer's
            // data dir, and orphan reclaim would kill the core of any running
            // copy of the app to take the lock.
            guard !WhatsAppWorkApp.isUnitTestHost() else { return }
            state.boot()
            if let chat = AppDelegate.clickedChat {
                AppDelegate.clickedChat = nil
                Task { await state.openChat(fromNotification: chat) }
            }
        }
    }
}

/// Bottom-center transient toast. An overlay, so it never moves the layout,
/// placed by each screen above its own input: over the composer it hid the
/// text being typed. Only its button takes clicks.
struct ToastView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let toast = state.toast {
                HStack(spacing: 10) {
                    Text(toast)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(false)
                        .accessibilityLabel("Notification: \(toast)")
                    if let action = state.toastAction {
                        Button(action.title, action: action.perform)
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                    .allowsHitTesting(false))
                .frame(maxWidth: 460)
                .padding(.horizontal, 16).padding(.bottom, 12)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: state.toast)
        // A toast appearing elsewhere on screen is invisible to VoiceOver
        // unless announced; errors must not be sight-only.
        .onChange(of: state.toast) { _, toast in
            guard let toast else { return }
            AccessibilityNotification.Announcement(toast).post()
        }
    }
}

/// Core and connection trouble, in words, with a way out. Core (sidecar)
/// trouble outranks connection state: a core that failed to start used to
/// leave only an endless "Connecting…" spinner with no reason.
struct ConnectionStatus: View {
    enum Style { case capsule, bar }

    @EnvironmentObject var state: AppState
    @ObservedObject var sidecar: SidecarManager
    let style: Style

    private struct Notice {
        let text: String
        let color: Color
        var icon = "exclamationmark.triangle.fill"
        var busy = false
        var canRestart = false
    }

    private var notice: Notice? {
        switch sidecar.phase {
        case .failed(let reason):
            return Notice(text: "The WhatsApp core stopped: \(reason)", color: .red, canRestart: true)
        case .restarting:
            return Notice(text: "Restarting the WhatsApp core…", color: .orange, busy: true)
        default:
            break
        }
        switch state.connectionState {
        case "connecting", "offline", "logged_out":
            if let reason = state.connectionNotice { return Notice(text: reason, color: .red) }
            // The login screen has its own line for these.
            guard style == .bar, state.connectionState != "logged_out" else { return nil }
            return Notice(text: state.connectionState == "offline"
                            ? "Reconnecting… New messages arrive once WhatsApp is back."
                            : "Connecting to WhatsApp…",
                          color: .orange, busy: true)
        default:
            return nil
        }
    }

    var body: some View {
        if let notice {
            switch style {
            case .capsule:
                content(notice)
                    .padding(.vertical, 6).padding(.horizontal, 14)
                    .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(notice.color.opacity(0.5)))
                    .frame(maxWidth: 520)
                    .padding(.top, 10)
            case .bar where notice.busy:
                // Every launch connects and every wake reconnects, mostly
                // within a second or two: not worth a flash.
                DelayedView(after: .seconds(2)) { bar(notice) }
            case .bar:
                bar(notice)
            }
        }
    }

    private func bar(_ notice: Notice) -> some View {
        VStack(spacing: 0) {
            Divider()
            content(notice)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(notice.color.opacity(0.12))
        }
        .background(.bar)
    }

    private func content(_ notice: Notice) -> some View {
        HStack(spacing: 8) {
            if notice.busy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: notice.icon)
                    .foregroundStyle(notice.color)
                    .accessibilityHidden(true)
            }
            Text(notice.text)
                .font(.callout)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            if notice.canRestart {
                Spacer(minLength: 4)
                Button("Restart") { sidecar.restartNow() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Sidebar footer for a verified, staged update — or one this copy can't
/// install itself. Every other updater state stays out of sight: checks
/// and downloads run in the background.
struct UpdateBar: View {
    @ObservedObject var updater: UpdateManager

    var body: some View {
        switch updater.status {
        case .ready(let version):
            bar("WhatsApp Work \(version) is ready", button: "Restart",
                help: "Quit, install the update and reopen") {
                updater.restartToUpdate()
            }
        case .manualOnly(let version, let page):
            bar("WhatsApp Work \(version) is available", button: "Download",
                help: "This copy can't replace itself — open the release page") {
                NSWorkspace.shared.open(page)
            }
        default:
            EmptyView()
        }
    }

    private func bar(_ title: String, button: String, help: String,
                     action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text(title)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button(button, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help(help)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}
