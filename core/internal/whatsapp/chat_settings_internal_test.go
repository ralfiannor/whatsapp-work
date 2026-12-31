package whatsapp

import (
	"context"
	"reflect"
	"testing"
	"time"

	"google.golang.org/protobuf/proto"

	"go.mau.fi/whatsmeow/proto/waAdv"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

// pairedClient is a Client over a real session store with a stored device,
// never connected.
func pairedClient(t *testing.T) *Client {
	t.Helper()
	return pairedClientIn(t, t.TempDir())
}

func pairedClientIn(t *testing.T, dir string) *Client {
	t.Helper()
	ctx := context.Background()
	c, err := New(ctx, dir, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.sessDB.Close() })
	c.dev.ID = &types.JID{User: "254700000001", Device: 7, Server: types.DefaultUserServer}
	c.dev.Account = &waAdv.ADVSignedDeviceIdentity{
		Details:             []byte{},
		AccountSignature:    make([]byte, 64),
		AccountSignatureKey: make([]byte, 32),
		DeviceSignature:     make([]byte, 64),
	}
	if err := c.dev.Save(ctx); err != nil {
		t.Fatal(err)
	}
	c.refreshOwnJIDs()
	return c
}

func nextSettings(t *testing.T, c *Client) map[string][2]int64 {
	t.Helper()
	select {
	case ev := <-c.Events():
		out := map[string][2]int64{}
		for _, s := range ev.(core.EventChatSettings).Settings {
			v := [2]int64{-1, -1} // -1 = not part of the update
			if s.Pinned != nil {
				v[0] = 0
				if *s.Pinned {
					v[0] = 1
				}
			}
			if s.MutedUntil != nil {
				v[1] = *s.MutedUntil
			}
			out[s.JID] = v
		}
		return out
	case <-time.After(time.Second):
		t.Fatal("no chat settings event")
		return nil
	}
}

func TestChatSettingsReplayAndIdentity(t *testing.T) {
	c := pairedClient(t)
	ctx := context.Background()
	group := types.NewJID("1203630000000000", types.GroupServer)
	plain := types.NewJID("254700000002", types.DefaultUserServer)
	pn := types.NewJID("254700000003", types.DefaultUserServer)
	lid := types.NewJID("999000111222333", types.HiddenUserServer)
	if err := c.dev.LIDs.PutLIDMapping(ctx, lid, pn); err != nil {
		t.Fatal(err)
	}

	settings := c.dev.ChatSettings
	deadline := time.Unix(1_900_000_000, 0)
	for _, err := range []error{
		settings.PutMutedUntil(ctx, group, store.MutedForever),
		settings.PutPinned(ctx, plain, true),
		settings.PutMutedUntil(ctx, pn, store.MutedForever), // stale phone-form row
		settings.PutMutedUntil(ctx, lid, deadline),
	} {
		if err != nil {
			t.Fatal(err)
		}
	}

	c.emitChatSettings()
	want := map[string][2]int64{
		group.String(): {0, core.MutedForever},
		plain.String(): {1, 0},
		pn.String():    {0, deadline.Unix()},
	}
	if got := nextSettings(t, c); !reflect.DeepEqual(got, want) {
		t.Fatalf("replay = %v\nwant     %v", got, want)
	}

	// Writes go to the identity form the phone files the chat under.
	for in, want := range map[types.JID]types.JID{pn: lid, plain: plain, group: group} {
		if got, err := c.settingsJID(ctx, in.String()); err != nil || got != want {
			t.Errorf("settingsJID(%s) = %s, %v; want %s", in, got, err, want)
		}
	}

	// A live change keyed by the LID lands on the phone-form chat.
	c.onEvent(&events.Mute{JID: lid, Action: &waSyncAction.MuteAction{Muted: proto.Bool(false)}})
	if got := nextSettings(t, c); got[pn.String()] != [2]int64{-1, 0} {
		t.Fatalf("live unmute = %v", got)
	}
	c.onEvent(&events.Pin{JID: group, Action: &waSyncAction.PinAction{Pinned: proto.Bool(true)}})
	if got := nextSettings(t, c); got[group.String()] != [2]int64{1, -1} {
		t.Fatalf("live pin = %v", got)
	}
}

func TestMuteDeadline(t *testing.T) {
	for name, tc := range map[string]struct {
		action *waSyncAction.MuteAction
		want   int64
	}{
		"nil":     {nil, 0},
		"unmuted": {&waSyncAction.MuteAction{Muted: proto.Bool(false), MuteEndTimestamp: proto.Int64(-1)}, 0},
		"always":  {&waSyncAction.MuteAction{Muted: proto.Bool(true), MuteEndTimestamp: proto.Int64(-1)}, core.MutedForever},
		"timed":   {&waSyncAction.MuteAction{Muted: proto.Bool(true), MuteEndTimestamp: proto.Int64(1_900_000_000_000)}, 1_900_000_000},
	} {
		if got := muteDeadline(tc.action); got != tc.want {
			t.Errorf("%s: %d, want %d", name, got, tc.want)
		}
	}
}
