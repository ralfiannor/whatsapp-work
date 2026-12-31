package storage

import (
	"context"
	"fmt"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

// ApplyChatSettings stores mute/pin state and returns the chats that
// actually changed. The whole synced set is replayed on every connect, so
// unchanged rows are not rewritten; chats we do not know are skipped (the
// set is replayed after history sync creates them).
func (s *Store) ApplyChatSettings(ctx context.Context, settings []core.ChatSettings) ([]string, error) {
	tx, err := s.w.BeginTx(ctx, nil)
	if err != nil {
		return nil, fmt.Errorf("storage: chat settings begin: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	var changed []string
	for _, cs := range settings {
		res, err := tx.ExecContext(ctx, `
			UPDATE chats SET
				is_pinned   = COALESCE(?1, is_pinned),
				muted_until = COALESCE(?2, muted_until),
				updated_at  = ?3
			WHERE jid = ?4 AND (is_pinned   != COALESCE(?1, is_pinned)
			                 OR muted_until != COALESCE(?2, muted_until))`,
			cs.Pinned, cs.MutedUntil, now(), cs.JID)
		if err != nil {
			return nil, fmt.Errorf("storage: chat settings: %w", err)
		}
		if n, _ := res.RowsAffected(); n > 0 {
			changed = append(changed, cs.JID)
		}
	}
	if err := tx.Commit(); err != nil {
		return nil, fmt.Errorf("storage: chat settings commit: %w", err)
	}
	return changed, nil
}

const pinnedChatsQuery = `SELECT ` + chatCols + ` FROM chats
	WHERE is_pinned = 1 AND last_message_ts IS NOT NULL
	ORDER BY last_message_ts DESC, jid DESC`

// PinnedCount counts all pinned chats. PinnedChats leaves out those without a
// message, which the chat list does not show; WhatsApp counts them.
func (s *Store) PinnedCount(ctx context.Context) (n int, err error) {
	if err := s.r.QueryRowContext(ctx, `SELECT COUNT(*) FROM chats WHERE is_pinned = 1`).Scan(&n); err != nil {
		return 0, fmt.Errorf("storage: pinned count: %w", err)
	}
	return n, nil
}

// PinnedChats lists the pinned chats, newest activity first.
func (s *Store) PinnedChats(ctx context.Context) ([]core.Chat, error) {
	rows, err := s.r.QueryContext(ctx, pinnedChatsQuery)
	if err != nil {
		return nil, fmt.Errorf("storage: pinned chats: %w", err)
	}
	defer rows.Close()
	var out []core.Chat
	for rows.Next() {
		c, err := scanChat(rows)
		if err != nil {
			return nil, fmt.Errorf("storage: scan pinned chat: %w", err)
		}
		out = append(out, *c)
	}
	return out, rows.Err()
}
