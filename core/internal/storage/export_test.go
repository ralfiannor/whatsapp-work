package storage

import "context"

// Query texts for plan assertions.
const (
	PinnedChatsQuery = pinnedChatsQuery
	InboxQuery       = inboxQuery
	SnoozedQuery     = snoozedQuery
)

// Writes counts the rows written so far on the writer connection, search
// index and trigger writes included.
func (s *Store) Writes(ctx context.Context) (n int64, err error) {
	err = s.w.QueryRowContext(ctx, `SELECT total_changes()`).Scan(&n)
	return n, err
}
