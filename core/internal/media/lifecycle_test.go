package media_test

import (
	"context"
	"os"
	"testing"
	"time"

	"github.com/ralfiannor/whatsapp-work/internal/core"
	"github.com/ralfiannor/whatsapp-work/internal/media"
	"github.com/ralfiannor/whatsapp-work/internal/storage"
)

// seedShared stores a message whose media id (and so cache file) is the same
// for every call: one image forwarded several times.
func seedShared(t *testing.T, st *storage.Store, id, chat, sender string) core.Message {
	t.Helper()
	ctx := context.Background()
	kind := core.KindDirect
	if chat != sender {
		kind = core.KindGroup
	}
	if err := st.EnsureChat(ctx, core.Chat{JID: chat, Kind: kind}); err != nil {
		t.Fatal(err)
	}
	m := core.Message{MessageID: id, ChatJID: chat, SenderJID: sender, Timestamp: 1700000100,
		Kind: core.KindDocument, Source: "live",
		Media: &core.MediaMeta{ID: "aabbcc", Kind: "document", MIME: "application/pdf", Size: 6,
			Filename: "invoice.pdf", Proto: []byte("p")}}
	if _, err := st.InsertMessage(ctx, &m); err != nil {
		t.Fatal(err)
	}
	return m
}

const (
	mGroup = "120363000000000001@g.us"
	mPeer  = "254700000002@s.whatsapp.net"
	mLID   = "999000111222333@lid"
)

func filesIn(t *testing.T, dir string) int {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	return len(entries)
}

func TestEvictionClearsEveryRowSharingTheFile(t *testing.T) {
	ctx := context.Background()
	m, st, _ := newManager(t, 1<<20, &fakeDL{data: []byte("6bytes")})
	a, b := seedShared(t, st, "f1", mPeer, mPeer), seedShared(t, st, "f2", mPeer, mPeer)
	for _, id := range []int64{a.ID, b.ID} {
		if _, err := m.EnsureDownloaded(ctx, id); err != nil {
			t.Fatal(err)
		}
	}
	announced := map[int64]string{}
	small, err := media.New(st, &fakeDL{}, m.Dir(), 6, 1, func(id int64, _ string, md core.MediaMeta) {
		announced[id] = md.State
	})
	if err != nil {
		t.Fatal(err)
	}
	defer small.Close()
	small.EvictLRU(ctx) // over the cap by one item
	for _, id := range []int64{a.ID, b.ID} {
		row, err := st.GetMedia(ctx, id)
		if err != nil {
			t.Fatal(err)
		}
		if _, _, err := small.FileInfo(ctx, id); row.State == "downloaded" && err != nil {
			t.Errorf("row %d claims to be downloaded, but its file is gone", id)
		}
		if announced[id] != row.State {
			t.Errorf("row %d is %q, clients were told %q", id, row.State, announced[id])
		}
	}
}

func TestDownloadKeepsFileMetadata(t *testing.T) {
	m, st, _ := newManager(t, 1<<20, &fakeDL{data: []byte("6bytes")})
	md, err := m.EnsureDownloaded(context.Background(), seedShared(t, st, "f1", mPeer, mPeer).ID)
	if err != nil {
		t.Fatal(err)
	}
	if md.Filename != "invoice.pdf" {
		t.Fatalf("filename after download = %q", md.Filename)
	}
}

func TestDownloadSurvivesItsFirstCaller(t *testing.T) {
	gate := make(chan struct{})
	m, st, updates := newManager(t, 1<<20, &fakeDL{data: []byte("6bytes"), gate: gate})
	a := seed(t, st, "c1", 1700000100)
	ctx, cancel := context.WithCancel(context.Background())
	owner, waiter := make(chan error, 1), make(chan error, 1)
	go func() { _, err := m.EnsureDownloaded(ctx, a.ID); owner <- err }()
	waitUpdate(t, updates, "downloading")
	go func() { _, err := m.EnsureDownloaded(context.Background(), a.ID); waiter <- err }()
	cancel() // the first HTTP client goes away
	close(gate)
	for _, ch := range []chan error{owner, waiter} {
		select {
		case err := <-ch:
			if err != nil {
				t.Errorf("download failed: %v", err)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("download never finished")
		}
	}
	if row, _ := st.GetMedia(context.Background(), a.ID); row.State != "downloaded" {
		t.Fatalf("state = %q", row.State)
	}
}

func TestLogoutLeavesNoDecryptedFiles(t *testing.T) {
	ctx := context.Background()

	t.Run("file of a deduplicated row", func(t *testing.T) {
		m, st, _ := newManager(t, 1<<20, &fakeDL{data: []byte("private")})
		lid := seedShared(t, st, "a", mGroup, mLID)
		if _, err := m.EnsureDownloaded(ctx, lid.ID); err != nil {
			t.Fatal(err)
		}
		seedShared(t, st, "a", mGroup, mPeer)
		if _, err := st.RewriteSenderJIDs(ctx, map[string]string{mLID: mPeer}); err != nil {
			t.Fatal(err)
		}
		if err := m.ClearAll(ctx); err != nil {
			t.Fatal(err)
		}
		if n := filesIn(t, m.Dir()); n != 0 {
			t.Fatalf("%d file(s) left", n)
		}
	})

	t.Run("download finishing after the wipe", func(t *testing.T) {
		gate := make(chan struct{})
		m, st, updates := newManager(t, 1<<20, &fakeDL{data: []byte("private"), gate: gate})
		a := seed(t, st, "l1", 1700000100)
		done := make(chan error, 1)
		go func() { _, err := m.EnsureDownloaded(ctx, a.ID); done <- err }()
		waitUpdate(t, updates, "downloading")
		if err := m.ClearAll(ctx); err != nil {
			t.Fatal(err)
		}
		if err := st.Wipe(ctx); err != nil {
			t.Fatal(err)
		}
		close(gate)
		if err := <-done; err == nil {
			t.Error("a download for a wiped row reported success")
		}
		if n := filesIn(t, m.Dir()); n != 0 {
			t.Fatalf("%d file(s) left", n)
		}
	})
}
