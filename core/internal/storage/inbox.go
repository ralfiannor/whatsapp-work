package storage

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

// SetMessageDone marks a message done (or re-opens it) — purely local state;
// the WhatsApp message itself is never touched. done_at records when, so the
// inbox's recently-done section orders by completion, and clears on reopen.
func (s *Store) SetMessageDone(ctx context.Context, rowID int64, done bool) error {
	var doneAt *int64
	if done {
		ts := now()
		doneAt = &ts
	}
	return s.upsertLocalState(ctx, rowID, func(set *localStateSet) {
		set.done, set.doneSet = &done, true
		set.doneAt, set.doneAtSet = doneAt, true
		// Done settles a snooze: a leftover deadline would keep a reopened
		// item hidden.
		var none int64
		set.snoozed, set.snoozedSet = &none, true
	})
}

// NextSnoozeExpiry is the earliest snooze deadline after nowTS across
// pending items and conversations (0 when none). Expiry is a query-time
// rule — nothing is written when a snooze lapses — so this is the moment
// the inbox changes on its own. Reads the pending partial index (pending
// rows only) and the small chats table.
func (s *Store) NextSnoozeExpiry(ctx context.Context, nowTS int64) (int64, error) {
	var next sql.NullInt64
	if err := s.r.QueryRowContext(ctx, `
		SELECT MIN(t) FROM (
			SELECT MIN(snoozed_until) AS t FROM local_message_state
			WHERE done = 0 AND snoozed_until > ?
			UNION ALL
			SELECT MIN(snoozed_until) FROM chats WHERE snoozed_until > ?)`,
		nowTS, nowTS).Scan(&next); err != nil {
		return 0, fmt.Errorf("storage: next snooze expiry: %w", err)
	}
	return next.Int64, nil
}

// SetMessageSnoozed hides a message from the inbox until untilTS (0 = clear).
func (s *Store) SetMessageSnoozed(ctx context.Context, rowID int64, untilTS int64) error {
	return s.upsertLocalState(ctx, rowID, func(set *localStateSet) { set.snoozed, set.snoozedSet = &untilTS, true })
}

// SetMessageStarred stars a message locally.
func (s *Store) SetMessageStarred(ctx context.Context, rowID int64, starred bool) error {
	return s.upsertLocalState(ctx, rowID, func(set *localStateSet) { set.starred, set.starredSet = &starred, true })
}

// SetChatStarred toggles a chat's starred-work-contact flag.
func (s *Store) SetChatStarred(ctx context.Context, jid string, starred bool) error {
	res, err := s.w.ExecContext(ctx, `UPDATE chats SET is_starred = ?, updated_at = ? WHERE jid = ?`,
		starred, now(), jid)
	if err != nil {
		return fmt.Errorf("storage: chat star: %w", err)
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	return nil
}

// SetChatWork marks a group as a work group (v0.2 focus classification).
//
// The flag moves the chat's traffic in or out of the inbox, so the pending
// set follows it: marking pulls in the recent unread backlog (live, last 7
// days, past the read position — the v13 rule), unmarking drops the items
// that only the flag made eligible. Rows carrying user state (starred,
// done) are kept either way.
func (s *Store) SetChatWork(ctx context.Context, jid string, work bool) error {
	tx, err := s.w.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("storage: chat work begin: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	res, err := tx.ExecContext(ctx, `UPDATE chats SET is_work = ?, updated_at = ? WHERE jid = ?`,
		work, now(), jid)
	if err != nil {
		return fmt.Errorf("storage: chat work: %w", err)
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	if work {
		_, err = tx.ExecContext(ctx, `
			INSERT INTO local_message_state (message_id, done, snoozed_until, starred, priority)
			SELECT m.id, 0, NULL, 0, 0
			FROM messages m JOIN chats c ON c.jid = m.chat_jid
			WHERE m.chat_jid = ? AND m.source = 'live' AND m.from_me = 0
			  AND m.revoked = 0 AND m.kind != 'system'
			  AND m.timestamp > c.last_read_ts AND m.timestamp > ?
			ON CONFLICT (message_id) DO NOTHING`, jid, now()-7*24*3600)
	} else {
		_, err = tx.ExecContext(ctx, `
			DELETE FROM local_message_state
			WHERE done = 0 AND starred = 0 AND message_id IN (
				SELECT m.id FROM messages m JOIN chats c ON c.jid = m.chat_jid
				WHERE m.chat_jid = ? AND NOT `+inboxEligible+`)`, jid)
	}
	if err != nil {
		return fmt.Errorf("storage: chat work pending: %w", err)
	}
	return tx.Commit()
}

type localStateSet struct {
	done        *bool
	doneSet     bool
	snoozed     *int64
	snoozedSet  bool
	starred     *bool
	starredSet  bool
	doneAt      *int64
	doneAtSet   bool
}

func (s *Store) upsertLocalState(ctx context.Context, rowID int64, patch func(*localStateSet)) error {
	var set localStateSet
	patch(&set)

	tx, err := s.w.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("storage: local state begin: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	// Read-merge-write: partial updates must not clobber other columns.
	done, snoozed, starred := false, int64(0), false
	var doneAt sql.NullInt64
	err = tx.QueryRowContext(ctx,
		`SELECT done, COALESCE(snoozed_until,0), starred, done_at FROM local_message_state WHERE message_id = ?`,
		rowID).Scan(&done, &snoozed, &starred, &doneAt)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return fmt.Errorf("storage: local state read: %w", err)
	}
	if set.doneSet {
		done = *set.done
	}
	if set.snoozedSet {
		snoozed = *set.snoozed
	}
	if set.starredSet {
		starred = *set.starred
	}
	if set.doneAtSet {
		doneAt.Valid, doneAt.Int64 = set.doneAt != nil, 0
		if set.doneAt != nil {
			doneAt.Int64 = *set.doneAt
		}
	}

	res, err := tx.ExecContext(ctx, `
		INSERT INTO local_message_state (message_id, done, snoozed_until, starred, priority, done_at)
		SELECT id, ?, ?, ?, 0, ? FROM messages WHERE id = ?
		ON CONFLICT (message_id) DO UPDATE SET
			done = excluded.done,
			snoozed_until = excluded.snoozed_until,
			starred = excluded.starred,
			done_at = excluded.done_at`,
		done, nullableInt(snoozed), starred, nullableNullInt(doneAt), rowID)
	if err != nil {
		return fmt.Errorf("storage: local state write: %w", err)
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	return tx.Commit()
}

func nullableNullInt(v sql.NullInt64) any {
	if !v.Valid {
		return nil
	}
	return v.Int64
}

func nullableInt(v int64) any {
	if v == 0 {
		return nil
	}
	return v
}

// inboxEligible is the inbox entry rule over `messages m JOIN chats c`: a
// mention, a direct chat, or a work-marked group. Only eligible live
// incoming rows get a pending local-state row (openInboxItemTx) — chatter in
// unmarked groups never becomes work, and holding it pending made the
// inbox query scale with every group's traffic.
const inboxEligible = `(m.has_mention = 1 OR c.kind != 'group' OR c.is_work = 1)`

// openInboxItemTx gives a live incoming message its pending local-state row
// when it is an inbox item. Idempotent: an existing row (done, snoozed,
// starred) keeps its state.
func openInboxItemTx(ctx context.Context, tx querier, rowID int64) error {
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO local_message_state (message_id, done, snoozed_until, starred, priority)
		SELECT m.id, 0, NULL, 0, 0
		FROM messages m JOIN chats c ON c.jid = m.chat_jid
		WHERE m.id = ? AND m.source = 'live' AND m.from_me = 0 AND `+inboxEligible+`
		ON CONFLICT (message_id) DO NOTHING`, rowID); err != nil {
		return fmt.Errorf("storage: inbox state row: %w", err)
	}
	return nil
}

// inboxQuery reads one conversation row per chat: group the pending items
// first, then read the names and the text of the newest item only. Window
// functions carried every pending row's text through two sorts for the same
// result.
//
// The key orders by (timestamp, id). It is the query's single MAX, so
// SQLite takes the bare m.id from the row that holds it.
//
// Driven from the PENDING local-state rows (CROSS JOIN so the planner
// cannot reorder it back to a full messages scan — done lives in
// another table, so no messages index can filter it). Cost scales with
// pending items, not total history: the old shape scanned every
// message row (~230 ms at 256k) on every /inbox refetch.
const inboxQuery = `
	WITH pending AS MATERIALIZED (
		SELECT m.id AS newest, COUNT(*) AS cnt, SUM(m.has_mention) AS mentions,
		       MAX(m.timestamp * 1073741824 + m.id) AS newest_key
		FROM local_message_state ls
		CROSS JOIN messages m ON m.id = ls.message_id
		JOIN chats c ON c.jid = m.chat_jid
		WHERE ls.done = 0
		  AND (ls.snoozed_until IS NULL OR ls.snoozed_until <= ?)
		  AND (c.snoozed_until IS NULL OR c.snoozed_until <= ?)
		  AND m.from_me = 0
		  AND m.source = 'live'
		  AND m.revoked = 0
		  AND m.kind != 'system'
		  AND `+inboxEligible+`
		GROUP BY m.chat_jid
		ORDER BY newest_key DESC
		LIMIT ?
	)
	SELECT m.chat_jid, c.display_name, c.kind, c.is_work, c.is_starred,
	       m.id, m.message_id, m.sender_jid, m.timestamp, m.kind, m.text,
	       p.cnt, p.mentions
	FROM pending p
	CROSS JOIN messages m ON m.id = p.newest
	JOIN chats c ON c.jid = m.chat_jid
	ORDER BY p.newest_key DESC`

// snoozedQuery is inboxQuery's complement: the conversations whose pending
// items a snooze hides, on the chat or on the message, whichever ends later.
const snoozedQuery = `
	SELECT m.chat_jid, c.display_name, c.kind, COUNT(*),
	       MIN(MAX(COALESCE(ls.snoozed_until, 0), COALESCE(c.snoozed_until, 0))) AS wakes
	FROM local_message_state ls
	CROSS JOIN messages m ON m.id = ls.message_id
	JOIN chats c ON c.jid = m.chat_jid
	WHERE ls.done = 0
	  AND (ls.snoozed_until > ? OR c.snoozed_until > ?)
	  AND m.from_me = 0
	  AND m.source = 'live'
	  AND m.revoked = 0
	  AND m.kind != 'system'
	  AND `+inboxEligible+`
	GROUP BY m.chat_jid
	ORDER BY wakes, m.chat_jid
	LIMIT ?`

// fillSnoozed lists the conversations a snooze hides. Without a running
// snooze — the usual case — it costs only the deadline lookup.
func (s *Store) fillSnoozed(ctx context.Context, out *core.Inbox, nowTS int64, limit int) error {
	if next, err := s.NextSnoozeExpiry(ctx, nowTS); err != nil || next == 0 {
		return err
	}
	rows, err := s.r.QueryContext(ctx, snoozedQuery, nowTS, nowTS, limit)
	if err != nil {
		return fmt.Errorf("storage: inbox snoozed: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var c core.SnoozedConversation
		if err := rows.Scan(&c.ChatJID, &c.ChatName, &c.Kind, &c.Count, &c.Until); err != nil {
			return err
		}
		out.Snoozed = append(out.Snoozed, c)
	}
	return rows.Err()
}

// Inbox returns the actionable work inbox at instant nowTS as CONVERSATIONS:
// for each chat with pending items (live, incoming, not done, snooze lapsed
// — and the chat itself not snoozed), one digest row with the newest item,
// the pending count and whether anything mentions me. Busy groups are one
// row to Done, not fifty.
//
// Read state is deliberately NOT an exit: an item leaves only via Done or a
// not-yet-due Snooze (docs/feature-audit-2026-08-30.md §P0-1). Entry is
// restricted to source='live' so the initial history sync (whose read
// position starts at the newest synced timestamp) cannot flood the queue; a
// one-time migration marked pre-existing rows done as the baseline, and v13
// reopened the recent-unread backlog.
func (s *Store) Inbox(ctx context.Context, nowTS int64, limit int) (*core.Inbox, error) {
	if limit < 1 || limit > 200 {
		limit = 50
	}
	// Non-nil slices so JSON carries [] (not null): a null array fails
	// Codable decoding of non-optional arrays on the client.
	out := &core.Inbox{
		Mentions:     []core.InboxConversation{},
		Direct:       []core.InboxConversation{},
		WorkGroups:   []core.InboxConversation{},
		StarredChats: []core.Chat{},
		DoneRecent:   []core.InboxItem{},
		Snoozed:      []core.SnoozedConversation{},
	}

	rows, err := s.r.QueryContext(ctx, inboxQuery, nowTS, nowTS, limit)
	if err != nil {
		return nil, fmt.Errorf("storage: inbox: %w", err)
	}
	defer rows.Close()

	for rows.Next() {
		var conv core.InboxConversation
		var kind, msgKind string
		var work, star, mentions int
		if err := rows.Scan(&conv.ChatJID, &conv.ChatName, &kind, &work, &star,
			&conv.LastRowID, &conv.LastMessageID, &conv.LastSenderJID,
			&conv.LastTimestamp, &msgKind, &conv.LastText,
			&conv.Count, &mentions); err != nil {
			return nil, err
		}
		conv.Kind = kind
		conv.IsWork = work != 0
		conv.IsStarred = star != 0
		conv.LastKind = msgKind
		conv.HasMention = mentions != 0
		switch {
		case conv.HasMention:
			out.Mentions = append(out.Mentions, conv)
		case kind == "group" && conv.IsWork:
			out.WorkGroups = append(out.WorkGroups, conv)
		case kind != "group":
			out.Direct = append(out.Direct, conv)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}

	out.Counts.Mentions = len(out.Mentions)
	out.Counts.Direct = len(out.Direct)
	out.Counts.Work = len(out.WorkGroups)
	out.Counts.Total = out.Counts.Mentions + out.Counts.Direct + out.Counts.Work

	// Starred chats that still have unread traffic.
	sc, err := s.r.QueryContext(ctx, `
		SELECT `+chatCols+` FROM chats
		WHERE is_starred = 1 AND unread_count > 0
		ORDER BY last_message_ts DESC LIMIT ?`, limit)
	if err != nil {
		return nil, fmt.Errorf("storage: inbox starred: %w", err)
	}
	defer sc.Close()
	for sc.Next() {
		c, err := scanChat(sc)
		if err != nil {
			return nil, err
		}
		out.StarredChats = append(out.StarredChats, *c)
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if err := s.fillSnoozed(ctx, out, nowTS, limit); err != nil {
		return nil, err
	}
	return out, s.fillDoneRecent(ctx, out, nowTS)
}

// fillDoneRecent loads the recently-completed audit section (message rows —
// newest completion first). Capped small: an audit trail with a Reopen
// button, not a second work queue.
func (s *Store) fillDoneRecent(ctx context.Context, out *core.Inbox, nowTS int64) error {
	dn, err := s.r.QueryContext(ctx, `
		SELECT m.id, m.message_id, m.chat_jid, c.display_name, m.sender_jid,
		       m.timestamp, m.kind, m.text, m.has_mention,
		       COALESCE(ls.starred, 0)
		FROM messages m
		JOIN chats c ON c.jid = m.chat_jid
		JOIN local_message_state ls ON ls.message_id = m.id
		WHERE ls.done = 1 AND ls.done_at IS NOT NULL AND ls.done_at > ?
		  AND m.from_me = 0 AND m.source = 'live' AND m.revoked = 0 AND m.kind != 'system'
		ORDER BY ls.done_at DESC
		LIMIT ?`, nowTS-7*24*3600, doneRecentLimit)
	if err != nil {
		return fmt.Errorf("storage: inbox done recent: %w", err)
	}
	defer dn.Close()
	for dn.Next() {
		var it core.InboxItem
		var kind string
		var starred int
		if err := dn.Scan(&it.RowID, &it.MessageID, &it.ChatJID, &it.ChatName,
			&it.SenderJID, &it.Timestamp, &kind, &it.Text, &it.HasMention, &starred); err != nil {
			return err
		}
		it.Kind = kind
		it.Starred = starred != 0
		out.DoneRecent = append(out.DoneRecent, it)
	}
	return dn.Err()
}

// doneRecentLimit bounds the recently-done section independently of the
// caller's limit — it must not crowd out actionable rows on small requests.
const doneRecentLimit = 20

// SetChatDone completes (or reopens) EVERY pending inbox item of a
// conversation in one write — the bulk action behind a conversation-level
// Done. Only messages that have a state row are touched: a work group holds
// old messages that never were in the inbox, and a Done that stamped those
// would let Undo put hundreds of them there. done stamps done_at so the
// audit section can order by completion.
func (s *Store) SetChatDone(ctx context.Context, jid string, done bool) error {
	tx, err := s.w.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("storage: chat done begin: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	// Chats carry a snooze deadline that hides the conversation wholesale;
	// an explicit Done (or Reopen) clears it — mixing the two states would
	// make a reopened conversation invisible until the old deadline passed.
	// The unconditional snooze clear doubles as the existence check: the
	// sibling mutations 404 on an unknown jid, and a silent 204 here made
	// "Done" appear to work while nothing changed.
	res, err := tx.ExecContext(ctx,
		`UPDATE chats SET snoozed_until = NULL, updated_at = ? WHERE jid = ?`, now(), jid)
	if err != nil {
		return fmt.Errorf("storage: chat done clear snooze: %w", err)
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}

	var doneAt any
	if done {
		doneAt = now()
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO local_message_state (message_id, done, done_at, snoozed_until, starred, priority)
		SELECT m.id, ?, ?, NULL, ls.starred, 0
		FROM messages m
		JOIN chats c ON c.jid = m.chat_jid
		JOIN local_message_state ls ON ls.message_id = m.id
		WHERE m.chat_jid = ? AND m.from_me = 0 AND m.source = 'live'
		  AND m.revoked = 0 AND m.kind != 'system' AND `+inboxEligible+`
		  AND ls.done != ?
		ON CONFLICT (message_id) DO UPDATE SET
			done = excluded.done,
			done_at = excluded.done_at,
			-- A done row is hidden anyway. Keeping its own snooze lets Undo
			-- (ReopenChatSince) bring back exactly what was there.
			snoozed_until = CASE WHEN excluded.done THEN snoozed_until END`,
		done, doneAt, jid, done); err != nil {
		return fmt.Errorf("storage: chat done: %w", err)
	}
	return tx.Commit()
}

// ReopenChatSince undoes a conversation-level Done: it reopens only the items
// completed at or after sinceTS. SetChatDone(false) would also bring back
// everything that was done in this chat before.
func (s *Store) ReopenChatSince(ctx context.Context, jid string, sinceTS int64) error {
	var known int
	if err := s.r.QueryRowContext(ctx, `SELECT COUNT(*) FROM chats WHERE jid = ?`, jid).Scan(&known); err != nil {
		return fmt.Errorf("storage: reopen chat: %w", err)
	}
	if known == 0 {
		return ErrNotFound
	}
	if _, err := s.w.ExecContext(ctx, `
		UPDATE local_message_state SET done = 0, done_at = NULL
		WHERE done = 1 AND done_at >= ?
		  AND (SELECT chat_jid FROM messages WHERE id = local_message_state.message_id) = ?`,
		sinceTS, jid); err != nil {
		return fmt.Errorf("storage: reopen chat: %w", err)
	}
	return nil
}

// SetChatSnooze defers a whole conversation until untilTS (0 clears it). The
// deadline lives on the chat row so messages arriving AFTER the snooze are
// held too — per-message snooze could not do that.
func (s *Store) SetChatSnooze(ctx context.Context, jid string, untilTS int64) error {
	return setChatSnooze(ctx, s.w, jid, untilTS)
}

func setChatSnooze(ctx context.Context, db interface {
	ExecContext(context.Context, string, ...any) (sql.Result, error)
}, jid string, untilTS int64) error {
	res, err := db.ExecContext(ctx,
		`UPDATE chats SET snoozed_until = ?, updated_at = ? WHERE jid = ?`,
		nullableInt(untilTS), now(), jid)
	if err != nil {
		return fmt.Errorf("storage: chat snooze: %w", err)
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	return nil
}

// WakeChat ends every snooze of a conversation: the chat's own and those of
// its single messages.
func (s *Store) WakeChat(ctx context.Context, jid string) error {
	tx, err := s.w.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("storage: wake chat begin: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	if err := setChatSnooze(ctx, tx, jid, 0); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE local_message_state SET snoozed_until = NULL
		WHERE done = 0 AND snoozed_until IS NOT NULL
		  AND (SELECT chat_jid FROM messages WHERE id = local_message_state.message_id) = ?`,
		jid); err != nil {
		return fmt.Errorf("storage: wake chat messages: %w", err)
	}
	return tx.Commit()
}

// attachReactions loads reactions for a page of messages in one query.
// It is an enrichment whose failure must not eat the page: log and serve
// the rows without reactions (the reactions table stays authoritative).
func (s *Store) attachReactions(ctx context.Context, msgs []core.Message) {
	if len(msgs) == 0 {
		return
	}
	ids := make([]string, 0, len(msgs))
	for i := range msgs {
		ids = append(ids, fmt.Sprintf("%d", msgs[i].ID))
	}
	q := `SELECT message_id, reactor_jid, emoji FROM reactions
	      WHERE message_id IN (` + strings.Join(ids, ",") + `) ORDER BY timestamp ASC`
	rows, err := s.r.QueryContext(ctx, q)
	if err != nil {
		s.log.Warn("storage: attach reactions", "err", err)
		return
	}
	defer rows.Close()
	byRow := map[int64][]core.Reaction{}
	for rows.Next() {
		var rowID int64
		var r core.Reaction
		if err := rows.Scan(&rowID, &r.ReactorJID, &r.Emoji); err != nil {
			s.log.Warn("storage: attach reactions scan", "err", err)
			return
		}
		byRow[rowID] = append(byRow[rowID], r)
	}
	if err := rows.Err(); err != nil {
		s.log.Warn("storage: attach reactions rows", "err", err)
		return
	}
	for i := range msgs {
		msgs[i].Reactions = byRow[msgs[i].ID]
	}
}
