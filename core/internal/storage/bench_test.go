package storage_test

import (
	"context"
	"fmt"
	"os"
	"strconv"
	"testing"
	"time"

	"github.com/ralfiannor/whatsapp-work/internal/core"
	"github.com/ralfiannor/whatsapp-work/internal/storage"
)

// benchFixtureSize controls the search/page fixture size (WW_BENCH_N to
// override; the performance record in docs/performance.md uses 150k).
func benchFixtureSize() int {
	if n, err := strconv.Atoi(os.Getenv("WW_BENCH_N")); err == nil && n > 0 {
		return n
	}
	return 50_000
}

func seedBenchFixture(b *testing.B) (*storage.Store, string) {
	b.Helper()
	st := openTestStore(b)
	ctx := context.Background()
	jid := "bench@s.whatsapp.net"
	if err := st.EnsureChat(ctx, core.Chat{JID: jid, Kind: core.KindDirect, DisplayName: "Bench"}); err != nil {
		b.Fatal(err)
	}
	n := benchFixtureSize()
	const chunk = 500
	var buf []core.Message
	for i := 0; i < n; i++ {
		text := fmt.Sprintf("message %d about %s plans", i, fillerWord(i))
		if i%100 == 0 { // ~1% hit rate: realistic search selectivity
			text = fmt.Sprintf("message %d about deployment staging failures", i)
		}
		buf = append(buf, core.Message{
			MessageID: fmt.Sprintf("b%d", i), ChatJID: jid, SenderJID: jid,
			Timestamp: int64(1_700_000_000 + i), Kind: core.KindText,
			Text:   text,
			Source: "history", MentionedJIDs: []string{},
		})
		if len(buf) == chunk {
			if _, err := st.InsertMessages(ctx, buf); err != nil {
				b.Fatal(err)
			}
			buf = buf[:0]
		}
	}
	if len(buf) > 0 {
		if _, err := st.InsertMessages(ctx, buf); err != nil {
			b.Fatal(err)
		}
	}
	return st, jid
}

// fillerWord cycles unrelated vocabulary so FTS match lists stay selective.
func fillerWord(i int) string {
	words := []string{"lunch", "weekend", "design", "invoice", "meeting", "travel", "reading", "music", "weather", "family"}
	return words[i%len(words)]
}

// BenchmarkInsertMessagesBatch measures bulk history ingest throughput
// (rows/sec incl. FTS trigger + preview updates).
func BenchmarkInsertMessagesBatch(b *testing.B) {
	st, jid := seedBenchFixture(b)
	ctx := context.Background()
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		var buf []core.Message
		for j := 0; j < 500; j++ {
			buf = append(buf, core.Message{
				MessageID: fmt.Sprintf("x%d-%d", i, j), ChatJID: jid, SenderJID: jid,
				Timestamp: int64(1_800_000_000 + i*1000 + j), Kind: core.KindText,
				Text: "bench insert row", Source: "history", MentionedJIDs: []string{},
			})
		}
		if _, err := st.InsertMessages(ctx, buf); err != nil {
			b.Fatal(err)
		}
	}
	b.StopTimer()
	b.ReportMetric(float64(b.N*500)/b.Elapsed().Seconds(), "rows/s")
}

// BenchmarkInsertMessagesRedeliver measures re-ingesting rows we already
// hold — every row of a login's full history re-sync takes this path.
func BenchmarkInsertMessagesRedeliver(b *testing.B) {
	st, jid := seedBenchFixture(b)
	ctx := context.Background()
	n := benchFixtureSize()
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		var buf []core.Message
		for j := 0; j < 500; j++ {
			k := (i*500 + j) % n
			buf = append(buf, core.Message{
				MessageID: fmt.Sprintf("b%d", k), ChatJID: jid, SenderJID: jid,
				Timestamp: int64(1_700_000_000 + k), Kind: core.KindText,
				Text: fmt.Sprintf("message %d about %s plans", k, fillerWord(k)),
				Source: "history", MentionedJIDs: []string{},
			})
		}
		if _, err := st.InsertMessages(ctx, buf); err != nil {
			b.Fatal(err)
		}
	}
	b.StopTimer()
	b.ReportMetric(float64(b.N*500)/b.Elapsed().Seconds(), "rows/s")
}

// BenchmarkListMessagesPage is the chat-switch storage cost (page 1, 50 rows).
func BenchmarkListMessagesPage(b *testing.B) {
	st, jid := seedBenchFixture(b)
	ctx := context.Background()
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		if _, err := st.ListMessages(ctx, jid, 0, 0, 50); err != nil {
			b.Fatal(err)
		}
	}
}

// BenchmarkSearchFTS is the ⌘K search cost over the fixture.
func BenchmarkSearchFTS(b *testing.B) {
	st, _ := seedBenchFixture(b)
	ctx := context.Background()
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		hits, err := st.SearchMessages(ctx, "deployment staging", 25)
		if err != nil || len(hits) == 0 {
			b.Fatalf("hits=%d err=%v", len(hits), err)
		}
	}
}

// BenchmarkSearchFTSPrefix is the same search before the last word is typed
// to its end, as every keystroke in the search panel sends it.
func BenchmarkSearchFTSPrefix(b *testing.B) {
	st, _ := seedBenchFixture(b)
	ctx := context.Background()
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		hits, err := st.SearchMessages(ctx, "deployment sta", 25)
		if err != nil || len(hits) == 0 {
			b.Fatalf("hits=%d err=%v", len(hits), err)
		}
	}
}

// BenchmarkChatsPage is the chat-list query cost.
func BenchmarkChatsPage(b *testing.B) {
	st, _ := seedBenchFixture(b)
	ctx := context.Background()
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		if _, err := st.ListChats(ctx, 50, 0, "", storage.FilterAll); err != nil {
			b.Fatal(err)
		}
	}
}

// BenchmarkInbox is the /inbox refetch cost on a live-traffic fixture
// shaped like a real account: most incoming traffic lands in groups that
// are NOT marked Work (never inbox items), the rest in DMs and one work
// group.
// BenchmarkPinnedChats is the extra query the first chat-list page pays:
// three pins among 1000 chats, all older than the page.
func BenchmarkPinnedChats(b *testing.B) {
	st := openTestStore(b)
	ctx := context.Background()
	pinned := true
	var pins []core.ChatSettings
	for i := range 1000 {
		jid := fmt.Sprintf("2547001%05d@s.whatsapp.net", i)
		if err := st.EnsureChat(ctx, core.Chat{JID: jid, Kind: core.KindDirect, DisplayName: "Bench"}); err != nil {
			b.Fatal(err)
		}
		m := msg(fmt.Sprintf("p%d", i), jid, jid, false, 1700000000+int64(i), "hi")
		if _, err := st.InsertMessage(ctx, &m); err != nil {
			b.Fatal(err)
		}
		if i < 3 {
			pins = append(pins, core.ChatSettings{JID: jid, Pinned: &pinned})
		}
	}
	if _, err := st.ApplyChatSettings(ctx, pins); err != nil {
		b.Fatal(err)
	}
	b.ResetTimer()
	for b.Loop() {
		if got, err := st.PinnedChats(ctx); err != nil || len(got) != 3 {
			b.Fatalf("pinned = %d, %v", len(got), err)
		}
	}
}

func BenchmarkInbox(b *testing.B) {
	st := openTestStore(b)
	ctx := context.Background()
	n := benchFixtureSize()
	chats := []core.Chat{{JID: "work@g.us", Kind: core.KindGroup, DisplayName: "Work"}}
	for i := 0; i < 20; i++ {
		chats = append(chats, core.Chat{JID: fmt.Sprintf("noise%d@g.us", i), Kind: core.KindGroup})
	}
	for i := 0; i < 30; i++ {
		chats = append(chats, core.Chat{JID: fmt.Sprintf("2547%08d@s.whatsapp.net", i), Kind: core.KindDirect})
	}
	for _, c := range chats {
		if err := st.EnsureChat(ctx, c); err != nil {
			b.Fatal(err)
		}
	}
	if err := st.SetChatWork(ctx, "work@g.us", true); err != nil {
		b.Fatal(err)
	}
	base := time.Now().Unix() - int64(n)
	var buf []core.Message
	for i := 0; i < n; i++ {
		var jid string
		switch {
		case i%100 < 96:
			jid = fmt.Sprintf("noise%d@g.us", i%20)
		case i%100 < 99:
			jid = fmt.Sprintf("2547%08d@s.whatsapp.net", i%30)
		default:
			jid = "work@g.us"
		}
		buf = append(buf, core.Message{
			MessageID: fmt.Sprintf("l%d", i), ChatJID: jid, SenderJID: "254700000001@s.whatsapp.net",
			Timestamp: base + int64(i), Kind: core.KindText, Text: "live chatter",
			Source: "live", MentionedJIDs: []string{},
		})
		if len(buf) == 500 {
			if _, err := st.InsertMessages(ctx, buf); err != nil {
				b.Fatal(err)
			}
			buf = buf[:0]
		}
	}
	if len(buf) > 0 {
		if _, err := st.InsertMessages(ctx, buf); err != nil {
			b.Fatal(err)
		}
	}
	now := time.Now().Unix()
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		if _, err := st.Inbox(ctx, now, 100); err != nil {
			b.Fatal(err)
		}
	}
}

// BenchmarkNamesPassSteadyState is the storage share of one app name pass
// (derive → mirror → rewrite → merge) when nothing is left to fix — the
// shape of every pass a connected account re-runs as live @lid traffic
// re-arms it. Fixture: N messages in 40 groups, 0.3% still carrying an
// unmapped @lid sender, 6,000 PN↔LID mappings with named contacts on the
// PN side only for half of them (already mirrored), 7,000 contacts.
func BenchmarkNamesPassSteadyState(b *testing.B) {
	st := openTestStore(b)
	ctx := context.Background()
	n := benchFixtureSize()
	for g := 0; g < 40; g++ {
		if err := st.EnsureChat(ctx, core.Chat{JID: fmt.Sprintf("12036300%04d@g.us", g), Kind: core.KindGroup}); err != nil {
			b.Fatal(err)
		}
	}
	const mappings = 6000
	lidToPN := make(map[string]string, mappings)
	var contacts []core.Contact
	for i := 0; i < 7000; i++ {
		pn := fmt.Sprintf("62850%08d@s.whatsapp.net", i)
		contacts = append(contacts, core.Contact{JID: pn, PushName: fmt.Sprintf("Sample %d", i), UpdatedAt: 1})
		if i < mappings {
			lid := fmt.Sprintf("%015d@lid", 100000000000000+i)
			lidToPN[lid] = pn
		}
	}
	if _, err := st.UpsertContacts(ctx, contacts); err != nil {
		b.Fatal(err)
	}
	var buf []core.Message
	for i := 0; i < n; i++ {
		sender := fmt.Sprintf("62850%08d@s.whatsapp.net", i%7000)
		if i%333 == 0 { // never-mapped LID senders stay behind
			sender = fmt.Sprintf("%015d@lid", 900000000000000+i%500)
		}
		buf = append(buf, core.Message{
			MessageID: fmt.Sprintf("m%d", i), ChatJID: fmt.Sprintf("12036300%04d@g.us", i%40),
			SenderJID: sender, Timestamp: int64(1_700_000_000 + i), Kind: core.KindText,
			Text: "group chatter", Source: "history", MentionedJIDs: []string{},
		})
		if len(buf) == 500 {
			if _, err := st.InsertMessages(ctx, buf); err != nil {
				b.Fatal(err)
			}
			buf = buf[:0]
		}
	}
	if len(buf) > 0 {
		if _, err := st.InsertMessages(ctx, buf); err != nil {
			b.Fatal(err)
		}
	}
	pass := func() {
		derived := map[string]string{}
		for k, v := range lidToPN {
			derived[k] = v
		}
		if err := st.DeriveSenderMappings(ctx, derived); err != nil {
			b.Fatal(err)
		}
		if _, err := st.MirrorLIDContactNames(ctx, derived); err != nil {
			b.Fatal(err)
		}
		if _, err := st.RewriteSenderJIDs(ctx, derived); err != nil {
			b.Fatal(err)
		}
		if _, err := st.MergeLIDChats(ctx, derived); err != nil {
			b.Fatal(err)
		}
	}
	pass() // first pass mirrors the twins; every later pass is steady state
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		pass()
	}
}
