package whatsapp

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	waBinary "go.mau.fi/whatsmeow/binary"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

func waitState(t *testing.T, c *Client, want core.ConnState) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for c.State() != want {
		if time.Now().After(deadline) {
			t.Fatalf("state = %q, want %q", c.State(), want)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// refusing answers every dial with one HTTP status, so no test touches the
// network.
type refusing int

func (code refusing) RoundTrip(r *http.Request) (*http.Response, error) {
	return &http.Response{StatusCode: int(code), Status: http.StatusText(int(code)), Proto: "HTTP/1.1",
		ProtoMajor: 1, ProtoMinor: 1, Header: http.Header{}, Body: io.NopCloser(strings.NewReader("")), Request: r}, nil
}

func refuseDials(c *Client) {
	hc := &http.Client{Transport: refusing(http.StatusForbidden)}
	c.client().SetWebsocketHTTPClient(hc)
	c.client().SetPreLoginHTTPClient(hc)
}

// A paired account must be recognizable before the socket authenticates:
// the core connects by itself at launch only when LoggedIn says so.
func TestStoredSessionCountsAsLoggedIn(t *testing.T) {
	ctx, dir := context.Background(), t.TempDir()
	c := pairedClientIn(t, dir)
	c.sessDB.Close()
	c, err := New(ctx, dir, nil) // next launch
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.sessDB.Close() })
	if !c.LoggedIn() || c.OwnJID() != "254700000001@s.whatsapp.net" {
		t.Fatalf("LoggedIn = %v, OwnJID = %q", c.LoggedIn(), c.OwnJID())
	}
	// First dial failed, whatsmeow keeps retrying: that is offline, not
	// logged out.
	c.setState(core.StateConnecting, "")
	c.onEvent(&events.Disconnected{})
	if c.State() != core.StateOffline {
		t.Fatalf("state = %q after a failed first dial", c.State())
	}
}

func TestRelinkAfterDeviceIsGone(t *testing.T) {
	for name, kill := range map[string]func(*Client){
		"unlinked from the phone": func(c *Client) {
			c.client().DangerousInternals().HandleStreamError(context.Background(), &waBinary.Node{
				Tag: "stream:error", Attrs: waBinary.Attrs{"code": "401"},
				Content: []waBinary.Node{{Tag: "conflict", Attrs: waBinary.Attrs{"type": "device_removed"}}}})
		},
		"rejected on reconnect": func(c *Client) {
			c.client().DangerousInternals().HandleConnectFailure(context.Background(), &waBinary.Node{
				Tag: "failure", Attrs: waBinary.Attrs{"reason": "401"}})
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := pairedClient(t)
			c.setState(core.StateConnected, "")
			kill(c)
			waitState(t, c, core.StateLoggedOut)
			if c.LoggedIn() {
				t.Fatal("LoggedIn after the device was deleted")
			}
			c.renewDevice()
			dev := c.device()
			if dev.Deleted || dev.ID != nil || c.client().Store != dev {
				t.Fatalf("device not replaced: deleted=%v id=%v", dev.Deleted, dev.ID)
			}
			// A refused connection hands the login screen its buttons back.
			refuseDials(c)
			if err := c.StartQRLogin(context.Background()); err == nil {
				t.Fatal("StartQRLogin succeeded against a refusing server")
			}
			if c.State() != core.StateLoggedOut {
				t.Fatalf("state = %q after a refused link", c.State())
			}
		})
	}
}

// "Log Out" is the way to wipe local data; it must work when the phone
// already removed the session.
func TestLogoutWithoutSession(t *testing.T) {
	c, err := New(context.Background(), t.TempDir(), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.sessDB.Close() })
	if err := c.Logout(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func TestLogoutForgetsSession(t *testing.T) {
	c := pairedClient(t)
	if err := c.Logout(context.Background()); err != nil { // offline: the network call fails
		t.Fatal(err)
	}
	if c.LoggedIn() || c.State() != core.StateLoggedOut {
		t.Fatalf("LoggedIn = %v, state = %q", c.LoggedIn(), c.State())
	}
}

func TestConnectionStateTransitions(t *testing.T) {
	t.Run("refused with a session keeps the chats and retries", func(t *testing.T) {
		c := pairedClient(t)
		c.setState(core.StateConnecting, "")
		c.client().DangerousInternals().HandleConnectFailure(context.Background(), &waBinary.Node{
			Tag: "failure", Attrs: waBinary.Attrs{"reason": "409"}})
		waitState(t, c, core.StateOffline)
		c.mu.Lock()
		armed := c.retryTimer != nil
		c.mu.Unlock()
		if !armed {
			t.Fatal("no retry armed, and whatsmeow does not reconnect by itself here")
		}
		c.Disconnect()
	})
	// Both end by themselves or with an update of the app: a deleted session
	// would cost the user a new link and a full history sync.
	for name, evt := range map[string]any{
		"temporary ban":    &events.TemporaryBan{Code: 101, Expire: time.Hour},
		"outdated version": &events.ClientOutdated{},
	} {
		t.Run(name+" keeps the session", func(t *testing.T) {
			c := pairedClient(t)
			c.setState(core.StateConnecting, "")
			c.onEvent(&events.Disconnected{}) // the socket can close first
			c.onEvent(evt)
			var last core.EventConnState
			for len(c.evCh) > 0 {
				if e, ok := (<-c.evCh).(core.EventConnState); ok {
					last = e
				}
			}
			if last.State != core.StateOffline || last.Notice == "" {
				t.Errorf("the user is not told: %+v", last)
			}
			c.mu.Lock()
			armed := c.retryTimer != nil
			c.mu.Unlock()
			if c.State() != core.StateOffline || !c.LoggedIn() || c.device().Deleted || !armed {
				t.Fatalf("state = %q, LoggedIn = %v, retry armed = %v", c.State(), c.LoggedIn(), armed)
			}
			c.Disconnect()
		})
	}
	t.Run("server restart", func(t *testing.T) {
		c := pairedClient(t)
		c.setState(core.StateConnected, "")
		c.client().DangerousInternals().HandleStreamError(context.Background(), &waBinary.Node{
			Tag: "stream:error", Attrs: waBinary.Attrs{"code": "503"}})
		c.onEvent(&events.Disconnected{})
		if c.State() != core.StateOffline {
			t.Fatalf("state = %q", c.State())
		}
	})
	t.Run("failed pairing drops the dead QR", func(t *testing.T) {
		c, err := New(context.Background(), t.TempDir(), nil)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.sessDB.Close() })
		c.setState(core.StateLinking, "")
		c.startQRRotation([]string{"a", "b"})
		c.onEvent(&events.PairError{Error: errors.New("hmac mismatch")})
		c.mu.Lock()
		armed := c.qrTimer != nil
		c.mu.Unlock()
		if c.State() != core.StateLoggedOut || armed {
			t.Fatalf("state = %q, QR timer armed = %v", c.State(), armed)
		}
	})
}

// The lid→pn table is cached for 30 s; the pair a stanza names itself must
// be used at once, or one contact splits into two threads.
func TestStanzaLIDPairBeatsStaleCache(t *testing.T) {
	c := pairedClient(t)
	c.ResolveLIDs(context.Background()) // cached while the pair is unknown
	const alice = "254700000002@s.whatsapp.net"
	lid := types.NewJID("999000111222333", types.HiddenUserServer)
	in := c.client().DangerousInternals()

	src, err := in.ParseMessageSource(&waBinary.Node{Tag: "message", Attrs: waBinary.Attrs{
		"from": mustJID(t, "254700000001@s.whatsapp.net"), "recipient": lid, "peer_recipient_pn": mustJID(t, alice)}}, true)
	if err != nil {
		t.Fatal(err)
	}
	c.onEvent(&events.UndecryptableMessage{Info: types.MessageInfo{MessageSource: src, ID: "O1", Timestamp: time.Unix(1_790_000_000, 0)}})
	if m := (<-c.evCh).(core.EventMessage).Incoming.Message; m.ChatJID != alice {
		t.Errorf("own message filed under %s", m.ChatJID)
	}

	c.mu.Lock()
	c.lidCache = map[string]string{}
	c.mu.Unlock()
	r, _, err := in.ParseReceipt(&waBinary.Node{Tag: "receipt", Attrs: waBinary.Attrs{
		"from": lid, "sender_pn": mustJID(t, alice), "id": "O2", "t": "1790000000", "type": "read"}})
	if err != nil {
		t.Fatal(err)
	}
	c.onEvent(r)
	if e := (<-c.evCh).(core.EventReceipt); e.ChatJID != alice || e.Status != "read" {
		t.Errorf("receipt = %+v", e)
	}
}

// Reading a chat on the phone arrives as a plain "read" receipt from
// ourselves unless read receipts are turned off.
func TestOwnReadReceiptAdvancesReadPosition(t *testing.T) {
	c := pairedClient(t)
	const me, alice = "254700000001@s.whatsapp.net", "254700000002@s.whatsapp.net"
	for name, attrs := range map[string]waBinary.Attrs{
		"direct": {"from": mustJID(t, me), "recipient": mustJID(t, alice)},
		"group":  {"from": mustJID(t, "1203630000000000@g.us"), "participant": mustJID(t, me), "recipient": mustJID(t, alice)},
	} {
		attrs["id"], attrs["t"], attrs["type"] = "M1", "1790000000", "read"
		r, _, err := c.client().DangerousInternals().ParseReceipt(&waBinary.Node{Tag: "receipt", Attrs: attrs})
		if err != nil {
			t.Fatal(err)
		}
		c.onEvent(r)
		if e := (<-c.evCh).(core.EventReceipt); e.Status != "read_self" {
			t.Errorf("%s: status = %q", name, e.Status)
		}
	}
}
