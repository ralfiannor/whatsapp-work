# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
The IPC contract may break until 1.0 — `/healthz` reports the running version.

## [Unreleased]

### Planned

- Appearance themes.
- A manual VoiceOver pass and the pending validation checklist.
- UI performance baseline on a live account (Instruments: cold start,
  chat switch, scroll) — the gate before further visual changes.
- Archive wiring (column exists, no UI yet).
- Signed & notarized builds (until then, releases are ad-hoc signed;
  see each release's install notes).
- Per-chat notification rules, media cache management UI, inbox-zero
  refinements, audio waveform thumbnails.

## [0.4.1] - 2027-01-01

### Added

- Undo for Done and Snooze, in the message that confirms them. The inbox
  lists snoozed conversations with the time they return, and **Wake** brings
  one back early.
- Files picked for a message wait in their chat while you look at another one,
  like the text does.
- The inbox's clock button offers 1 hour, until 09:00 or next week; it
  used to snooze for an hour without asking. In the inbox list `↩` opens,
  `D` marks done and `S` snoozes for an hour.
- Search finds an unfinished last word from three letters on ("deplo" finds
  "deployment"). A phone number with its country code starts a new chat.
- A **Chat** menu with everything a chat's context menu has, a sheet of all
  keyboard shortcuts (`⌘/`), text size with `⌘+` `⌘−` `⌘0`, next and previous
  chat with `⌥⌘↓` `⌥⌘↑`, and group members or contact info with `⇧⌘M`.
- Settings for text size, spacing, the member panel, Focus Mode, wa.me links
  and updates.
- Contact info beside a direct chat: click the nick or the button in the
  header.
- Reactions show whether one is yours and, on hover, who gave them. There are
  two more to pick from (🙏 😮).
- The jump-to-latest button counts messages that arrived below. Hover a
  message's time for the full date.
- An emoji button in the composer, and a filter in the member panel of groups
  with more than 20 people.
- Drafts, and files waiting to be sent, are still there after quitting or
  updating the app. Quitting asks first when a message failed or is still
  being sent, and while the history is still syncing.

### Changed

- Nick colors are brighter: every one now has a contrast of at least 4.5:1 on
  the transcript and the sidebar (before: 2.6 to 4.8).
- Times are 24-hour everywhere. Lists say "Yesterday" and the weekday for the
  last week, and dates from another year include it.
- Photos and stickers that are already on this Mac show without a click, in
  space reserved for them. Nothing new is downloaded without asking.
- `⇧↩` starts a new line in the composer; it used to send. `↑` `↓` choose a
  mention suggestion, `Esc` cancels a reply, and the composer follows the
  transcript's text size.
- `↩` in search opens the first result.
- `⌘N` starts a new chat. It used to open a second window on the same
  conversation.
- The raw JID and LID moved from the chat header into its menu.
- In a narrow window the member panel opens as a popover, so the messages
  keep their width.
- Connection trouble is shown at the bottom of the sidebar, where it covers
  nothing; confirmations appear above the composer, not over it.

### Fixed

- On a Mac in light mode, search, alerts, menus and Settings were light over
  the dark window.
- A chat hidden by the Unread or Mentions filter showed its number instead of
  its name in the header.
- A transcript or member list that failed to load stayed empty or kept
  spinning. It now says so and offers **Try Again**.
- Search results showed a message's asterisks and links as formatting.
- Chat rows, quotes, the inbox and notifications showed the marks of
  formatted text ("\*Reminder\*" instead of "Reminder").
- Replying to the latest message, or writing a second line, no longer pushes
  that message out of sight.
- Menu items such as New Chat, and a click on a notification, bring the window
  back when it was closed or minimised.
- Snoozing before nine in the morning said "tomorrow" and meant today. The
  choice now reads "Until 09:00", and the confirmation names the day.
- Mention suggestions appear for names in any script, not only A–Z, and names
  starting with the typed letters come first. Completing a mention at the
  start of a line no longer joins it to the line above.
- `Tab` leaves the composer. It used to type a tab character, with no way out
  by keyboard.
- `⌘F` in a note searches that note.
- A message still being sent, or a deleted one, no longer offers actions that
  can only fail.
- Error messages no longer start with an internal code.
- Messages without text had an empty line above their picture or file, and
  the receipt marks of a full line wrapped onto a line of their own.
- A core that cannot open its database (full disk, damaged file) says so
  after four tries. It used to show "Restarting" for ever.
- Updates: the downloaded app is checked once more right before it replaces
  the installed one, an update that needs a newer macOS is refused, and one
  that could not be installed is offered as a download instead of being
  announced as ready again and again.
- Sending:
  - Text typed with an audio file never reached the recipient. Such a file
    now goes as a document, which shows the text.
  - Text typed with a document is sent the way the official apps do it.
  - A recipient who cannot decrypt a message gets it again even after this
    app was restarted, instead of "Waiting for this message" for ever.
  - People who have not saved your number could see "-" as your name.
- New messages WhatsApp had delivered while the app was quitting, or while
  the first sync kept the database busy, were lost.
- A reaction or snooze picked after moving to another message was applied to
  the message selected before.
- Opening a chat whose messages could not be loaded marked it as read.
- A `wa.me` link with text replaced the draft in its chat. The text is now
  added below it.
- `⌘V` in the search sheet attached a copied picture to the chat behind it.
- "Today" stayed above yesterday's messages in a chat left open overnight.
- People were listed twice in search, and the second entry opened an empty
  chat.
- Contacts without a name of their own were renamed to "-". The first start
  removes the "-" that is already stored (migration v19).
- When the phone had unlinked this Mac, the old chats could still be in the
  list after another account was linked.
- Answers to events, added poll options and encrypted comments appeared as
  unsupported messages.
- Logging out while the core was not running looked like a logout, although
  nothing was unlinked or deleted. It now says so.

### Security

- Logging out left the text of deleted messages readable in the database
  file. The file is now rebuilt empty, also when the app was quit halfway.
- Files saved from a chat are marked as downloaded, so macOS checks apps and
  scripts in them before they run. File names can no longer hide their
  extension behind characters that reverse the writing direction.
- A group member with a modified client could delete other people's messages
  on this Mac.
- Only web pages, mail addresses and WhatsApp chats are links in a message.
  Addresses that mount a server or run a shortcut are plain text.

## [0.4.0] - 2027-01-01

### Added

- Mute and pin chats from the chat list's context menu. Both sync with the
  phone in either direction: chats already muted or pinned there show up
  after the first connect, muted chats stop notifying, and pinned chats stay
  on top. Mutes last 8 hours, 1 week, or until unmuted; pins keep
  WhatsApp's limit of 3. A one-time migration (v18) runs at first launch.
- Mentions in the caption of a photo, video or document reach the people
  they name.
- Reactions on older messages arrive with the history sync.
- A banner says why when WhatsApp refuses the account (temporary ban) or the
  version of the app.

### Changed

- Update whatsmeow to 2026-12-22 (with its dependencies). Building the core
  now uses Go 1.26.12.
- Receiving messages costs about half the CPU time in the core, and a burst
  of events updates the window at most four times per second instead of once
  per event. A repeated history sync writes only what changed. Numbers in
  `docs/performance.md`.
- Linking a different WhatsApp account deletes the previous account's local
  data. Linking the same account again keeps it.

### Fixed

- An event emitted while a client's WebSocket was still being upgraded
  could be lost without a sequence gap to reveal it. Events dropped under
  load now show up as a gap too.
- Sending:
  - Text that was on its way when the core stopped stays in the chat as
    failed, with Retry, instead of disappearing. Sending while the core is
    down keeps the draft.
  - A send, upload or download that outlives the app's request is still
    recorded, so it no longer looks unsent.
  - Retrying a failed message keeps its mentions. Picking "@Ann Lee" no
    longer also mentions "Ann".
  - Captions and file names keep `+` and `;`.
- Reading:
  - Unread badges clear when the chat was read on the phone while the app
    was offline, and a chat list fetched before a read no longer undoes it.
  - After missed messages the transcript no longer hides a gap between old
    and new pages. Jumping to a message works inside an already open chat.
  - The unread divider moves on after it was read, and "next unread" visits
    every unread chat.
- A temporary ban or an outdated version no longer unlinks this Mac: the
  chats stay, and the app connects again once WhatsApp accepts it.
- A chat that moves from a hidden ID to its phone number stays open and
  keeps its draft.
- Text: `snake_case`, `2*3*4` and links with underscores are no longer
  treated as formatting; ``` blocks and combined formats (`*_both_*`) are
  supported; mentions are matched by number instead of by order; document
  captions are shown.
- Notifications respect mute for chats the current filter hides, use the
  chat's name for the first message of a new chat, and open the right chat
  when clicked. An open chat notifies while the app is in the background.
  Logging out removes the notifications of that account.
- Images and stickers appear in the chat as soon as they are loaded. Since
  0.3.2 the message kept showing its load button until something else
  updated it. Contact renames reach the open chat the same way.
- Media whose cached file was deleted is downloaded again.
- A core that keeps crashing right after startup backs off instead of
  restarting every second, and bad flags no longer exit with the code for
  "already running".
- Notes with Windows line endings render and toggle correctly. Undo in the
  composer no longer brings back another chat's draft. Edit > Select All is
  available.

## [0.3.2] - 2026-11-02

### Changed

- Lower idle CPU and memory on large accounts (measured on a 2018 Intel
  MacBook Pro; see `docs/performance.md`, 2026-11-02):
  - The core's background name pass no longer rescans every stored message
    and re-issues thousands of no-op statements each time incoming traffic
    re-arms it (2.3 s → ~0.2 s per pass). A one-time migration (v17) adds
    a small index at first launch.
  - SQLite page cache is 4 MB per connection instead of 16 MB; query
    latency is unchanged on a 640k-message database.
  - The chat list no longer looks up the stored Focus Mode setting for
    every comparison while re-sorting, and unchanged rows no longer redraw
    on every incoming event.
  - With a chat open, an incoming event in any chat no longer redraws every
    visible message of the open chat, and the chat list no longer rebuilds
    every loaded row per update. Measured with a chat open: both processes
    together ~12.9% → ~2.2% CPU (busier window before), core memory
    72–74 → 48–52 MB.
  - The Inbox tab no longer refreshes every 60 s: the core announces when a
    snooze ends (`inbox.changed`, reason `snooze_expired`).

### Fixed

- After WhatsApp answers the business-name lookup with "rate-overlimit"
  (429), the core waits 24 h — across restarts — before asking again,
  instead of drawing another refusal on every launch.

## [0.3.1] - 2026-11-02

### Added

- A showcase video in the README (`docs/media/showcase.mp4`, with an
  animated WebP preview). It uses fictional chats only and is rendered
  from `scripts/showcase/` with `node scripts/showcase/render.mjs`.

### Fixed

- wa.me "Continue to Chat" links open the chat in the existing window.
  Each link used to open a second window, which also set up the app's
  connection watchers and update checks a second time.
- A `+` in a wa.me link's `text=` prefill becomes a space
  (`text=hello+world` → "hello world"); `%2B` stays a literal plus.
- Work inbox (⌘4) loaded slowly (1.7–3.6 s per refresh on a large
  account): chatter in groups not marked Work was held as hidden pending
  items. Only mentions, direct messages and work-group traffic are now
  inbox items; refresh drops to ~80 ms. Marking a group Work pulls in its
  unread traffic from the last 7 days. A one-time migration (v16) cleans
  up existing rows on first launch.
- Hidden group conversations no longer push visible ones out of the
  inbox's 100-conversation limit.

## [0.3.0] - 2026-10-31

### Added

- Local notes: a Notes row pinned at the top of the chat list opens a
  list of Markdown notes (headings, lists, checklists, quotes, code,
  tables, inline styles) with edit and preview modes (`⌘5`, `⌥⌘N`,
  `⇧⌘P`). Notes are stored only on this Mac in
  `Application Support/WhatsAppWork/Notes/notes.json` (folder `0700`,
  file `0600`), written by the app alone. The core never receives them
  and logout does not delete them.

### Changed

- Go dependencies updated, including whatsmeow (2026-10-30) and
  modernc.org/sqlite 1.61.0.
- CI builds and tests the core (vet, tests, race) and the app (build and
  unit tests) on every pull request and push to `main`. Releases are
  still signed and published by hand.

### Fixed

- Group messages that fail to decrypt (for example "no sender key
  state") no longer vanish. They show as "Waiting for this message"
  (or "View once message (open it on your phone)"), the core asks your
  phone for a copy when the sender does not re-send within 5 s, and the
  row upgrades in place when the real message arrives.
- The core reports the app's version (READY line, `/healthz`,
  `-version`). In 0.2.0 it still said 0.1.0, because the version was
  hardcoded. `scripts/build-core.sh` now stamps it from `project.yml`,
  and `release.sh` refuses to sign a build whose bundled core disagrees.

## [0.2.0] - 2026-10-31

**Install this release by hand once** if you run 0.1.0, which has no
updater. From 0.2.0 on, the app updates itself.

### Added

- In-app updates from GitHub Releases. The app checks at launch, every
  12 h, or via WhatsApp Work ▸ Check for Updates…. It installs a newer
  release only if its DMG verifies against the maintainer's Ed25519
  release key. The install happens at quit or on "Restart", as an atomic
  bundle swap. `scripts/release.sh` builds, packages and signs a
  release; see docs/releasing.md.
- Send several images or files in one go. You can multi-select, paste,
  or drop them on the chat or the composer. Files go out one at a time
  (never in parallel, at most 30), and the draft is the first file's
  caption. The batch stops at the first failure, and unsent files stay
  staged.
- wa.me and api.whatsapp.com links open in the app with their text
  prefilled, including links clicked inside a transcript (Account ▸ Set
  as wa.me Link Handler).
- Delete your own messages for everyone, with a confirmation step.
- Optional DM read-receipt suppression: chats are marked read locally
  without telling the sender.
- Resolved @mentions are coloured in the composer, so what you see is
  what is sent.
- A Save button in the image preview.

### Changed

- Enter sends; ⌘/⌥ Enter inserts a newline. The composer grows with its
  text, and ⌘A selects all of it.
- ⌘K search:
  - fixed-height results;
  - an esc button for mouse users;
  - distinct "failed", "no results" and hint states;
  - the ↑/↓ selection stays in view.
- Log Out (which wipes local history) now asks first.
- Keyboard:
  - the snooze panel's H/T/W keys and the reaction panel's 1–4 keys work
    as displayed;
  - "Later today" (which meant one hour) is now "In 1 hour".
- Accessibility:
  - icon-only buttons are labelled;
  - chat and inbox rows read as one element with their state;
  - informative text has higher contrast;
  - scroll animations respect Reduce Motion.

### Fixed

- Scrolling up through history no longer gets stuck, and the reading
  position holds while an older page loads.
- Failures that used to be silent are now shown:
  - a core that failed or was stopped from outside the app gets a
    banner with Restart;
  - an inbox that fails to load shows Try Again;
  - reactions and star / work-group toggles report errors.
- Mentions: multi-word labels arrived corrupted on receivers, and token
  digits now match the wire form.
- The unread badge clears when a chat opens via the list selection.
- A wa.me prefill now reaches a composer that is already open.
- Running the unit tests no longer starts a real core, which used to
  stop the core of a running copy of the app.

## [0.1.0] - 2026-09-13

First public release. Native macOS work-inbox client for WhatsApp:
SwiftUI app + Go sidecar (whatsmeow linked-device protocol) +
SQLite/FTS5, loopback HTTP+WS IPC with a bearer-token stdout handshake.

### Added

- **Login & sync** — QR linked-device login with rotation, full history
  sync into SQLite (keyset pagination, FTS5, idempotent ingest),
  automatic reconnect (including first-dial retry before the network is
  up), logout with local wipe.
- **Messaging** — live send / reply / react with delivery receipts,
  optimistic sends with in-place retry, live reaction updates, edit and
  revoke handling, forwarded markers.
- **Mentions** — `@` autocomplete composition, incoming mention
  resolution and highlight, unread-mentions filter (⌘3); mention wire
  form and echo reconciliation across PN/LID identity forms.
- **Groups** — participant sync, member panel with admin marks and
  click-to-mention, profiles, renames; mIRC-style transcript with
  per-nick stable colors.
- **Search (⌘K)** — FTS5 across messages + chat/contact names, deep-link
  open with anchor scroll.
- **Work inbox (⌘4)** — conversation digests, per-message and per-chat
  Done / Snooze (absolute wake time), realtime `inbox.changed` updates,
  starred work contacts, work groups, Focus Mode (⌘⇧F).
- **Media** — on-demand downloads with a byte-capped transport, bounded
  LRU disk cache (500 MB default), retry, open-external.
- **Notifications** — native macOS notifications with click-through,
  Focus-aware, Dock unread badge.
- **Chat list** — keyset pagination with load-more beyond the first
  199-chat page.

### Security

- Loopback-only IPC: Host allow-list (DNS-rebinding safe), constant-time
  bearer comparison, 5 s read-header timeout.
- Owner-only data directory: umask 077 sidecar-wide, databases and WAL
  sidecars pinned to 0600 and tightened at startup.
- Remote-input hardening: rune-safe length clamps on text, previews,
  mention lists and media IDs; sender-stamped timestamps clamped to a
  sane window; empty-user JIDs rejected; media downloads cut at the
  transport before buffering (FileLength is attacker-supplied).
- Nothing logs message content, tokens, or QR material; session
  credentials live only in `session.db`.

### Performance

- Single-pass WebSocket decoder, keyset queries everywhere, sidecar
  ~38 MB RSS on a 500k-message account (see
  [docs/performance-audit-2026-08.md](docs/performance-audit-2026-08.md)).
- Inbox query driven from the pending-state set with a partial index
  (0.8 ms with an empty queue at 20k-message scale, was a full-table
  scan); row-lookup on the ingest path at 29 µs (was 16.5 ms in large
  chats); LID-merge FTS sync via rowid subquery (161 µs, was a 537 ms
  FTS scan).

### Fixed (pre-release audits)

Three audit rounds before publication — correctness, protocol-contract
drift, SQL/performance, lifecycle state machines, adversarial input —
42+ findings, all fixed with regression tests. Highlights:

- JSON `null` arrays no longer drop whole API responses (search/chats/
  messages/contacts on empty results).
- PN/LID identity duality handled on every jid-keyed path: revokes,
  receipts, reactions, own-reaction toggles, mention echo
  reconciliation, chat folding with flag carry-over.
- QR exhaustion, first-dial failure, and outdated-client/temporary-ban
  device states no longer strand the login screen.
- Sidecar crash-restart and WS seq-gap both refetch the open transcript;
  logout failures surface instead of pretending success.
- Unread counters: revoke decrements are idempotent across history
  replays; out-of-order read receipts cannot hide newer unread traffic.

[Unreleased]: https://github.com/ralfiannor/whatsapp-work/compare/v0.4.1...HEAD
[0.4.1]: https://github.com/ralfiannor/whatsapp-work/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/ralfiannor/whatsapp-work/compare/v0.3.2...v0.4.0
[0.3.2]: https://github.com/ralfiannor/whatsapp-work/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/ralfiannor/whatsapp-work/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/ralfiannor/whatsapp-work/releases/tag/v0.3.0
[0.2.0]: https://github.com/ralfiannor/whatsapp-work/releases/tag/v0.2.0
[0.1.0]: https://github.com/ralfiannor/whatsapp-work/releases/tag/v0.1.0
