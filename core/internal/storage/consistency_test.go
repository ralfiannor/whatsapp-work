package storage_test

import (
	"context"
	"database/sql"
	"fmt"
	"slices"
	"testing"
	"time"

	"github.com/ralfiannor/whatsapp-work/internal/core"
	"github.com/ralfiannor/whatsapp-work/internal/storage"
)

// Derived state (badges, previews, local flags, search index) must agree with
// the message rows after every kind of write.

const (
	cPeer = "254700000002@s.whatsapp.net"
	cMe   = "254700000001@s.whatsapp.net"
	cLID  = "999000111222333@lid"
	cGrp  = "120363000000000001@g.us"
)

func insert(t *testing.T, st *storage.Store, m core.Message) core.Message {
	t.Helper()
	if _, err := st.InsertMessage(context.Background(), &m); err != nil {
		t.Fatal(err)
	}
	return m
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// checkCounters compares the live badges with what the startup recompute
// derives from the rows.
func checkCounters(t *testing.T, st *storage.Store, jid string, unread, mentions int) {
	t.Helper()
	ctx := context.Background()
	live, err := st.GetChat(ctx, jid)
	must(t, err)
	if int(live.UnreadCount) != unread || int(live.MentionedUnread) != mentions {
		t.Errorf("badges = %d unread, %d mentions, want %d and %d",
			live.UnreadCount, live.MentionedUnread, unread, mentions)
	}
	must(t, st.RecomputeUnreadCounters(ctx))
	truth, err := st.GetChat(ctx, jid)
	must(t, err)
	if live.UnreadCount != truth.UnreadCount || live.MentionedUnread != truth.MentionedUnread {
		t.Errorf("badges = %d/%d, recompute says %d/%d",
			live.UnreadCount, live.MentionedUnread, truth.UnreadCount, truth.MentionedUnread)
	}
}

func openRaw(t *testing.T, st *storage.Store) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", st.DSN())
	must(t, err)
	t.Cleanup(func() { db.Close() })
	return db
}

func TestPartialReadKeepsNewerUnread(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cGrp, core.KindGroup, "Team")))
	insert(t, st, msg("a", cGrp, cPeer, false, 1700000100, "one"))
	b := msg("b", cGrp, cPeer, false, 1700000200, "@me two")
	b.HasMention = true
	insert(t, st, b)

	must(t, st.MarkChatRead(ctx, cGrp, 1700000100)) // only "a" was read
	checkCounters(t, st, cGrp, 1, 1)
	must(t, st.MarkChatRead(ctx, cGrp, 1700000200))
	checkCounters(t, st, cGrp, 0, 0)
	must(t, st.MarkChatRead(ctx, cGrp, 1700000100)) // stale receipt
	checkCounters(t, st, cGrp, 0, 0)
}

func TestEditKeepsBadgeAndPreviewInStep(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cGrp, core.KindGroup, "Team")))
	insert(t, st, msg("a", cGrp, cPeer, false, 1700000100, "meet at 5"))

	must(t, st.SetEdited(ctx, cGrp, cPeer, "a", "meet at 6 @me", 1700000110, true, []string{cMe}))
	checkCounters(t, st, cGrp, 1, 1)
	c, err := st.GetChat(ctx, cGrp)
	must(t, err)
	if c.LastPreview != "meet at 6 @me" {
		t.Errorf("preview = %q after editing the latest message", c.LastPreview)
	}

	// An older edit arriving late changes nothing; a newer one can drop the
	// mention again.
	must(t, st.SetEdited(ctx, cGrp, cPeer, "a", "stale", 1700000105, false, nil))
	checkCounters(t, st, cGrp, 1, 1)
	must(t, st.SetEdited(ctx, cGrp, cPeer, "a", "meet at 7", 1700000120, false, nil))
	checkCounters(t, st, cGrp, 1, 0)
}

func TestEditDoesNotRestoreRevokedText(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cPeer, core.KindDirect, "P")))
	m := insert(t, st, msg("a", cPeer, cPeer, false, 1700000100, "secret"))
	must(t, st.SetRevoked(ctx, cPeer, "a", cPeer, 1700000120))
	must(t, st.SetEdited(ctx, cPeer, cPeer, "a", "secret edited", 1700000130, false, nil))
	got, err := st.GetMessage(ctx, m.ID)
	must(t, err)
	hits, err := st.SearchMessages(ctx, "secret", 10)
	must(t, err)
	if got.Text != "" || len(hits) != 0 {
		t.Fatalf("revoked=%v text=%q search hits=%d", got.Revoked, got.Text, len(hits))
	}
}

func TestLateOriginalDoesNotUndoEdit(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cPeer, core.KindDirect, "P")))
	m := insert(t, st, core.Message{MessageID: "a", ChatJID: cPeer, SenderJID: cPeer, Timestamp: 1700000100,
		Kind: core.KindUnsupported, RawKind: core.RawKindPending, Source: "live"})
	must(t, st.SetEdited(ctx, cPeer, cPeer, "a", "meet at 6", 1700000110, false, nil))
	insert(t, st, msg("a", cPeer, cPeer, false, 1700000100, "meet at 5")) // the sender's retry
	got, err := st.GetMessage(ctx, m.ID)
	must(t, err)
	c, err := st.GetChat(ctx, cPeer)
	must(t, err)
	if got.Text != "meet at 6" || got.Kind != core.KindText || c.LastPreview != "meet at 6" {
		t.Fatalf("text = %q kind = %s preview = %q", got.Text, got.Kind, c.LastPreview)
	}
}

func TestGetMessageCarriesReactions(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cGrp, core.KindGroup, "Team")))
	m := insert(t, st, msg("a", cGrp, cMe, true, 1700000100, "hi"))
	must(t, st.UpsertReaction(ctx, m.ID, cPeer, "👍", 1700000300))
	must(t, st.UpsertReaction(ctx, m.ID, cPeer, "🎉", 1700000200)) // older, delivered late
	got, err := st.GetMessage(ctx, m.ID)
	must(t, err)
	if len(got.Reactions) != 1 || got.Reactions[0].Emoji != "👍" {
		t.Fatalf("reactions = %+v", got.Reactions)
	}
}

func TestSenderDedupeKeepsLocalStateAndBadge(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cGrp, core.KindGroup, "Team")))
	lid := insert(t, st, msg("a", cGrp, cLID, false, 1700000100, "hi"))
	must(t, st.SetMessageStarred(ctx, lid.ID, true))
	must(t, st.UpsertReaction(ctx, lid.ID, cMe, "👍", 1700000101))
	pn := insert(t, st, msg("a", cGrp, cPeer, false, 1700000100, "hi"))
	if _, err := st.RewriteSenderJIDs(ctx, map[string]string{cLID: cPeer}); err != nil {
		t.Fatal(err)
	}
	checkCounters(t, st, cGrp, 1, 0)
	ms, err := st.ListMessages(ctx, cGrp, 0, 0, 10)
	must(t, err)
	if len(ms) != 1 || ms[0].ID != pn.ID || !ms[0].Starred || len(ms[0].Reactions) != 1 {
		t.Fatalf("surviving rows = %+v", ms)
	}
}

// The phone's copy of an undecryptable message can arrive under the sender's
// LID: the dedupe must keep that copy, not the placeholder it was meant for.
func TestSenderDedupeKeepsRecoveredContent(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cGrp, core.KindGroup, "Team")))
	insert(t, st, core.Message{MessageID: "a", ChatJID: cGrp, SenderJID: cPeer, Timestamp: 1700000100,
		Kind: core.KindUnsupported, RawKind: core.RawKindPending, Source: "live"})
	insert(t, st, msg("a", cGrp, cLID, false, 1700000100, "recovered"))
	if _, err := st.RewriteSenderJIDs(ctx, map[string]string{cLID: cPeer}); err != nil {
		t.Fatal(err)
	}
	checkCounters(t, st, cGrp, 1, 0)
	ms, err := st.ListMessages(ctx, cGrp, 0, 0, 10)
	must(t, err)
	if len(ms) != 1 || ms[0].Text != "recovered" || ms[0].SenderJID != cPeer {
		t.Fatalf("surviving rows = %+v", ms)
	}
}

func TestChatMergeKeepsLocalState(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cLID, core.KindDirect, "")))
	must(t, st.EnsureChat(ctx, chat(cPeer, core.KindDirect, "P")))
	lid := insert(t, st, msg("a", cLID, cPeer, false, 1700000100, "hi"))
	must(t, st.SetMessageStarred(ctx, lid.ID, true))
	insert(t, st, msg("a", cPeer, cPeer, false, 1700000100, "hi"))
	if _, err := st.MergeLIDChats(ctx, map[string]string{cLID: cPeer}); err != nil {
		t.Fatal(err)
	}
	checkCounters(t, st, cPeer, 1, 0)
	ms, err := st.ListMessages(ctx, cPeer, 0, 0, 10)
	must(t, err)
	if len(ms) != 1 || !ms[0].Starred {
		t.Fatalf("surviving rows = %+v", ms)
	}
}

func TestDerivedMappingDoesNotOverrideKnownOne(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cGrp, core.KindGroup, "Team")))
	insert(t, st, msg("X", cGrp, "254700000003@s.whatsapp.net", false, 1700000100, "one"))
	insert(t, st, msg("X", cGrp, cLID, false, 1700000105, "same stanza id, other sender"))
	into := map[string]string{cLID: cPeer}
	must(t, st.DeriveSenderMappings(ctx, into))
	if into[cLID] != cPeer {
		t.Fatalf("known mapping %s replaced by %s", cPeer, into[cLID])
	}
}

func TestPhoneFallbackIsNeverOurOwnNumber(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cLID, core.KindDirect, "")))
	insert(t, st, msg("a", cLID, cLID, false, 1700000100, "hi"))
	insert(t, st, msg("b", cLID, cMe, true, 1700000101, "hello"))
	got, err := st.DirectChatPhoneFallbacks(ctx)
	must(t, err)
	if pn, ok := got[cLID]; ok {
		t.Fatalf("chat with %s would be titled %s", cLID, pn)
	}
}

func TestChatDoneStampsOnlyWhatItCompletes(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	now := time.Now().Unix()
	must(t, st.EnsureChat(ctx, chat(cPeer, core.KindDirect, "P")))
	for i := range 25 {
		insert(t, st, msg(fmt.Sprintf("old%02d", i), cPeer, cPeer, false, now-60*86400+int64(i), "old"))
	}
	// Completed 30 days ago: outside the 7-day "recently done" window.
	if _, err := openRaw(t, st).Exec(`UPDATE local_message_state SET done = 1, done_at = ?`, now-30*86400); err != nil {
		t.Fatal(err)
	}
	insert(t, st, msg("new", cPeer, cPeer, false, now-10, "please review"))
	must(t, st.SetChatDone(ctx, cPeer, true))
	in, err := st.Inbox(ctx, now, 50)
	must(t, err)
	var ids []string
	for _, it := range in.DoneRecent {
		ids = append(ids, it.MessageID)
	}
	if !slices.Equal(ids, []string{"new"}) {
		t.Fatalf("done_recent = %v, want [new]", ids)
	}
}

func TestReopenedMessageIsNotStillSnoozed(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	now := time.Now().Unix()
	must(t, st.EnsureChat(ctx, chat(cPeer, core.KindDirect, "P")))
	m := insert(t, st, msg("a", cPeer, cPeer, false, now-10, "x"))
	must(t, st.SetMessageSnoozed(ctx, m.ID, now+86400))
	must(t, st.SetMessageDone(ctx, m.ID, true))
	must(t, st.SetMessageDone(ctx, m.ID, false))
	in, err := st.Inbox(ctx, now, 50)
	must(t, err)
	if len(in.Direct) != 1 {
		t.Fatalf("reopened item is not in the inbox: %+v", in.Counts)
	}
	if err := st.SetMessageDone(ctx, 4242, true); err != storage.ErrNotFound {
		t.Fatalf("done on an unknown message: err = %v, want ErrNotFound", err)
	}
}

func TestWipeEmptiesSearchIndex(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cPeer, core.KindDirect, "P")))
	insert(t, st, msg("a", cPeer, cPeer, false, 1700000100, "secret"))
	must(t, st.SetRevoked(ctx, cPeer, "a", cPeer, 1700000120))
	must(t, st.Wipe(ctx))
	var n int
	must(t, openRaw(t, st).QueryRow(`SELECT COUNT(*) FROM messages_fts`).Scan(&n))
	if n != 0 {
		t.Fatalf("messages_fts still holds %d row(s) after Wipe", n)
	}
}

func TestChatNameAdoption(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	name := func(jid string) string {
		c, err := st.GetChat(ctx, jid)
		must(t, err)
		return c.DisplayName
	}
	must(t, st.EnsureChat(ctx, chat(cGrp, core.KindGroup, "Old name")))
	for _, subject := range []string{"Group Marketing", "Ops @ HQ", "+1 Club"} {
		must(t, st.EnsureChat(ctx, chat(cGrp, core.KindGroup, subject)))
		if got := name(cGrp); got != subject {
			t.Errorf("rename to %q ignored, still %q", subject, got)
		}
	}
	must(t, st.EnsureChat(ctx, chat(cGrp, core.KindGroup, core.FallbackChatName(cGrp, core.KindGroup))))
	if got := name(cGrp); got != "+1 Club" {
		t.Errorf("fallback replaced the group subject: %q", got)
	}

	for _, jid := range []string{cLID, cPeer} {
		must(t, st.EnsureChat(ctx, chat(jid, core.KindDirect, "Sample AC Service")))
		must(t, st.EnsureChat(ctx, chat(jid, core.KindDirect, core.FallbackChatName(jid, core.KindDirect))))
		if got := name(jid); got != "Sample AC Service" {
			t.Errorf("fallback replaced the name of %s: %q", jid, got)
		}
	}
}

func TestRedeliveryRefreshesDownloadMaterial(t *testing.T) {
	st, ctx := openTestStore(t), context.Background()
	must(t, st.EnsureChat(ctx, chat(cPeer, core.KindDirect, "P")))
	image := func(proto []byte) core.Message {
		m := msg("a", cPeer, cPeer, false, 1700000100, "")
		m.Kind = core.KindImage
		m.Media = &core.MediaMeta{ID: "aa", Kind: "image", MIME: "image/jpeg", Size: 1, Proto: proto}
		return m
	}
	m := insert(t, st, image([]byte("expired")))
	insert(t, st, image([]byte("fresh")))
	insert(t, st, image(nil))
	got, err := st.GetMedia(ctx, m.ID)
	must(t, err)
	if string(got.Proto) != "fresh" {
		t.Fatalf("proto = %q, want the re-delivered one", got.Proto)
	}
}

// Every login re-delivers the whole history: an unchanged row must cost no
// write, or each login rewrites the full search index.
func TestUnchangedRedeliveryWritesNothing(t *testing.T) {
	st := openTestStore(t)
	ctx := context.Background()
	chat := "254700000001@s.whatsapp.net"
	if err := st.EnsureChat(ctx, core.Chat{JID: chat, Kind: core.KindDirect}); err != nil {
		t.Fatal(err)
	}
	batch := func() []core.Message {
		text := msg("m1", chat, chat, false, 1_700_000_000, "see the invoice")
		text.MentionedJIDs = []string{"254700000002@s.whatsapp.net"}
		photo := msg("m2", chat, chat, false, 1_700_000_001, "")
		photo.Kind = core.KindImage
		photo.Media = &core.MediaMeta{Kind: "image", MIME: "image/jpeg", URL: "u", DirectPath: "/p", Proto: []byte{1}}
		text.Source, photo.Source = "history", "history"
		return []core.Message{text, photo}
	}
	if _, err := st.InsertMessages(ctx, batch()); err != nil {
		t.Fatal(err)
	}
	before, err := st.Writes(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if n, err := st.InsertMessages(ctx, batch()); err != nil || n != 0 {
		t.Fatalf("inserted %d, %v", n, err)
	}
	if after, err := st.Writes(ctx); err != nil || after != before {
		t.Errorf("an unchanged re-delivery wrote %d rows (%v)", after-before, err)
	}

	fresh := batch()
	fresh[1].Media.URL = "u2" // WhatsApp renews media links
	if _, err := st.InsertMessages(ctx, fresh); err != nil {
		t.Fatal(err)
	}
	if after, _ := st.Writes(ctx); after == before {
		t.Error("a renewed media link was dropped")
	}
}

// A login delivers every reaction again: only changes may be written, and one
// person's two identity forms are one reactor.
func TestApplyReactions(t *testing.T) {
	st := openTestStore(t)
	ctx := context.Background()
	const alice, aliceLID = "254700000001@s.whatsapp.net", "999000111222333@lid"
	twin := func(jid string) string {
		if jid == alice {
			return aliceLID
		}
		return ""
	}
	must(t, st.EnsureChat(ctx, core.Chat{JID: alice, Kind: core.KindDirect}))
	m := insert(t, st, core.Message{MessageID: "R1", ChatJID: alice, SenderJID: alice, Text: "hi", Timestamp: 100, Kind: core.KindText})
	must(t, st.UpsertReaction(ctx, m.ID, aliceLID, "👍", 100))

	apply := func(emoji string, ts int64) {
		t.Helper()
		must(t, st.ApplyReactions(ctx, []core.ReactionRef{
			{ChatJID: alice, TargetMessageID: "unknown", ReactorJID: alice, Emoji: "👍", Timestamp: ts},
			{ChatJID: alice, TargetMessageID: "R1", ReactorJID: alice, Emoji: emoji, Timestamp: ts},
		}, twin))
	}
	check := func(want ...core.Reaction) {
		t.Helper()
		got, err := st.GetMessage(ctx, m.ID)
		must(t, err)
		if !slices.Equal(got.Reactions, want) {
			t.Fatalf("reactions = %+v, want %+v", got.Reactions, want)
		}
	}
	apply("🎉", 200)
	check(core.Reaction{ReactorJID: alice, Emoji: "🎉"})
	before, err := st.Writes(ctx)
	must(t, err)
	apply("🎉", 200)
	after, err := st.Writes(ctx)
	must(t, err)
	if n := after - before; n != 0 {
		t.Fatalf("an unchanged reaction wrote %d rows", n)
	}
	apply("👎", 150) // older than what we have
	check(core.Reaction{ReactorJID: alice, Emoji: "🎉"})
	apply("", 150)
	check(core.Reaction{ReactorJID: alice, Emoji: "🎉"})
	apply("", 300)
	check()

	// The newer one can also sit under the other identity form.
	must(t, st.UpsertReaction(ctx, m.ID, aliceLID, "😂", 500))
	apply("👍", 400)
	check(core.Reaction{ReactorJID: aliceLID, Emoji: "😂"})
}

// Items of one chat in the same second: the digest shows the last one.
func TestInboxDigestBreaksTimestampTies(t *testing.T) {
	st := openTestStore(t)
	ctx := context.Background()
	chat := "254700000001@s.whatsapp.net"
	if err := st.EnsureChat(ctx, core.Chat{JID: chat, Kind: core.KindDirect}); err != nil {
		t.Fatal(err)
	}
	for i, ts := range []int64{1_700_000_005, 1_700_000_009, 1_700_000_009, 1_700_000_001} {
		m := msg(fmt.Sprintf("m%d", i), chat, chat, false, ts, fmt.Sprintf("text %d", i))
		m.HasMention = i == 0
		if _, err := st.InsertMessage(ctx, &m); err != nil {
			t.Fatal(err)
		}
	}
	box, err := st.Inbox(ctx, 1_700_000_100, 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(box.Mentions) != 1 || box.Mentions[0].LastText != "text 2" || box.Mentions[0].Count != 4 {
		t.Errorf("inbox = %+v, want one digest of 4 items ending in text 2", box.Mentions)
	}
}
