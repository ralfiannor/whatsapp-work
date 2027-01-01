package app_test

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"path/filepath"
	"testing"
	"time"

	"github.com/ralfiannor/whatsapp-work/internal/app"
	"github.com/ralfiannor/whatsapp-work/internal/core"
	"github.com/ralfiannor/whatsapp-work/internal/events"
	"github.com/ralfiannor/whatsapp-work/internal/storage"
)

// benchWA carries an address book the size of a busy account's.
type benchWA struct {
	*fakeWA
	lids, phones map[string]string
}

func (w *benchWA) ResolveLIDs(context.Context) map[string]string   { return w.lids }
func (w *benchWA) ResolvePhones(context.Context) map[string]string { return w.phones }

const (
	benchLIDs  = 6_000
	benchChats = 950
)

func benchPhone(i int) string { return fmt.Sprintf("2547%08d@s.whatsapp.net", i) }

// startBenchApp runs the ingest loop on a store with benchChats chats. next
// waits until n events of a type were emitted.
func startBenchApp(b *testing.B) (wa *benchWA, next func(typ string, n int)) {
	b.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	st, err := storage.Open(ctx, filepath.Join(b.TempDir(), "bench.db"), log)
	if err != nil {
		b.Fatal(err)
	}
	wa = &benchWA{fakeWA: newFakeWA(), lids: map[string]string{}, phones: map[string]string{}}
	for i := range benchLIDs {
		lid, pn := fmt.Sprintf("1000%010d@lid", i), benchPhone(i)
		wa.lids[lid], wa.phones[pn] = pn, lid
	}
	for i := range benchChats {
		if err := st.EnsureChat(ctx, core.Chat{JID: benchPhone(i), Kind: core.KindDirect, DisplayName: "Sample AC Service"}); err != nil {
			b.Fatal(err)
		}
	}
	disp := events.NewDispatcher()
	subID, sub := disp.Subscribe(4096)
	a := app.New(log, st, wa, disp)
	done := make(chan struct{})
	go func() { defer close(done); _ = a.Run(ctx) }()
	b.Cleanup(func() { cancel(); <-done; disp.Unsubscribe(subID); _ = st.Close() })
	return wa, func(typ string, n int) {
		for timeout := time.After(time.Minute); n > 0; {
			select {
			case ev := <-sub:
				if ev.Type == typ {
					n--
				}
			case <-timeout:
				b.Fatalf("no %s event", typ)
			}
		}
	}
}

func benchMessage(i int) core.EventMessage {
	jid := benchPhone(i % benchChats)
	return core.EventMessage{Incoming: core.Incoming{Kind: core.IncomingNew, Message: core.Message{
		MessageID: fmt.Sprintf("live%d", i), ChatJID: jid, SenderJID: jid,
		Timestamp: int64(1_700_000_000 + i), Kind: core.KindText,
		Text: fmt.Sprintf("message %d about the meeting", i), Source: "live",
	}}}
}

// BenchmarkIngestLive is one received message, from the adapter's event to
// the chat.updated the UI gets.
func BenchmarkIngestLive(b *testing.B) {
	wa, next := startBenchApp(b)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		wa.evCh <- benchMessage(i)
		next("chat.updated", 1)
	}
}

// BenchmarkIngestReaction is one reaction, on a message that ends up with 40.
func BenchmarkIngestReaction(b *testing.B) {
	wa, next := startBenchApp(b)
	const targets, reactors = 50, 40
	for i := range targets {
		wa.evCh <- benchMessage(i)
		next("chat.updated", 1)
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		wa.evCh <- core.EventReaction{
			ChatJID: benchPhone(i % targets), TargetMessageID: fmt.Sprintf("live%d", i%targets),
			ReactorJID: benchPhone(i / targets % reactors), Emoji: "👍", Timestamp: int64(1_700_000_000 + i),
		}
		next("reaction.received", 1)
	}
}

// BenchmarkIngestPushName is one changed push name.
func BenchmarkIngestPushName(b *testing.B) {
	wa, next := startBenchApp(b)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		wa.evCh <- core.EventContacts{Contacts: []core.Contact{{
			JID: benchPhone(i % benchLIDs), PushName: fmt.Sprintf("Contact %d", i),
		}}}
		next("contacts.updated", 1)
	}
}
