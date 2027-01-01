// Package whatsapp is the only package that imports whatsmeow. It owns the
// session store (session.db), converts protocol events into core events, and
// implements core.WAClient for the app layer.
package whatsapp

import (
	"context"
	"database/sql"
	_ "embed"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"google.golang.org/protobuf/proto"

	"go.mau.fi/whatsmeow"
	waCommon "go.mau.fi/whatsmeow/proto/waCommon"
	waCompanionReg "go.mau.fi/whatsmeow/proto/waCompanionReg"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	wlog "go.mau.fi/whatsmeow/util/log"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

// Client wraps whatsmeow.Client behind core.WAClient.
type Client struct {
	// cli and dev belong together and are replaced as a pair when the device
	// is gone (renewDevice); read them through client() and device().
	cli       *whatsmeow.Client
	dev       *store.Device
	container *sqlstore.Container
	waLog     wlog.Logger
	bg        context.Context // canceled by Disconnect: aborts a dial in progress
	stop      context.CancelFunc

	log        *slog.Logger
	sessDB     *sql.DB
	lidCache   map[string]string
	phoneCache map[string]string // lidCache the other way round
	lidCacheAt time.Time

	// pushSeen dedups push-name emissions per sender so a full history
	// re-sync emits one contact per participant, not one per message.
	pushSeen map[string]string

	lastContactsEmit time.Time

	evCh chan core.RawEvent

	mu        sync.Mutex
	connState core.ConnState
	notice    string // see core.EventConnState; belongs to connState
	// deviceGone: the stored device was deleted (or its pairing broke) and
	// whatsmeow refuses to connect it again.
	deviceGone bool
	renewMu    sync.Mutex
	retryTimer *time.Timer
	ownJIDs    []string
	qrCodes    []string
	qrIdx      int
	qrTimer    *time.Timer
	qrGen      uint64 // generation guard: stale timers from an older rotation die
}

// ensureOwnerOnly pins session.db to 0600: it holds the pairing
// credentials. sqlite keeps the mode of a pre-created file; -wal/-shm
// sidecars are covered by the sidecar's umask(077).
func ensureOwnerOnly(path string) error {
	if _, err := os.Stat(path); err != nil {
		if !errors.Is(err, os.ErrNotExist) {
			return err
		}
		f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_RDWR, 0o600)
		if err != nil {
			return err
		}
		return f.Close()
	}
	return os.Chmod(path, 0o600)
}

// New opens (or creates) session.db and prepares the client. It does not
// connect; call Connect (existing session) or StartQRLogin (fresh device).
func New(ctx context.Context, dataDir string, lg *slog.Logger) (*Client, error) {
	if lg == nil {
		lg = slog.Default()
	}
	// whatsmeow's sqlstore.New opens the DB with the dialect as driver name —
	// "sqlite" is modernc's registration. Pragmas travel in the DSN; the
	// query string is stripped from non-file: DSNs by the driver. We keep the
	// *sql.DB handle: whatsmeow_lid_map is read in bulk for LID resolution.
	path := filepath.Join(dataDir, "session.db")
	if err := ensureOwnerOnly(path); err != nil {
		return nil, fmt.Errorf("whatsapp: secure session db: %w", err)
	}
	dsn := path +
		"?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)&_pragma=foreign_keys(ON)" +
		// Overwrite what is deleted: the retry store holds the text of sent
		// messages for a week, and a logout has to take it along
		// (clearSessionLog does the rest).
		"&_pragma=secure_delete(ON)"
	// whatsmeow internal logging stays at warn: it can be chatty, and this
	// app's policy is to never risk logging conversation content.
	waLog := warnAdapter{lg.With("lib", "whatsmeow")}
	sessDB, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("whatsapp: session db open: %w", err)
	}
	container := sqlstore.NewWithDB(sessDB, "sqlite", waLog)
	if err := container.Upgrade(ctx); err != nil {
		sessDB.Close()
		return nil, fmt.Errorf("whatsapp: session store upgrade: %w", err)
	}
	dev, err := container.GetFirstDevice(ctx)
	if err != nil {
		return nil, fmt.Errorf("whatsapp: first device: %w", err)
	}
	if dev.ID == nil {
		// Unlinked from the phone, or cut short in the middle of a logout.
		if err := clearSessionLog(ctx, sessDB); err != nil {
			lg.Warn("whatsapp: session log", "err", err)
		}
	}

	// Pairing identity: mimic WhatsApp Web (Chrome). whatsmeow's defaults
	// register as a web browser (BaseClientPayload Platform=WEB) but leave
	// DeviceProps.PlatformType=UNKNOWN and the QR clientType unset — phones
	// scan the code but refuse to pair with the mismatched device class.
	// Verified against a live web.whatsapp.com QR: its clientType is "1"
	// (PairClientChrome). All three signals must agree.
	store.DeviceProps.PlatformType = waCompanionReg.DeviceProps_CHROME.Enum()
	store.SetOSInfo("Mac OS X", [3]uint32{14, 8, 1})
	// Ask for a full history sync at each login so re-logins re-ingest the
	// past with the current normalizer (dedup makes this idempotent).
	store.DeviceProps.RequireFullSync = proto.Bool(true)

	bg, stop := context.WithCancel(context.WithoutCancel(ctx))
	c := &Client{
		container: container,
		waLog:     waLog,
		bg:        bg,
		stop:      stop,
		log:       lg,
		sessDB:    sessDB,
		evCh:      make(chan core.RawEvent, 512),
	}
	c.useDevice(dev)
	c.refreshOwnJIDs()
	return c, nil
}

// useDevice makes dev the current device, behind a freshly configured
// whatsmeow client.
func (c *Client) useDevice(dev *store.Device) {
	cli := whatsmeow.NewClient(dev, c.waLog)
	cli.BackgroundEventCtx = c.bg
	cli.QRClientType = whatsmeow.PairClientChrome
	// whatsmeow defaults InitialAutoReconnect to false: a failed FIRST dial
	// never retried (autoReconnect only hooks established-socket
	// disconnects), stranding the core in "connecting" when the app launches
	// before the network is up.
	cli.InitialAutoReconnect = true
	// whatsmeow's downloader does an unbounded io.ReadAll of the response
	// body. A hostile peer that stamps a small fileLength but serves
	// gigabytes would OOM the sidecar before the media manager's
	// post-download check runs — cut the body at the transport instead.
	// Slack covers the 10-byte HMAC and media padding.
	cli.SetMediaHTTPClient(&http.Client{
		Transport: &limitedBodyTransport{
			rt:    http.DefaultTransport,
			limit: core.MaxMediaBytes + 4096,
		},
	})
	// Emit per-mutation events during app-state FULL syncs too. The default
	// silently applies the initial snapshot — including the phone's whole
	// contact list — so the contact names WhatsApp Web shows never reached
	// the app.
	cli.EmitAppStateEventsOnFullSync = true
	// A message we cannot decrypt (usually a group sender key that never
	// reached this device) gets a retry receipt asking the SENDER's device to
	// re-send it. When that device stays silent the message is lost for good
	// — most decrypt failures end that way. WhatsApp Web also asks the
	// account's own phone, which holds the decrypted copy; whatsmeow only
	// does that (5 s after the retry receipt, cancelled if the sender's copy
	// lands first) with this flag on. Off by default.
	cli.AutomaticMessageRerequestFromPhone = true
	// The other direction: a recipient who cannot decrypt our message asks for
	// it again, often after we were restarted. In memory only the last 256
	// are kept, and the recipient stays at "Waiting for this message".
	cli.UseRetryMessageStore = true
	cli.AddEventHandler(c.onEvent)
	c.mu.Lock()
	c.cli, c.dev = cli, dev
	c.mu.Unlock()
}

func (c *Client) client() *whatsmeow.Client {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.cli
}

func (c *Client) device() *store.Device {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.dev
}

func (c *Client) refreshOwnJIDs() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.ownJIDs = c.ownJIDs[:0]
	if c.dev.ID != nil && !c.dev.ID.IsEmpty() {
		c.ownJIDs = append(c.ownJIDs, c.dev.ID.ToNonAD().String())
	}
	if !c.dev.LID.IsEmpty() {
		c.ownJIDs = append(c.ownJIDs, c.dev.LID.ToNonAD().String())
	}
}

func (c *Client) ownJIDsCopy() []string {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make([]string, len(c.ownJIDs))
	copy(out, c.ownJIDs)
	return out
}

// LoggedIn reports whether a paired session is stored — not whether the
// socket is authenticated right now (that is StateConnected). At launch and
// while offline only the stored session tells a paired account from a
// missing one.
func (c *Client) LoggedIn() bool { return len(c.ownJIDsCopy()) > 0 }

// forgetDevice records that the session is gone. It does not look at the
// device: whatsmeow deletes it on another goroutine while it dispatches the
// logout event.
func (c *Client) forgetDevice() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.ownJIDs = nil
	c.deviceGone = true
	c.stopRetryLocked()
}

// renewDevice replaces a dead device with a blank one so this process can
// pair again; whatsmeow fails every connect of a deleted device.
func (c *Client) renewDevice() {
	c.renewMu.Lock() // two link requests must not both replace it
	defer c.renewMu.Unlock()
	c.mu.Lock()
	gone, old := c.deviceGone, c.cli
	c.mu.Unlock()
	if !gone {
		return
	}
	old.RemoveEventHandlers()
	go old.Disconnect() // may wait for a dial in progress
	if err := clearSessionLog(context.Background(), c.sessDB); err != nil {
		c.log.Warn("whatsapp: session log", "err", err)
	}
	c.useDevice(c.container.NewDevice())
	c.mu.Lock()
	c.deviceGone = false
	c.mu.Unlock()
}

// OwnJID returns the primary JID ("" before pairing).
func (c *Client) OwnJID() string {
	jids := c.ownJIDsCopy()
	if len(jids) == 0 {
		return ""
	}
	return jids[0]
}

// Events is the normalized event stream consumed by the app ingest loop.
func (c *Client) Events() <-chan core.RawEvent { return c.evCh }

// emit forwards a normalized event to the ingest loop. Blocking is preferred
// over dropping protocol events; the 5 s timeout turns a wedged ingest into a
// loud error instead of silent data loss.
// emitHistory queues a history batch. Unlike emit it waits for as long as it
// takes: whatsmeow hands history over on a goroutine of its own, and a batch
// dropped here is a conversation without its past.
func (c *Client) emitHistory(ev core.RawEvent) {
	select {
	case c.evCh <- ev:
	case <-c.bg.Done():
	}
}

// announceName tells the server our push name, without showing us online.
// Until a client has done that, people who have not saved our number see "-"
// as the sender.
func (c *Client) announceName() {
	if c.device().PushName == "" {
		return // comes with the first app-state sync
	}
	if err := c.client().SendPresence(c.bg, types.PresenceUnavailable); err != nil {
		c.log.Warn("whatsapp: announce push name", "err", err)
	}
}

// pushName is the name a sender gave themselves. WhatsApp sends "-" for
// people without one.
func pushName(name string) string {
	if name == "-" {
		return ""
	}
	return name
}

func (c *Client) emit(ev core.RawEvent) {
	select {
	case c.evCh <- ev:
		return
	default:
	}
	select {
	case c.evCh <- ev:
	case <-time.After(5 * time.Second):
		c.log.Error("whatsapp: event queue full, dropping event (ingest stalled?)")
	}
}

// notePush remembers the last push name emitted for a sender and reports
// whether this one is new. Guarded by mu: the event loop is single-goroutine
// today, but the lock keeps it correct if that ever changes.
func (c *Client) notePush(jid, name string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.pushSeen == nil {
		c.pushSeen = make(map[string]string)
	}
	if prev, ok := c.pushSeen[jid]; ok && prev == name {
		return false
	}
	c.pushSeen[jid] = name
	return true
}

// Connect brings up the socket. With no stored session the server sends QR
// codes (delivered as core.EventQR); pairing completes via PairSuccess.
func (c *Client) Connect(ctx context.Context) error {
	if c.State() == core.StateConnected {
		return nil
	}
	if c.LoggedIn() {
		c.setState(core.StateConnecting, "")
	} else {
		c.setState(core.StateLinking, "")
	}
	err := c.client().Connect()
	if errors.Is(err, whatsmeow.ErrAlreadyConnected) {
		return nil // the socket is up; its events carry the state from here
	}
	if err != nil {
		c.connectFailed("connect failed", "", connectRetryDelay)
		return fmt.Errorf("whatsapp: connect: %w", err)
	}
	return nil
}

// connectFailed settles the state after a failure whatsmeow does not retry
// itself. Without a session the login screen must offer linking again; with
// one the cached chats stay up and we try again after retryIn.
func (c *Client) connectFailed(reason, notice string, retryIn time.Duration) {
	if !c.LoggedIn() {
		c.stopQRRotation()
		c.setRefused(core.StateLoggedOut, reason, notice)
		return
	}
	c.setRefused(core.StateOffline, reason, notice)
	c.mu.Lock()
	defer c.mu.Unlock()
	c.stopRetryLocked()
	c.retryTimer = time.AfterFunc(retryIn, func() {
		if !c.LoggedIn() || c.State() != core.StateOffline || c.bg.Err() != nil {
			return
		}
		if err := c.Connect(context.Background()); err != nil {
			c.log.Warn("whatsapp: reconnect", "err", err)
		}
	})
}

// connectRetryDelay spaces retries after the server refused a connection
// outright: slow enough not to hammer it.
const connectRetryDelay = 5 * time.Minute

// outdatedRetryDelay spaces retries while WhatsApp rejects this version: only
// an update of the app helps, or the server changing its mind.
const outdatedRetryDelay = 6 * time.Hour

func (c *Client) stopRetryLocked() {
	if c.retryTimer != nil {
		c.retryTimer.Stop()
		c.retryTimer = nil
	}
}

// StartQRLogin connects to obtain QR codes, on a fresh device when the last
// one was unlinked. A stored session that lost its connection for good (e.g.
// the stream was taken over elsewhere) reconnects instead.
func (c *Client) StartQRLogin(ctx context.Context) error {
	if c.State() == core.StateConnected {
		return fmt.Errorf("whatsapp: already logged in")
	}
	c.renewDevice()
	return c.Connect(ctx)
}

// Disconnect closes the socket for good (process shutdown). whatsmeow holds
// its socket lock for a whole dial and handshake, so the wait is bounded: the
// app kills a core that takes longer than 2 s to quit.
func (c *Client) Disconnect() {
	c.mu.Lock()
	c.stopRetryLocked()
	c.mu.Unlock()
	c.stop()
	done := make(chan struct{})
	go func() { c.client().Disconnect(); close(done) }()
	select {
	case <-done:
	case <-time.After(time.Second):
	}
}

// clearSessionLog empties session.db-wal. What is deleted is overwritten in
// new pages of that file, while the old ones stay readable further up.
func clearSessionLog(ctx context.Context, db *sql.DB) error {
	var busy, pages, copied int
	if err := db.QueryRowContext(ctx, `PRAGMA wal_checkpoint(TRUNCATE)`).Scan(&busy, &pages, &copied); err != nil {
		return err
	}
	if busy != 0 {
		return errors.New("session.db is in use")
	}
	return nil
}

// Logout removes the session server-side and deletes local session data.
// Without a session (the phone already unlinked us) there is nothing left to
// remove, and the caller still gets to wipe its own data.
func (c *Client) Logout(ctx context.Context) error {
	c.stopQRRotation()
	if c.LoggedIn() {
		cli, dev := c.client(), c.device()
		if err := cli.Logout(ctx); err != nil {
			// Local session removal must happen even if the network call failed.
			c.log.Warn("whatsapp: logout network call failed, removing session anyway", "err", err)
		}
		if err := dev.Delete(ctx); err != nil {
			return fmt.Errorf("whatsapp: delete session: %w", err)
		}
		// The socket survives a failed network call: nothing of the old
		// account may be ingested any more.
		cli.RemoveEventHandlers()
		c.forgetDevice()
		// Failing is no reason to report the logout as failed: the next start
		// without a session tries again.
		if err := clearSessionLog(context.WithoutCancel(ctx), c.sessDB); err != nil {
			c.log.Warn("whatsapp: session log", "err", err)
		}
	}
	c.setState(core.StateLoggedOut, "logout")
	return nil
}

func (c *Client) setState(s core.ConnState, reason string) { c.setRefused(s, reason, "") }

// setRefused is setState with a notice for the user. A later event that leaves
// the state as it is (the socket closing) keeps the notice.
func (c *Client) setRefused(s core.ConnState, reason, notice string) {
	c.mu.Lock()
	prev := c.connState
	if s == core.StateConnected {
		c.stopQRRotationLocked()
		c.stopRetryLocked()
	}
	c.connState = s
	changed := prev != s || (notice != "" && notice != c.notice)
	if changed {
		c.notice = notice
	}
	c.mu.Unlock()
	if changed {
		c.emit(core.EventConnState{State: s, Reason: reason, Notice: notice})
	}
}

// State returns the current connection state (diagnostics/tests).
func (c *Client) State() core.ConnState {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.connState
}

// ---- sending ----

// buildText assembles the outgoing wire message. Plain Conversation carries
// no ContextInfo, so replies and/or mentions upgrade to ExtendedTextMessage.
func (c *Client) buildText(text string, reply *core.ReplyRef, mentioned []string) *waE2E.Message {
	if reply == nil && len(mentioned) == 0 {
		return &waE2E.Message{Conversation: &text}
	}
	ci := &waE2E.ContextInfo{MentionedJID: mentioned}
	if reply != nil && reply.ID != "" {
		participant := reply.Sender
		ci.StanzaID, ci.Participant = &reply.ID, &participant
	}
	return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
		Text:        &text,
		ContextInfo: ci,
	}}
}

func (c *Client) SendText(ctx context.Context, chatJID, text string, reply *core.ReplyRef, mentioned []string) (core.SendAck, error) {
	to, err := types.ParseJID(chatJID)
	if err != nil || to.IsEmpty() {
		return core.SendAck{}, fmt.Errorf("whatsapp: bad chat jid %q", chatJID)
	}
	wireMentions := c.mentionJIDsForWire(to, mentioned)
	c.log.Info("whatsapp: send text", "chat", chatJID,
		"mentions_in", mentioned, "mentions_wire", wireMentions,
		"group_lid_space", to.Server == types.GroupServer && strings.Contains(to.User, "-"))
	resp, err := c.client().SendMessage(ctx, to, c.buildText(mentionWireText(to, text, wireMentions), reply, wireMentions))
	if err != nil {
		return core.SendAck{}, fmt.Errorf("whatsapp: send: %w", err)
	}
	return core.SendAck{MessageID: resp.ID, Timestamp: resp.Timestamp.Unix()}, nil
}

// mentionWireText gates the positional token rewrite to LID-space groups.
// The composer already sends identity-digit tokens for every group; the
// word-boundary swallow below cannot know where a multi-word display label
// ends — applied outside LID space it corrupted labels on receivers
// ("@Sample Contact" became "@digits Contact", the receiver re-rendering the digits
// as the full name plus the swallowed tail).
func mentionWireText(chat types.JID, text string, wireMentions []string) string {
	if chat.Server != types.GroupServer || !strings.Contains(chat.User, "-") {
		return text
	}
	return rewriteMentionTokens(text, wireMentions)
}

// mentionJIDsForWire rewrites mentioned JIDs into the group's own identity
// space. LID-space groups (new-format JIDs, "<phone>-<id>@g.us") expect
// mention entries as @lid — sending the phone form there fails to bind on
// receiving clients: no highlight, and the phone re-renders the raw token
// plus the resolved name (text appears duplicated). Old-format groups and
// chats without a known LID twin pass through unchanged.
func (c *Client) mentionJIDsForWire(chat types.JID, mentioned []string) []string {
	if len(mentioned) == 0 || chat.Server != types.GroupServer ||
		!strings.Contains(chat.User, "-") {
		return mentioned
	}
	out := make([]string, 0, len(mentioned))
	for _, j := range mentioned {
		mapped := j
		if jid, err := types.ParseJID(j); err == nil &&
			jid.Server == types.DefaultUserServer && !jid.IsEmpty() {
			if lid, err := c.client().Store.LIDs.GetLIDForPN(context.Background(), jid.ToNonAD()); err == nil && !lid.IsEmpty() {
				mapped = lid.ToNonAD().String()
			}
		}
		out = append(out, mapped)
	}
	return out
}

// rewriteMentionTokens replaces each "@" display-label token (in order of
// appearance) with "@" + the digits of the corresponding wire JID. In
// LID-space groups that is the token shape official clients emit — e.g.
// "@999000111222333" with MentionedJID 999000111222333@lid — and receivers
// bind the highlight from it; a display-label token with the same JID list
// does not bind there. Tokens pair with the mention list positionally: the
// composer orders its mention list by token position.
func rewriteMentionTokens(text string, wireMentions []string) string {
	if len(wireMentions) == 0 || !strings.Contains(text, "@") {
		return text
	}
	digits := make(map[string]bool, len(wireMentions))
	for _, m := range wireMentions {
		if d := bare(m); d != "" {
			digits[d] = true
		}
	}
	var out strings.Builder
	out.Grow(len(text))
	i, copied := 0, 0
	for at := 0; at < len(text) && i < len(wireMentions); at++ {
		if text[at] != '@' || !isMentionStart(text, at) {
			continue // an e-mail address, or a lone "@"
		}
		token := text[at+1:]
		if sp := strings.IndexAny(token, " \t\n"); sp >= 0 {
			token = token[:sp]
		}
		wire := bare(wireMentions[i])
		if own := token[:leadingDigits(token)]; digits[own] {
			// The composer already sent this one in wire form.
			if own == wire {
				i++
			}
			continue
		}
		i++
		if wire == "" {
			continue // unknown pairing: keep the raw token
		}
		out.WriteString(text[copied:at])
		out.WriteString("@" + wire)
		copied = at + 1 + len(token)
		at = copied - 1
	}
	out.WriteString(text[copied:])
	return out.String()
}

// isMentionStart reports whether the "@" at byte offset at can open a mention:
// not glued to a preceding word, and followed by a label.
func isMentionStart(text string, at int) bool {
	prev, _ := utf8.DecodeLastRuneInString(text[:at])
	next, _ := utf8.DecodeRuneInString(text[at+1:])
	word := func(r rune) bool { return unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_' }
	return (at == 0 || !word(prev)) && at+1 < len(text) && !unicode.IsSpace(next)
}

func leadingDigits(s string) int {
	n := 0
	for n < len(s) && s[n] >= '0' && s[n] <= '9' {
		n++
	}
	return n
}

// SendMedia uploads attachment bytes and sends them as a reply-able media
// message. The returned MediaMeta holds proto + keys so the row can be
// re-downloaded later exactly like incoming media.
func (c *Client) SendMedia(ctx context.Context, chatJID string, data []byte, mime, filename, caption string, reply *core.ReplyRef, mentioned []string) (core.SendAck, *core.MediaMeta, error) {
	to, err := types.ParseJID(chatJID)
	if err != nil || to.IsEmpty() {
		return core.SendAck{}, nil, fmt.Errorf("whatsapp: bad chat jid %q", chatJID)
	}
	mediaType, kind := mediaTypeFor(mime, caption)
	if mediaType == "" {
		return core.SendAck{}, nil, fmt.Errorf("whatsapp: unsupported media type %q", mime)
	}
	up, err := c.client().Upload(ctx, data, mediaType)
	if err != nil {
		return core.SendAck{}, nil, fmt.Errorf("whatsapp: upload: %w", err)
	}

	md := &core.MediaMeta{
		Kind: kind, MIME: mime, Size: int64(len(data)),
		URL: up.URL, DirectPath: up.DirectPath,
		MediaKey: up.MediaKey, FileSHA256: up.FileSHA256, FileEncSHA256: up.FileEncSHA256,
	}
	if len(up.FileEncSHA256) > 0 {
		md.ID = hex.EncodeToString(up.FileEncSHA256)
	}

	if kind == "document" {
		if filename == "" {
			filename = "file"
		}
		md.Filename = filename
	}
	wireMentions := c.mentionJIDsForWire(to, mentioned)
	msg, inner := mediaMessage(kind, up, mime, filename, mentionWireText(to, caption, wireMentions), reply, wireMentions)
	md.Proto, _ = proto.Marshal(inner)

	res, err := c.client().SendMessage(ctx, to, msg)
	if err != nil {
		return core.SendAck{}, nil, fmt.Errorf("whatsapp: send media: %w", err)
	}
	return core.SendAck{MessageID: res.ID, Timestamp: res.Timestamp.Unix()}, md, nil
}

// mediaMessage builds the wire message for an uploaded attachment and returns
// the inner media proto too: that is what the row stores for re-downloads.
func mediaMessage(kind string, up whatsmeow.UploadResponse, mime, filename, caption string, reply *core.ReplyRef, mentioned []string) (*waE2E.Message, proto.Message) {
	var ci *waE2E.ContextInfo
	if len(mentioned) > 0 {
		ci = &waE2E.ContextInfo{MentionedJID: mentioned}
	}
	if reply != nil && reply.ID != "" {
		if ci == nil {
			ci = &waE2E.ContextInfo{}
		}
		ci.StanzaID, ci.Participant = &reply.ID, &reply.Sender
	}
	switch kind {
	case "image":
		x := &waE2E.ImageMessage{
			URL: &up.URL, DirectPath: &up.DirectPath, Mimetype: &mime,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, MediaKey: up.MediaKey,
			FileLength: &up.FileLength, Caption: &caption, ContextInfo: ci,
		}
		return &waE2E.Message{ImageMessage: x}, x
	case "video":
		x := &waE2E.VideoMessage{
			URL: &up.URL, DirectPath: &up.DirectPath, Mimetype: &mime,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, MediaKey: up.MediaKey,
			FileLength: &up.FileLength, Caption: &caption, ContextInfo: ci,
		}
		return &waE2E.Message{VideoMessage: x}, x
	case "audio":
		x := &waE2E.AudioMessage{
			URL: &up.URL, DirectPath: &up.DirectPath, Mimetype: &mime,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, MediaKey: up.MediaKey,
			FileLength: &up.FileLength, ContextInfo: ci,
		}
		return &waE2E.Message{AudioMessage: x}, x
	default: // document
		x := &waE2E.DocumentMessage{
			URL: &up.URL, DirectPath: &up.DirectPath, Mimetype: &mime,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, MediaKey: up.MediaKey,
			FileLength: &up.FileLength, FileName: &filename, Caption: &caption, ContextInfo: ci,
		}
		msg := &waE2E.Message{DocumentMessage: x}
		if caption != "" {
			// Official clients put a document with a caption in this envelope.
			msg = &waE2E.Message{DocumentWithCaptionMessage: &waE2E.FutureProofMessage{Message: msg}}
		}
		return msg, x
	}
}

// mediaTypeFor picks the message kind for a file sent with caption.
func mediaTypeFor(mime, caption string) (whatsmeow.MediaType, string) {
	switch {
	case strings.HasPrefix(mime, "image/"):
		return whatsmeow.MediaImage, "image"
	case strings.HasPrefix(mime, "video/"):
		return whatsmeow.MediaVideo, "video"
	case strings.HasPrefix(mime, "audio/") && caption == "":
		// Audio has no caption on the wire, and the recipient never saw the
		// text. With one it goes as a document, which carries both.
		return whatsmeow.MediaAudio, "audio"
	default:
		return whatsmeow.MediaDocument, "document"
	}
}

func (c *Client) React(ctx context.Context, chatJID string, target core.MessageRef, emoji string) error {
	to, err := types.ParseJID(chatJID)
	if err != nil || to.IsEmpty() {
		return fmt.Errorf("whatsapp: bad chat jid %q", chatJID)
	}
	remote, fromMe := chatJID, target.FromMe
	key := &waCommon.MessageKey{RemoteJID: &remote, ID: &target.ID, FromMe: &fromMe}
	if target.SenderJID != "" && to.Server == types.GroupServer {
		p := target.SenderJID
		key.Participant = &p
	}
	msg := &waE2E.Message{ReactionMessage: &waE2E.ReactionMessage{Key: key, Text: &emoji}}
	if _, err := c.client().SendMessage(ctx, to, msg); err != nil {
		return fmt.Errorf("whatsapp: react: %w", err)
	}
	return nil
}

func (c *Client) MarkRead(ctx context.Context, chatJID, senderJID string, messageIDs []string) error {
	chat, err := types.ParseJID(chatJID)
	if err != nil {
		return fmt.Errorf("whatsapp: bad chat jid %q", chatJID)
	}
	sender, _ := types.ParseJID(senderJID)
	if sender.IsEmpty() {
		sender = chat
	}
	if err := c.client().MarkRead(ctx, messageIDs, time.Now(), chat, sender); err != nil {
		return fmt.Errorf("whatsapp: mark read: %w", err)
	}
	return nil
}

// RevokeMessage sends a protocol-level revoke for one of our own messages
// (delete-for-everyone). Own messages revoke with an empty sender JID —
// BuildRevoke/BuildMessageKey fills FromMe and the group participant.
func (c *Client) RevokeMessage(ctx context.Context, chatJID, messageID string) error {
	chat, err := types.ParseJID(chatJID)
	if err != nil || chat.IsEmpty() {
		return fmt.Errorf("whatsapp: bad chat jid %q", chatJID)
	}
	msg := c.client().BuildRevoke(chat, types.EmptyJID, messageID)
	if _, err := c.client().SendMessage(ctx, chat, msg); err != nil {
		return fmt.Errorf("whatsapp: revoke: %w", err)
	}
	return nil
}

func (c *Client) GroupMembers(ctx context.Context, groupJID string) ([]core.GroupMember, error) {
	gid, err := types.ParseJID(groupJID)
	if err != nil {
		return nil, fmt.Errorf("whatsapp: bad group jid %q", groupJID)
	}
	if gid.Server != types.GroupServer {
		return nil, fmt.Errorf("whatsapp: not a group jid %q", groupJID)
	}
	info, err := c.client().GetGroupInfo(ctx, gid)
	if err != nil {
		return nil, fmt.Errorf("whatsapp: group info: %w", err)
	}
	out := make([]core.GroupMember, 0, len(info.Participants))
	for _, p := range info.Participants {
		role := "member"
		if p.IsSuperAdmin {
			role = "superadmin"
		} else if p.IsAdmin {
			role = "admin"
		}
		// Prefer the phone JID: the app's identity space is PN everywhere
		// (contacts, message senders, LID rewrites); in LID-addressed
		// groups whatsmeow puts the LID in JID and the PN in PhoneNumber.
		jid := p.JID.ToNonAD()
		if !p.PhoneNumber.IsEmpty() {
			jid = p.PhoneNumber.ToNonAD()
		}
		lid := p.LID.ToNonAD()
		if lid.IsEmpty() && p.JID.Server == types.HiddenUserServer {
			lid = p.JID.ToNonAD()
		}
		member := core.GroupMember{JID: jid.String(), Role: role}
		if !lid.IsEmpty() {
			member.LID = lid.String()
		}
		out = append(out, member)
	}
	return out, nil
}

// GroupInfoName fetches a group's current subject.
func (c *Client) GroupInfoName(ctx context.Context, groupJID string) (string, error) {
	gid, err := types.ParseJID(groupJID)
	if err != nil {
		return "", fmt.Errorf("whatsapp: bad group jid %q", groupJID)
	}
	if gid.Server != types.GroupServer {
		return "", fmt.Errorf("whatsapp: not a group jid %q", groupJID)
	}
	info, err := c.client().GetGroupInfo(ctx, gid)
	if err != nil {
		return "", fmt.Errorf("whatsapp: group info: %w", err)
	}
	return info.Name, nil // GroupInfo embeds GroupName; .Name promotes to string
}

// ProfilePicture fetches a user's profile-photo URL. No photo / hidden from
// linked devices returns "" (not an error) — the UI shows an initial instead.
func (c *Client) ProfilePicture(ctx context.Context, jid string) (string, error) {
	target, err := types.ParseJID(jid)
	if err != nil || target.IsEmpty() {
		return "", fmt.Errorf("whatsapp: bad jid %q", jid)
	}
	info, err := c.client().GetProfilePictureInfo(ctx, target, &whatsmeow.GetProfilePictureParams{
		// Local member panel wants the full-size photo, not the 64px preview.
		Preview: false,
	})
	if err != nil {
		// No photo / hidden from linked devices are legitimate "" results
		// (whatsmeow sentinels; their Error() text shares nothing with the
		// old string sniff, which never matched and swallowed real errors).
		if errors.Is(err, whatsmeow.ErrProfilePictureNotSet) ||
			errors.Is(err, whatsmeow.ErrProfilePictureUnauthorized) {
			return "", nil
		}
		return "", fmt.Errorf("whatsapp: profile picture: %w", err)
	}
	if info == nil {
		return "", nil
	}
	return info.URL, nil
}

// UserNames batch-queries the usync directory (the same query WhatsApp Web
// uses for its contact sheet): verified/business display names per JID.
// Regular users' push names do NOT travel here (they ride message
// envelopes), so this exists for business senders that withhold push names.
func (c *Client) UserNames(ctx context.Context, jids []string) (map[string]string, error) {
	if len(jids) == 0 {
		return map[string]string{}, nil
	}
	parsed := make([]types.JID, 0, len(jids))
	for _, s := range jids {
		j, err := types.ParseJID(s)
		if err != nil || j.IsEmpty() || j.Server == types.GroupServer {
			continue
		}
		parsed = append(parsed, j.ToNonAD())
	}
	if len(parsed) == 0 {
		return map[string]string{}, nil
	}
	infos, err := c.client().GetUserInfo(ctx, parsed)
	if errors.Is(err, whatsmeow.ErrIQRateOverLimit) {
		return nil, fmt.Errorf("whatsapp: usync names: %w: %w", core.ErrRateLimited, err)
	}
	if err != nil {
		return nil, fmt.Errorf("whatsapp: usync names: %w", err)
	}
	out := make(map[string]string, len(infos))
	for jid, info := range infos {
		// VerifiedName/Details are optional pointers — dereferencing
		// unguarded panicked the core on the first usync answer set.
		if info.VerifiedName == nil || info.VerifiedName.Details == nil {
			continue
		}
		if name := info.VerifiedName.Details.GetVerifiedName(); name != "" {
			out[jid.ToNonAD().String()] = name
		}
	}
	return out, nil
}

// ResolveLIDs reads whatsmeow's lid→pn mapping table in bulk (the table
// refills organically: whatsmeow records every message's SenderAlt pair).
// Cached for 30 s — the live path consults it per message.
func (c *Client) ResolveLIDs(ctx context.Context) map[string]string {
	lidToPN, _ := c.lidMaps(ctx)
	return lidToPN
}

// ResolvePhones is the same table the other way round. It is built once per
// read of the table: inverting thousands of pairs for every message, reaction
// and chat update was the largest part of handling one.
func (c *Client) ResolvePhones(ctx context.Context) map[string]string {
	_, pnToLID := c.lidMaps(ctx)
	return pnToLID
}

func (c *Client) lidMaps(ctx context.Context) (lidToPN, pnToLID map[string]string) {
	if ctx == nil {
		ctx = context.Background()
	}
	c.mu.Lock()
	if c.lidCache != nil && time.Since(c.lidCacheAt) < 30*time.Second {
		lidToPN, pnToLID = c.lidCache, c.phoneCache
		c.mu.Unlock()
		return lidToPN, pnToLID
	}
	c.mu.Unlock()

	rows, err := c.sessDB.QueryContext(ctx, `SELECT lid, pn FROM whatsmeow_lid_map`)
	if err != nil {
		c.log.Warn("whatsapp: lid map read", "err", err)
		return nil, nil
	}
	defer rows.Close()
	lidToPN, pnToLID = make(map[string]string), make(map[string]string)
	for rows.Next() {
		var lid, pn string // table stores bare user parts — key by full JIDs
		if err := rows.Scan(&lid, &pn); err != nil || lid == "" || pn == "" {
			continue
		}
		lid, pn = lid+"@lid", pn+"@s.whatsapp.net" // server const has no "@"
		lidToPN[lid], pnToLID[pn] = pn, lid
	}
	if err := rows.Err(); err != nil {
		// A partial map must not be cached: identity-duality decisions
		// (canonicalSender, twinContacts) would run against incomplete data
		// for the full TTL. Skip the cache; the next call re-queries.
		c.log.Warn("whatsapp: lid map rows", "err", err)
		return nil, nil
	}
	c.mu.Lock()
	c.lidCache, c.phoneCache, c.lidCacheAt = lidToPN, pnToLID, time.Now()
	c.mu.Unlock()
	return lidToPN, pnToLID
}

// lidsFor is ResolveLIDs plus the lid/pn pairs the stanza itself names. The
// cached table can be 30 s older than the stanza, and a miss files the
// message, or looks up the receipt's rows, under a second identity.
func (c *Client) lidsFor(src *types.MessageSource) map[string]string {
	known, phones := c.lidMaps(context.Background())
	fresh := map[string]string{}
	for _, pair := range [][2]types.JID{{src.Sender, src.SenderAlt}, {src.Chat, src.RecipientAlt}} {
		lid, pn := pair[0], pair[1]
		if lid.Server == types.DefaultUserServer {
			lid, pn = pn, lid
		}
		if lid.Server != types.HiddenUserServer || pn.Server != types.DefaultUserServer || lid.User == "" || pn.User == "" {
			continue
		}
		if l, p := lid.ToNonAD().String(), pn.ToNonAD().String(); known[l] != p {
			fresh[l] = p
		}
	}
	if len(fresh) == 0 {
		return known
	}
	if known == nil {
		return fresh
	}
	// Readers share the cached maps: extend copies.
	merged, phones := maps.Clone(known), maps.Clone(phones)
	for lid, pn := range fresh {
		merged[lid], phones[pn] = pn, lid
	}
	c.mu.Lock()
	c.lidCache, c.phoneCache = merged, phones
	c.mu.Unlock()
	return merged
}

// DownloadMedia rehydrates the stored message proto and fetches + decrypts
// the media bytes (on-demand path — nothing downloads eagerly).
func (c *Client) DownloadMedia(ctx context.Context, kind string, protoBlob []byte) ([]byte, error) {
	if len(protoBlob) == 0 {
		return nil, fmt.Errorf("whatsapp: no stored proto for media")
	}
	msg, err := RehydrateMedia(kind, protoBlob)
	if err != nil {
		return nil, fmt.Errorf("whatsapp: media proto: %w", err)
	}
	data, err := c.client().DownloadAny(ctx, msg)
	if err != nil {
		return nil, fmt.Errorf("whatsapp: download: %w", err)
	}
	return data, nil
}

// RehydrateMedia rebuilds the waE2E.Message wrapper from a stored inner
// media proto. normalize.go persists the INNER message (Marshal of
// ImageMessage etc.); unmarshaling that blob into waE2E.Message directly
// fails with wire-format errors because field numbers collide.
func RehydrateMedia(kind string, blob []byte) (*waE2E.Message, error) {
	msg := &waE2E.Message{}
	var err error
	switch kind {
	case "image":
		x := &waE2E.ImageMessage{}
		err = proto.Unmarshal(blob, x)
		msg.ImageMessage = x
	case "video":
		x := &waE2E.VideoMessage{}
		err = proto.Unmarshal(blob, x)
		msg.VideoMessage = x
	case "audio":
		x := &waE2E.AudioMessage{}
		err = proto.Unmarshal(blob, x)
		msg.AudioMessage = x
	case "document":
		x := &waE2E.DocumentMessage{}
		err = proto.Unmarshal(blob, x)
		msg.DocumentMessage = x
	case "sticker":
		x := &waE2E.StickerMessage{}
		err = proto.Unmarshal(blob, x)
		msg.StickerMessage = x
	default:
		return nil, fmt.Errorf("unknown media kind %q", kind)
	}
	if err != nil {
		return nil, err
	}
	return msg, nil
}

// ---- event handling ----

// onEvent runs on whatsmeow's dispatch goroutine; it only converts and
// forwards — persistence happens in the app ingest loop, preserving order.
func (c *Client) onEvent(raw any) {
	switch evt := raw.(type) {
	case *events.Connected:
		c.refreshOwnJIDs()
		c.setState(core.StateConnected, "")
		c.emitContacts()
		c.emitChatSettings()
		go c.announceName()

	case *events.PushNameSetting:
		go c.announceName()

	case *events.Disconnected:
		if c.LoggedIn() {
			c.setState(core.StateOffline, "socket closed")
		} else if c.State() == core.StateLinking {
			// QR codes are exhausted and the server closed the pre-login
			// socket; whatsmeow does not reconnect those. Staying in
			// "linking" strands the login screen on a dead QR forever —
			// surface logged-out so the UI offers a fresh link.
			c.setState(core.StateLoggedOut, "qr expired")
		}
	case *events.LoggedOut:
		c.forgetDevice()
		c.setState(core.StateLoggedOut, "logged out: "+evt.Reason.String())
	case *events.StreamReplaced:
		c.setState(core.StateLoggedOut, "stream replaced (session used elsewhere)")
	case *events.ClientOutdated:
		// The session is fine and works again after an update of the app.
		c.connectFailed("client outdated", "WhatsApp no longer accepts this version. Update the app.", outdatedRetryDelay)
	case *events.TemporaryBan:
		// The ban ends; a deleted session would have to be linked again.
		c.connectFailed("temporary ban", banNotice(evt), max(evt.Expire, connectRetryDelay))
	case *events.ConnectFailure:
		// Logouts arrive as LoggedOut; this is a refusal whatsmeow does not
		// retry.
		c.connectFailed(evt.Reason.String(), "", connectRetryDelay)
	case *events.KeepAliveTimeout:
		c.log.Warn("whatsapp: keepalive timeout", "count", evt.ErrorCount)

	case *events.QR:
		c.startQRRotation(evt.Codes)
	case *events.PairSuccess:
		c.refreshOwnJIDs()
		c.stopQRRotation()
		// A fresh pairing means a fresh device + directory: let the next
		// Connected emit contacts even if the old account emitted recently.
		c.mu.Lock()
		c.lastContactsEmit = time.Time{}
		c.mu.Unlock()
		c.emit(core.EventPairSuccess{JID: evt.ID.ToNonAD().String()})
	case *events.PairError:
		c.log.Error("whatsapp: pair error", "err", evt.Error)
		// whatsmeow closed the socket without a Disconnected event: drop the
		// dead QR so the login screen offers a new link.
		c.stopQRRotation()
		c.forgetDevice()
		c.setState(core.StateLoggedOut, "pairing failed")

	case *events.Message:
		// The phone's answer to a re-request (UnavailableRequestID) is parsed
		// from a WebMessageInfo like a history record, but it is a live
		// message that failed to decrypt on arrival: it must count as unread
		// and reach the inbox like any other.
		source := "live"
		if evt.SourceWebMsg != nil && evt.UnavailableRequestID == "" {
			source = "history"
		}
		inc, err := Normalize(c.ownJIDsCopy(), evt, source, c.lidsFor(&evt.Info.MessageSource))
		if err != nil {
			c.log.Error("whatsapp: normalize failed", "err", err)
			return
		}
		if inc.Kind == core.IncomingIgnore {
			return
		}
		c.emit(core.EventMessage{Incoming: inc, Source: source})
		// One contact row per (sender, name): offline catch-up replays the
		// same senders many times and a full row per message just floods
		// ingest. History-blob pushnames are handled in ConvertHistory.
		name := pushName(evt.Info.PushName)
		if inc.Kind == core.IncomingNew && !inc.Message.FromMe && name != "" &&
			c.notePush(inc.Message.SenderJID, name) {
			c.emit(core.EventContacts{Contacts: []core.Contact{{
				JID: inc.Message.SenderJID, PushName: name,
			}}})
		}

	case *events.Receipt:
		c.onReceipt(evt)

	case *events.PushName:
		// Emit BOTH identity forms: raw sender may be the LID while the
		// transcript renders the phone JID (canonicalization) — a name row
		// stored under only one form never resolves for the other.
		if pushName(evt.NewPushName) == "" {
			return
		}
		cts := []core.Contact{{JID: evt.JID.ToNonAD().String(), PushName: evt.NewPushName}}
		if alt := evt.JIDAlt.ToNonAD(); !alt.IsEmpty() && alt.String() != evt.JID.ToNonAD().String() {
			cts = append(cts, core.Contact{JID: alt.String(), PushName: evt.NewPushName})
		}
		c.emit(core.EventContacts{Contacts: cts})
	case *events.Contact:
		if a := evt.Action; a != nil {
			// Address-book records frequently carry only FirstName —
			// requiring FullName dropped nearly every contact.
			name := a.GetFullName()
			if name == "" {
				name = a.GetFirstName()
			}
			if name != "" {
				c.emit(core.EventContacts{Contacts: []core.Contact{{
					JID: evt.JID.String(), FullName: name,
				}}})
			}
		}

	case *events.Mute:
		until := muteDeadline(evt.Action)
		c.emitChatSetting(evt.JID, core.ChatSettings{MutedUntil: &until})
	case *events.Pin:
		pinned := evt.Action.GetPinned()
		c.emitChatSetting(evt.JID, core.ChatSettings{Pinned: &pinned})

	case *events.GroupInfo:
		if chat := GroupInfoToChat(evt); chat != nil {
			chat.UpdatedAt = time.Now().Unix()
			c.emit(core.EventChatUpsert{Chat: *chat})
		}

	case *events.HistorySync:
		c.onHistorySync(evt)

	case *events.UndecryptableMessage:
		// whatsmeow asks the sender to re-send, then our own phone
		// (AutomaticMessageRerequestFromPhone); either copy arrives as a
		// normal *events.Message and upgrades this placeholder in place.
		c.log.Warn("whatsapp: undecryptable message",
			"chat", evt.Info.Chat.String(), "id", evt.Info.ID)
		if inc := NormalizeUndecryptable(evt, c.lidsFor(&evt.Info.MessageSource)); inc.Kind != core.IncomingIgnore {
			c.emit(core.EventMessage{Incoming: inc, Source: inc.Message.Source})
		}
	}
}

func banNotice(ban *events.TemporaryBan) string {
	s := "WhatsApp has temporarily banned this account"
	if ban.Expire > 0 {
		s += " until " + time.Now().Add(ban.Expire).Format("2 Jan 15:04")
	}
	return s + " (" + ban.Code.String() + ")."
}

func (c *Client) onReceipt(evt *events.Receipt) {
	var status string
	switch evt.Type {
	case types.ReceiptTypeRead, types.ReceiptTypePlayed: // media played == seen for our purposes
		status = "read"
		if evt.IsFromMe {
			// We read it on another device. WhatsApp only uses the -self
			// types for this when read receipts are turned off.
			status = "read_self"
		}
	case types.ReceiptTypeReadSelf, types.ReceiptTypePlayedSelf:
		status = "read_self"
	case types.ReceiptTypeDelivered:
		status = "delivered"
	default:
		return // retry/sender bookkeeping
	}
	lidMap := c.lidsFor(&evt.MessageSource)
	own := firstOwnPN(c.ownJIDsCopy())
	// The chat key of a receipt can arrive in the @lid form too (LID-migrated
	// direct chats): outgoing rows live under the phone form, so map both.
	chatJID := evt.Chat.ToNonAD().String()
	if pn, ok := lidMap[chatJID]; ok && pn != "" {
		chatJID = pn
	}
	c.emit(core.EventReceipt{
		ChatJID:          chatJID,
		MessageSenderJID: receiptSender(evt.MessageSender, lidMap, own),
		ChatIsGroup:      evt.IsGroup,
		MessageIDs:       evt.MessageIDs,
		Status:           status,
		Timestamp:        evt.Timestamp.Unix(),
	})
}

// receiptSender normalizes the receipt's named message sender to
// the form outgoing rows are stored under (own phone JID). Receipts in
// LID-addressed chats carry the @lid twin, and grouped group receipts can
// omit the sender entirely — either would match zero rows in
// UpdateReceiptStatus and the outgoing ticks would never advance.
func receiptSender(ms types.JID, lidMap map[string]string, ownPN string) string {
	if ms.IsEmpty() {
		// Own-message receipts: the sender of record is us.
		return ownPN
	}
	s := ms.ToNonAD().String()
	if pn, ok := lidMap[s]; ok && pn != "" {
		return pn
	}
	return s
}

func firstOwnPN(ownJIDs []string) string {
	for _, j := range ownJIDs {
		if strings.HasSuffix(j, "@s.whatsapp.net") {
			return j
		}
	}
	if len(ownJIDs) > 0 {
		return ownJIDs[0]
	}
	return ""
}

func (c *Client) onHistorySync(evt *events.HistorySync) {
	data := evt.Data
	if data == nil {
		return
	}
	// One progress event per payload; "done" only at the server's final
	// payload — a per-payload "done" made clients tear down their sync UI
	// (and power assertions) after every conversation chunk.
	stage := "messages"
	if data.GetProgress() >= 100 {
		stage = "done"
	}
	c.emit(core.EventSyncProgress{Stage: stage, Progress: float64(data.GetProgress())})

	for _, ev := range ConvertHistory(c.ownJIDsCopy(), data, c.client().ParseWebMessage, c.ResolveLIDs(context.Background())) {
		c.emitHistory(ev)
	}
	// App state can arrive before the history that creates the chats.
	if len(data.GetConversations()) > 0 {
		c.emitChatSettings()
	}
}

// emitContacts pushes the session store's contact directory (populated by
// history sync) so the app can index names. Throttled: Connected fires on
// every reconnect, and re-upserting the whole directory each time is pure
// write churn — push-name/contact events keep names fresh in between. The
// throttle is stamped only after a successful non-empty emit, so a failed
// read doesn't silence the next reconnect.
func (c *Client) emitContacts() {
	c.mu.Lock()
	fresh := time.Since(c.lastContactsEmit) < 10*time.Minute
	c.mu.Unlock()
	if fresh {
		return
	}
	cts, err := c.device().Contacts.GetAllContacts(context.Background())
	if err != nil {
		c.log.Warn("whatsapp: contacts load", "err", err)
		return
	}
	if len(cts) == 0 {
		return
	}
	c.mu.Lock()
	c.lastContactsEmit = time.Now()
	c.mu.Unlock()
	out := make([]core.Contact, 0, len(cts))
	for jid, ci := range cts {
		out = append(out, core.Contact{
			JID: jid.String(), FullName: ci.FullName, PushName: ci.PushName, BusinessName: ci.BusinessName,
		})
	}
	c.emit(core.EventContacts{Contacts: out})
}

// ---- QR rotation ----

// startQRRotation emits QR codes over time: the first lives 60 s, later ones
// 20 s each (mirrors WhatsApp Web). Rotation stops on connect/pair/logout.
func (c *Client) startQRRotation(codes []string) {
	c.mu.Lock()
	if len(codes) == 0 {
		c.mu.Unlock()
		return
	}
	c.stopQRRotationLocked()
	c.qrGen++
	c.qrCodes, c.qrIdx = codes, 0
	code, wait := c.advanceQRLocked()
	c.mu.Unlock()

	c.emit(core.EventQR{Code: code, ExpiresTS: time.Now().Add(wait).Unix()})
}

// advanceQRLocked arms the timer for the next code and returns the current
// one with its lifetime. Caller holds c.mu.
func (c *Client) advanceQRLocked() (code string, wait time.Duration) {
	if c.qrIdx >= len(c.qrCodes) {
		return "", 0
	}
	code = c.qrCodes[c.qrIdx]
	wait = 20 * time.Second
	if c.qrIdx == 0 {
		wait = 60 * time.Second
	}
	gen := c.qrGen
	c.qrTimer = time.AfterFunc(wait, func() {
		c.mu.Lock()
		if c.qrTimer == nil || c.qrGen != gen {
			c.mu.Unlock()
			return // rotation stopped or restarted under us
		}
		c.qrIdx++
		next, nextWait := c.advanceQRLocked()
		c.mu.Unlock()
		if next == "" {
			return
		}
		// emit outside the lock: a full event channel must never stall
		// every other WhatsApp event under c.mu
		c.emit(core.EventQR{Code: next, ExpiresTS: time.Now().Add(nextWait).Unix()})
	})
	return code, wait
}

func (c *Client) stopQRRotation() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.stopQRRotationLocked()
}

func (c *Client) stopQRRotationLocked() {
	if c.qrTimer != nil {
		c.qrTimer.Stop()
		c.qrTimer = nil
	}
	c.qrCodes, c.qrIdx = nil, 0
}

// ---- logging adapter ----

// warnAdapter bridges whatsmeow's log.Logger onto slog at warn level:
// info/debug are dropped so the library can never flood (or leak into) logs.
type warnAdapter struct{ l *slog.Logger }

func (a warnAdapter) Errorf(msg string, args ...any) { a.l.Error(fmt.Sprintf(msg, args...)) }
func (a warnAdapter) Warnf(msg string, args ...any)  { a.l.Warn(fmt.Sprintf(msg, args...)) }
func (warnAdapter) Infof(string, ...any)             {}
func (warnAdapter) Debugf(string, ...any)            {}
func (a warnAdapter) Sub(module string) wlog.Logger  { return warnAdapter{l: a.l.With("sub", module)} }

// ---- bounded media download ----

// limitedBodyTransport wraps a RoundTripper so every media response body is
// cut at `limit` bytes while streaming — whatsmeow's downloader does an
// unbounded io.ReadAll, so the cap must bite before the bytes land in RAM.
type limitedBodyTransport struct {
	rt    http.RoundTripper
	limit int64
}

func (t *limitedBodyTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	resp, err := t.rt.RoundTrip(req)
	if err != nil {
		return nil, err
	}
	resp.Body = &limitedBody{rc: resp.Body, remaining: t.limit}
	return resp, nil
}

type limitedBody struct {
	rc        io.ReadCloser
	remaining int64
}

func (b *limitedBody) Read(p []byte) (int, error) {
	if b.remaining <= 0 {
		return 0, fmt.Errorf("whatsapp: media download exceeds byte cap")
	}
	if int64(len(p)) > b.remaining {
		p = p[:b.remaining]
	}
	n, err := b.rc.Read(p)
	b.remaining -= int64(n)
	return n, err
}

func (b *limitedBody) Close() error { return b.rc.Close() }

var _ core.WAClient = (*Client)(nil)
