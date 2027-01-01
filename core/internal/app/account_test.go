package app_test

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/ralfiannor/whatsapp-work/internal/app"
	"github.com/ralfiannor/whatsapp-work/internal/core"
	"github.com/ralfiannor/whatsapp-work/internal/events"
	"github.com/ralfiannor/whatsapp-work/internal/storage"
)

const aliceLID = "999000111222333@lid"

func liveText(id, chat, sender, text string, ts int64) core.RawEvent {
	return core.EventMessage{Source: "live", Incoming: core.Incoming{Kind: core.IncomingNew,
		Message: core.Message{MessageID: id, ChatJID: chat, SenderJID: sender,
			Timestamp: ts, Kind: core.KindText, Text: text, Source: "live"}}}
}

// settle waits until everything pushed before it went through ingest.
func settle(t *testing.T, fw *fakeWA, ch <-chan events.Event) []events.Event {
	t.Helper()
	fw.push(core.EventConnState{State: core.StateOffline})
	fw.push(core.EventConnState{State: core.StateConnected})
	fw.push(core.EventConnState{State: core.StateConnecting, Reason: "settled"})
	var seen []events.Event
	for {
		ev := waitAny(t, ch)
		if m, ok := ev.Data.(map[string]any); ok && m["reason"] == "settled" {
			return seen
		}
		seen = append(seen, ev)
	}
}

func waitAny(t *testing.T, ch <-chan events.Event) events.Event {
	t.Helper()
	select {
	case ev := <-ch:
		return ev
	case <-time.After(5 * time.Second):
		t.Fatal("no event")
		return events.Event{}
	}
}

func has(evs []events.Event, typ string) bool {
	for _, ev := range evs {
		if ev.Type == typ {
			return true
		}
	}
	return false
}

// History still queued when the user logs out belongs to the account whose
// data was just wiped.
func TestLogoutDropsQueuedEvents(t *testing.T) {
	a, fw, d, st := newTestApp(t)
	ctx := context.Background()
	sub := subscribe(t, d, 4096)
	for i := range 60 {
		var items []core.Incoming
		for j := range 50 {
			items = append(items, core.Incoming{Kind: core.IncomingNew, Message: core.Message{
				MessageID: fmt.Sprintf("o%d-%d", i, j), ChatJID: alice, SenderJID: alice,
				Timestamp: 1700000100, Kind: core.KindText, Text: "old", Source: "history"}})
		}
		fw.push(core.EventHistoryBatch{Chat: core.Chat{JID: alice, Kind: core.KindDirect}, Items: items})
	}
	if err := a.Logout(ctx); err != nil {
		t.Fatal(err)
	}
	settle(t, fw, sub)
	if msgs, _ := st.ListMessages(ctx, alice, 0, 0, 10); len(msgs) != 0 {
		t.Fatal("messages of the old account came back after Logout")
	}
	// The next pairing starts clean and is ingested again.
	fw.push(core.EventPairSuccess{JID: me})
	fw.push(liveText("n1", alice, alice, "new", 1700000200))
	settle(t, fw, sub)
	if msgs, _ := st.ListMessages(ctx, alice, 0, 0, 10); len(msgs) != 1 {
		t.Fatalf("after pairing again: %d messages, want 1", len(msgs))
	}
}

// The device is unlinked at that point: a client that gave up waiting must
// not leave its chats behind.
func TestLogoutFinishesWithoutCaller(t *testing.T) {
	a, fw, d, st := newTestApp(t)
	sub := subscribe(t, d, 64)
	fw.push(liveText("m1", alice, alice, "hi", 1700000100))
	waitFor(t, sub, "chat.updated")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := a.Logout(ctx); err != nil {
		t.Fatal(err)
	}
	if c, _ := st.GetChat(context.Background(), alice); c != nil {
		t.Fatal("chat survived the logout")
	}
}

func TestPairingAccounts(t *testing.T) {
	for name, tc := range map[string]struct {
		second string
		keep   bool
	}{
		"same account keeps its chats": {"254700000001:9@s.whatsapp.net", true},
		"other account starts empty":   {"254700000005@s.whatsapp.net", false},
	} {
		t.Run(name, func(t *testing.T) {
			_, fw, d, st := newTestApp(t)
			sub := subscribe(t, d, 64)
			fw.push(core.EventPairSuccess{JID: "254700000001:3@s.whatsapp.net"})
			fw.push(liveText("m1", alice, alice, "hi", 1700000100))
			fw.push(core.EventConnState{State: core.StateLoggedOut, Reason: "unlinked from the phone"})
			fw.push(core.EventPairSuccess{JID: tc.second})
			settle(t, fw, sub)
			if msgs, _ := st.ListMessages(context.Background(), alice, 0, 0, 10); (len(msgs) == 1) != tc.keep {
				t.Fatalf("%d messages after pairing %s", len(msgs), tc.second)
			}
		})
	}
}

func TestSessionStateEdges(t *testing.T) {
	a, fw, d, _ := newTestApp(t)
	sub := subscribe(t, d, 64)
	fw.push(core.EventConnState{State: core.StateLinking})
	fw.push(core.EventQR{Code: "2@live", ExpiresTS: 1})
	fw.push(core.EventSyncProgress{Stage: "messages", Progress: 40})
	fw.push(core.EventConnState{State: core.StateLoggedOut, Reason: "qr expired"})
	fw.push(core.EventQR{Code: "2@dead", ExpiresTS: 1}) // the adapter's rotation timer
	for waitFor(t, sub, "connection.changed").Data.(map[string]any)["state"] != "logged_out" {
	}
	time.Sleep(50 * time.Millisecond)
	if s := a.Session(context.Background()); s.QR != nil || s.Sync != nil {
		t.Fatalf("logged out, but /session has qr=%v sync=%v", s.QR, s.Sync)
	}
}

// The first /session after launch decides between login screen and chats.
func TestStoredSessionStartsConnecting(t *testing.T) {
	st, err := storage.Open(context.Background(), t.TempDir(), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	fw := newFakeWA()
	fw.loggedIn = true
	if s := app.New(nil, st, fw, events.NewDispatcher()).State(); s != core.StateConnecting {
		t.Fatalf("state = %q", s)
	}
}

// The chat row carries preview, unread and mention counters: any change to
// its newest message has to reach the list, not only the transcript.
func TestIncomingChangesRefreshChatRow(t *testing.T) {
	_, fw, d, st := newTestApp(t)
	sub := subscribe(t, d, 128)
	fw.push(liveText("m1", alice, alice, "meet at 9", 1700000100))
	settle(t, fw, sub)

	fw.push(core.EventMessage{Source: "live", Incoming: core.Incoming{Kind: core.IncomingEdit, Message: core.Message{
		MessageID: "m1", ChatJID: alice, SenderJID: alice, Kind: core.KindText, Text: "meet at 10", EditedTS: 1700000200}}})
	c := waitFor(t, sub, "chat.updated").Data.(core.Chat)
	if c.LastPreview != "meet at 10" || c.LID != aliceLID {
		t.Fatalf("after edit: preview %q lid %q", c.LastPreview, c.LID)
	}
	settle(t, fw, sub)

	fw.push(core.EventMessage{Source: "live", Incoming: core.Incoming{Kind: core.IncomingRevoke,
		Revoke: core.RevokeRef{ChatJID: alice, MessageID: "m1", SenderJID: alice, Timestamp: 1700000300}}})
	evs := settle(t, fw, sub)
	if !has(evs, "chat.updated") || !has(evs, "inbox.changed") {
		t.Fatal("revoke did not refresh the chat row and the inbox")
	}
	if c, _ := st.GetChat(context.Background(), alice); c.UnreadCount != 0 {
		t.Fatalf("unread = %d after revoke", c.UnreadCount)
	}

	fw.push(core.EventChatUpsert{Chat: core.Chat{JID: group, Kind: core.KindGroup, DisplayName: "Old Subject"}})
	settle(t, fw, sub)
	fw.push(core.EventChatUpsert{Chat: core.Chat{JID: group, Kind: core.KindGroup, DisplayName: "Group Purchasing"}})
	if c := waitFor(t, sub, "chat.updated").Data.(core.Chat); c.DisplayName != "Group Purchasing" {
		t.Fatalf("rename emitted %q", c.DisplayName)
	}
}

// A row stored before its sender's LID was mapped sits under the @lid form;
// what changes it later names the phone form.
func TestChangesReachRowsStoredUnderLID(t *testing.T) {
	_, fw, d, st := newTestApp(t)
	ctx := context.Background()
	sub := subscribe(t, d, 128)
	fw.push(liveText("g1", group, aliceLID, "draft", 1700000100))
	fw.push(liveText("g2", group, me, "x", 1700000110))
	fw.push(core.EventMessage{Source: "live", Incoming: core.Incoming{Kind: core.IncomingEdit, Message: core.Message{
		MessageID: "g1", ChatJID: group, SenderJID: alice, Kind: core.KindText, Text: "final", EditedTS: 1700000200}}})
	fw.push(core.EventReaction{ChatJID: group, TargetMessageID: "g2", ReactorJID: aliceLID, Emoji: "👍", Timestamp: 1})
	fw.push(core.EventReaction{ChatJID: group, TargetMessageID: "g2", ReactorJID: alice, Emoji: "🎉", Timestamp: 2})
	settle(t, fw, sub)
	msgs, _ := st.ListMessages(ctx, group, 0, 0, 10)
	for _, m := range msgs {
		if m.MessageID == "g1" && m.Text != "final" {
			t.Errorf("edit lost: %q", m.Text)
		}
		if m.MessageID == "g2" && (len(m.Reactions) != 1 || m.Reactions[0].Emoji != "🎉") {
			t.Errorf("reactions = %+v, want the newest one only", m.Reactions)
		}
	}
	fw.push(core.EventMessage{Source: "live", Incoming: core.Incoming{Kind: core.IncomingRevoke,
		Revoke: core.RevokeRef{ChatJID: group, MessageID: "g1", SenderJID: alice, Timestamp: 1700000300}}})
	settle(t, fw, sub)
	if id, _ := st.LookupMessageRow(ctx, group, "g1"); id != 0 {
		if m, _ := st.GetMessage(ctx, id); !m.Revoked {
			t.Error("revoke lost")
		}
	}
}

func TestHistoryBatchAppliesChangesToItsOwnMessages(t *testing.T) {
	_, fw, d, st := newTestApp(t)
	sub := subscribe(t, d, 64)
	msg := func(id string) core.Incoming {
		return core.Incoming{Kind: core.IncomingNew, Message: core.Message{MessageID: id, ChatJID: alice,
			SenderJID: alice, Timestamp: 1700000050, Kind: core.KindText, Text: "x", Source: "history"}}
	}
	fw.push(core.EventHistoryBatch{Chat: core.Chat{JID: alice, Kind: core.KindDirect}, Items: []core.Incoming{
		{Kind: core.IncomingRevoke, Revoke: core.RevokeRef{ChatJID: alice, MessageID: "h1", SenderJID: alice, Timestamp: 1700000060}},
		{Kind: core.IncomingReaction, Reaction: core.ReactionRef{ChatJID: alice, TargetMessageID: "h2", ReactorJID: alice, Emoji: "👍", Timestamp: 1}},
		msg("h1"), msg("h2"),
	}})
	evs := settle(t, fw, sub)
	if has(evs, "message.updated") {
		t.Error("history sync emits per-message events")
	}
	msgs, _ := st.ListMessages(context.Background(), alice, 0, 0, 10)
	for _, m := range msgs {
		if m.MessageID == "h1" && !m.Revoked || m.MessageID == "h2" && len(m.Reactions) != 1 {
			t.Errorf("%s: revoked=%v reactions=%v", m.MessageID, m.Revoked, m.Reactions)
		}
	}
}

func TestFarSnoozeDoesNotSpin(t *testing.T) {
	a, fw, d, _ := newTestApp(t)
	sub := subscribe(t, d, 4096)
	fw.push(liveText("m1", alice, alice, "hi", 1700000100))
	settle(t, fw, sub)
	if err := a.SetChatSnooze(context.Background(), alice, core.MutedForever); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	if n := len(sub); n != 1 {
		t.Fatalf("%d events after one snooze, want 1", n)
	}
}

func TestMarkChatReadReportsFailedReceipts(t *testing.T) {
	st, err := storage.Open(context.Background(), t.TempDir(), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	if err := st.EnsureChat(ctx, core.Chat{JID: alice, Kind: core.KindDirect}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.InsertMessage(ctx, &core.Message{MessageID: "m1", ChatJID: alice, SenderJID: alice,
		Timestamp: 1700000100, Kind: core.KindText, Text: "hi", Source: "live"}); err != nil {
		t.Fatal(err)
	}
	a := app.New(nil, st, offlineWA{newFakeWA()}, events.NewDispatcher())
	if err := a.MarkChatRead(ctx, alice, true); err == nil {
		t.Fatal("reported success: the client clears a badge that comes back")
	}
	if c, _ := st.GetChat(ctx, alice); c.UnreadCount != 1 {
		t.Fatalf("unread = %d, want 1", c.UnreadCount)
	}
}

type offlineWA struct{ *fakeWA }

func (offlineWA) MarkRead(context.Context, string, string, []string) error {
	return errors.New("offline")
}
func (offlineWA) GroupMembers(context.Context, string) ([]core.GroupMember, error) {
	return []core.GroupMember{{JID: alice, Role: "admin", LID: aliceLID}}, nil
}

func TestCachedGroupMembersKeepLID(t *testing.T) {
	st, err := storage.Open(context.Background(), t.TempDir(), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	a := app.New(nil, st, offlineWA{newFakeWA()}, events.NewDispatcher())
	for _, source := range []string{"network", "cache"} {
		if m, err := a.GroupMembers(context.Background(), group); err != nil || m[0].LID != aliceLID {
			t.Fatalf("%s: %+v %v", source, m, err)
		}
	}
}

func TestSendMediaReplyKeepsQuote(t *testing.T) {
	a, fw, d, _ := newTestApp(t)
	sub := subscribe(t, d, 64)
	fw.push(liveText("m1", alice, alice, "which one?", 1700000100))
	settle(t, fw, sub)
	m, err := a.SendMedia(context.Background(), alice, []byte("x"), "image/png", "a.png", "", &core.ReplyRef{ID: "m1", Sender: alice}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if m.QuotedText != "which one?" {
		t.Fatalf("quoted_text = %q", m.QuotedText)
	}
}

type hangUpWA struct {
	*fakeWA
	hangUp context.CancelFunc
}

func (h hangUpWA) SendText(ctx context.Context, chat, text string, r *core.ReplyRef, m []string) (core.SendAck, error) {
	defer h.hangUp() // the client goes away right after WhatsApp accepted it
	return h.fakeWA.SendText(ctx, chat, text, r, m)
}

func TestSentMessageIsStoredWithoutCaller(t *testing.T) {
	st, err := storage.Open(context.Background(), t.TempDir(), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx, cancel := context.WithCancel(context.Background())
	a := app.New(nil, st, hangUpWA{newFakeWA(), cancel}, events.NewDispatcher())
	if _, err := a.SendText(ctx, alice, "hello", nil, nil); err != nil {
		t.Fatal(err)
	}
	if msgs, _ := st.ListMessages(context.Background(), alice, 0, 0, 10); len(msgs) != 1 {
		t.Fatal("message is on the wire but not in the transcript")
	}
}

// A logout whose wipe was cut short is finished at the next start; one that
// never took place leaves the data alone.
func TestUnfinishedLogout(t *testing.T) {
	ctx := context.Background()
	start := func(t *testing.T, loggedIn bool) bool {
		a, fw, d, st := newTestApp(t)
		sub := subscribe(t, d, 64)
		fw.push(liveText("m1", alice, alice, "hi", 1700000100))
		waitFor(t, sub, "chat.updated")
		if err := st.SetWipePending(ctx, true); err != nil {
			t.Fatal(err)
		}
		fw.loggedIn = loggedIn
		if err := a.FinishPendingWipe(ctx); err != nil {
			t.Fatal(err)
		}
		if pending, err := st.WipePending(ctx); pending || err != nil {
			t.Fatalf("still pending: %v, %v", pending, err)
		}
		c, _ := st.GetChat(ctx, alice)
		return c != nil
	}
	if start(t, false) {
		t.Error("session gone: the chat survived the start")
	}
	if !start(t, true) {
		t.Error("session still there: the chat was wiped")
	}

	a, fw, _, st := newTestApp(t)
	fw.logoutErr = errors.New("no connection")
	if err := a.Logout(ctx); err == nil {
		t.Fatal("a failed logout was reported as done")
	}
	if pending, err := st.WipePending(ctx); pending || err != nil {
		t.Fatalf("after a failed logout: pending %v, %v", pending, err)
	}
}

// Data of an account linked after an unfinished wipe is not the data that
// wipe was for.
func TestPairingWithdrawsTheWipe(t *testing.T) {
	_, fw, d, st := newTestApp(t)
	sub := subscribe(t, d, 64)
	if err := st.SetWipePending(context.Background(), true); err != nil {
		t.Fatal(err)
	}
	fw.push(core.EventPairSuccess{JID: me})
	settle(t, fw, sub)
	if pending, err := st.WipePending(context.Background()); pending || err != nil {
		t.Fatalf("pending %v, %v", pending, err)
	}
}

// WhatsApp has its acknowledgement for everything in the queue and does not
// send it again.
func TestStopStoresTheQueue(t *testing.T) {
	a, fw, _, st := newTestApp(t)
	const n = 60
	for i := range n {
		fw.push(liveText(fmt.Sprintf("m%d", i), alice, alice, "hi", 1700000100+int64(i)))
	}
	a.Stop(5 * time.Second)
	if msgs, err := st.ListMessages(context.Background(), alice, 0, 0, 100); err != nil || len(msgs) != n {
		t.Fatalf("stored %d of %d messages, %v", len(msgs), n, err)
	}
}
