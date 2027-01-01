package storage_test

import (
	"context"
	"database/sql"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/ralfiannor/whatsapp-work/internal/core"
	"github.com/ralfiannor/whatsapp-work/internal/storage"
)

func ptr[T any](v T) *T { return &v }

func TestApplyChatSettings(t *testing.T) {
	st := openTestStore(t)
	ctx := context.Background()
	const a, b = "254700000002@s.whatsapp.net", "1203630000000000@g.us"
	for _, c := range []core.Chat{chat(a, core.KindDirect, "A"), chat(b, core.KindGroup, "B")} {
		if err := st.EnsureChat(ctx, c); err != nil {
			t.Fatal(err)
		}
	}
	apply := func(want []string, s ...core.ChatSettings) {
		t.Helper()
		got, err := st.ApplyChatSettings(ctx, s)
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("changed = %v, want %v", got, want)
		}
	}
	get := func(jid string) *core.Chat {
		t.Helper()
		c, err := st.GetChat(ctx, jid)
		if err != nil {
			t.Fatal(err)
		}
		return c
	}

	// Unknown chats are skipped, not created and not an error.
	apply([]string{a, b},
		core.ChatSettings{JID: a, Pinned: ptr(true), MutedUntil: ptr(core.MutedForever)},
		core.ChatSettings{JID: "254700000099@s.whatsapp.net", Pinned: ptr(true)},
		core.ChatSettings{JID: b, MutedUntil: ptr(time.Now().Unix() + 3600)})
	if c := get(a); !c.IsPinned || !c.IsMuted || c.MutedUntil != core.MutedForever {
		t.Fatalf("a = %+v", c)
	}
	// Replaying the same state reports nothing.
	apply(nil, core.ChatSettings{JID: a, Pinned: ptr(true), MutedUntil: ptr(core.MutedForever)})
	// A nil field keeps its stored value.
	apply([]string{a}, core.ChatSettings{JID: a, Pinned: ptr(false)})
	if c := get(a); c.IsPinned || !c.IsMuted {
		t.Fatalf("unpin touched the mute: %+v", c)
	}
	apply([]string{a}, core.ChatSettings{JID: a, MutedUntil: ptr(int64(0))})
	if c := get(a); c.IsMuted {
		t.Fatalf("still muted: %+v", c)
	}
	// A deadline in the past is no longer a mute.
	apply([]string{b}, core.ChatSettings{JID: b, MutedUntil: ptr(time.Now().Unix() - 1)})
	if c := get(b); c.IsMuted {
		t.Fatalf("expired mute still reported: %+v", c)
	}
}

func TestMergeLIDChatsKeepsMuteAndPin(t *testing.T) {
	st := openTestStore(t)
	ctx := context.Background()
	const pn, lid = "254799000111@s.whatsapp.net", "999000111222333@lid"
	for _, jid := range []string{pn, lid} {
		if err := st.EnsureChat(ctx, chat(jid, core.KindDirect, "Sample AC Service")); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := st.ApplyChatSettings(ctx, []core.ChatSettings{
		{JID: lid, Pinned: ptr(true), MutedUntil: ptr(core.MutedForever)},
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.MergeLIDChats(ctx, map[string]string{lid: pn}); err != nil {
		t.Fatal(err)
	}
	c, err := st.GetChat(ctx, pn)
	if err != nil {
		t.Fatal(err)
	}
	if !c.IsPinned || !c.IsMuted {
		t.Fatalf("merge lost mute/pin: %+v", c)
	}
}

// Both run in request paths: the pinned lookup on every first chat-list page,
// the inbox on every refetch.
func TestHotQueriesUseIndexes(t *testing.T) {
	dir := t.TempDir()
	st, err := storage.Open(context.Background(), dir, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	files, _ := filepath.Glob(filepath.Join(dir, "*.db"))
	if len(files) != 1 {
		t.Fatalf("db files = %v", files)
	}
	db, err := sql.Open("sqlite", files[0])
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	plan := func(query string, args ...any) string {
		rows, err := db.Query(`EXPLAIN QUERY PLAN `+query, args...)
		if err != nil {
			t.Fatal(err)
		}
		defer rows.Close()
		var out strings.Builder
		for rows.Next() {
			var id, parent, x int
			var detail string
			if err := rows.Scan(&id, &parent, &x, &detail); err != nil {
				t.Fatal(err)
			}
			out.WriteString(detail + "\n")
		}
		return out.String()
	}
	if p := plan(storage.PinnedChatsQuery); !strings.Contains(p, "idx_chats_pinned") || strings.Contains(p, "TEMP B-TREE") {
		t.Errorf("pinned chats:\n%s", p)
	}
	p := plan(storage.InboxQuery, 0, 0, 50)
	if !strings.Contains(p, "idx_local_state_pending") || strings.Contains(p, "SCAN m\n") || strings.Contains(p, "SCAN messages") {
		t.Errorf("inbox:\n%s", p)
	}
	p = plan(storage.SnoozedQuery, 0, 0, 50)
	if !strings.Contains(p, "idx_local_state_pending") || strings.Contains(p, "SCAN m\n") || strings.Contains(p, "SCAN messages") {
		t.Errorf("snoozed:\n%s", p)
	}
}
