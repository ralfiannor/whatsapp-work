package app_test

import (
	"context"
	"errors"
	"fmt"
	"testing"

	"github.com/ralfiannor/whatsapp-work/internal/app"
	"github.com/ralfiannor/whatsapp-work/internal/core"
	"github.com/ralfiannor/whatsapp-work/internal/storage"
)

func ptr[T any](v T) *T { return &v }

func seedChat(t *testing.T, st *storage.Store, jid string, ts int64) {
	t.Helper()
	ctx := context.Background()
	if err := st.EnsureChat(ctx, core.Chat{JID: jid, Kind: core.KindDirect, DisplayName: "Sample"}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.InsertMessage(ctx, &core.Message{
		MessageID: "m" + jid, ChatJID: jid, SenderJID: jid, Timestamp: ts,
		Kind: core.KindText, Text: "hi", Source: "live", MentionedJIDs: []string{},
	}); err != nil {
		t.Fatal(err)
	}
}

func TestChatSettingsFromPhone(t *testing.T) {
	_, fw, d, st := newTestApp(t)
	seedChat(t, st, alice, 1700000000)
	ch := subscribe(t, d, 16)

	fw.push(core.EventChatSettings{Settings: []core.ChatSettings{
		{JID: alice, Pinned: ptr(true), MutedUntil: ptr(core.MutedForever)},
	}})
	c := waitFor(t, ch, "chat.updated").Data.(core.Chat)
	if !c.IsPinned || !c.IsMuted {
		t.Fatalf("chat.updated = %+v", c)
	}
}

// Settings arrive under the phone JID; the row may not have been folded yet.
func TestChatSettingsReachRowStoredUnderLID(t *testing.T) {
	_, fw, d, st := newTestApp(t)
	const lid = "999000111222333@lid"
	seedChat(t, st, lid, 1700000000)
	ch := subscribe(t, d, 16)

	fw.push(core.EventChatSettings{Settings: []core.ChatSettings{{JID: alice, Pinned: ptr(true)}}})
	if c := waitFor(t, ch, "chat.updated").Data.(core.Chat); !c.IsPinned {
		t.Fatalf("chat.updated = %+v", c)
	}
}

func TestPinLimitHoldsForSimultaneousRequests(t *testing.T) {
	a, _, _, st := newTestApp(t)
	const n = 8
	for i := range n {
		seedChat(t, st, fmt.Sprintf("25470000001%d@s.whatsapp.net", i), 1700000000+int64(i))
	}
	errs := make(chan error, n)
	for i := range n {
		go func() {
			errs <- a.SetChatPinned(context.Background(), fmt.Sprintf("25470000001%d@s.whatsapp.net", i), true)
		}()
	}
	pinned := 0
	for range n {
		if err := <-errs; err == nil {
			pinned++
		} else if !errors.Is(err, app.ErrPinLimit) {
			t.Error(err)
		}
	}
	if pinned != 3 {
		t.Fatalf("%d chats pinned, the limit is 3", pinned)
	}
}

func TestSetChatMuteWritesPhoneFirst(t *testing.T) {
	a, fw, d, st := newTestApp(t)
	ctx := context.Background()
	seedChat(t, st, alice, 1700000000)

	fw.settingErr = errors.New("offline")
	if err := a.SetChatMute(ctx, alice, core.MutedForever); err == nil {
		t.Fatal("mute reported success while WhatsApp refused it")
	}
	if c, _ := st.GetChat(ctx, alice); c.IsMuted {
		t.Fatal("chat muted locally although the phone never learned about it")
	}

	fw.settingErr = nil
	ch := subscribe(t, d, 16)
	if err := a.SetChatMute(ctx, alice, core.MutedForever); err != nil {
		t.Fatal(err)
	}
	if c := waitFor(t, ch, "chat.updated").Data.(core.Chat); !c.IsMuted {
		t.Fatalf("chat.updated = %+v", c)
	}
	if got := fw.mutes[len(fw.mutes)-1]; got != (muteCall{alice, core.MutedForever}) {
		t.Fatalf("sent %+v", got)
	}
	if err := a.SetChatMute(ctx, "254700000099@s.whatsapp.net", 0); !errors.Is(err, storage.ErrNotFound) {
		t.Fatalf("unknown chat: %v", err)
	}
}

func TestPinLimitAndFirstPage(t *testing.T) {
	a, fw, _, st := newTestApp(t)
	ctx := context.Background()
	jid := func(i int) string { return fmt.Sprintf("25470000010%d@s.whatsapp.net", i) }
	for i := range 6 { // 0 is the oldest
		seedChat(t, st, jid(i), 1700000000+int64(i))
	}
	for i := range 3 {
		if err := a.SetChatPinned(ctx, jid(i), true); err != nil {
			t.Fatal(err)
		}
	}
	if err := a.SetChatPinned(ctx, jid(3), true); !errors.Is(err, app.ErrPinLimit) {
		t.Fatalf("4th pin: %v", err)
	}
	if len(fw.pins) != 3 {
		t.Fatalf("over-limit pin reached WhatsApp: %+v", fw.pins)
	}
	// Re-pinning an already pinned chat is not a 4th pin.
	if err := a.SetChatPinned(ctx, jid(0), true); err != nil {
		t.Fatal(err)
	}

	// Page of 4 = chats 5,4,3,2; pinned 1 and 0 lie beyond it, 2 inside it.
	page, err := a.Chats(ctx, 4, 0, "", "all")
	if err != nil {
		t.Fatal(err)
	}
	got, err := a.WithPinned(ctx, page)
	if err != nil {
		t.Fatal(err)
	}
	var order []string
	for _, c := range got {
		order = append(order, c.JID)
	}
	want := []string{jid(2), jid(1), jid(0), jid(5), jid(4), jid(3)}
	if fmt.Sprint(order) != fmt.Sprint(want) {
		t.Fatalf("order = %v\nwant    %v", order, want)
	}
}
