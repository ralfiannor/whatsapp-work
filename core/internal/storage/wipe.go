package storage

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
)

// wipePendingKey marks a wipe that was promised and is not finished.
const wipePendingKey = "wipe_pending"

// SetWipePending records, or withdraws, that the local data must go. Set it
// before the session is removed: a wipe cut short by a quit or a crash is
// then finished at the next start.
func (s *Store) SetWipePending(ctx context.Context, pending bool) error {
	if pending {
		return s.SetSetting(ctx, wipePendingKey, "1")
	}
	if _, err := s.w.ExecContext(ctx, `DELETE FROM app_settings WHERE key = ?`, wipePendingKey); err != nil {
		return fmt.Errorf("storage: clear wipe mark: %w", err)
	}
	return nil
}

// WipePending reports whether SetWipePending or a Wipe was left unfinished.
func (s *Store) WipePending(ctx context.Context) (bool, error) {
	_, err := s.Setting(ctx, wipePendingKey)
	if errors.Is(err, ErrNotFound) {
		return false, nil
	}
	return err == nil, err
}

// Wipe deletes all domain data (logout) and the disk pages that held it.
// DELETE alone only marks pages free: the text of every message stayed
// readable in app.db. Session data lives in a separate DB managed by the
// adapter.
func (s *Store) Wipe(ctx context.Context) (err error) {
	conn, err := s.w.Conn(ctx)
	if err != nil {
		return fmt.Errorf("storage: wipe: %w", err)
	}
	defer conn.Close()
	// With foreign keys on, SQLite deletes row by row (about 4 s per 100,000
	// messages); off, it drops a table's pages at once. Every table goes, so
	// there is no reference left to check.
	// Not cancellable: ended halfway it may be off without the check below.
	if _, err := conn.ExecContext(context.WithoutCancel(ctx), `PRAGMA foreign_keys = OFF`); err != nil {
		return fmt.Errorf("storage: wipe: %w", err)
	}
	defer func() {
		// The pragma is ignored without an error while a cancelled transaction
		// is still rolling back: read it, and drop a connection left unchecked.
		ctx, on := context.WithoutCancel(ctx), 0
		_, _ = conn.ExecContext(ctx, `PRAGMA foreign_keys = ON`)
		if e := conn.QueryRowContext(ctx, `PRAGMA foreign_keys`).Scan(&on); e != nil || on == 0 {
			_ = conn.Raw(func(any) error { return driver.ErrBadConn })
		}
	}()
	if err := wipeTables(ctx, conn); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, `VACUUM`); err != nil {
		return fmt.Errorf("storage: wipe vacuum: %w", err)
	}
	// The old pages are in app.db until the WAL is copied back.
	var busy, walPages, copied int
	if err := conn.QueryRowContext(ctx, `PRAGMA wal_checkpoint(TRUNCATE)`).Scan(&busy, &walPages, &copied); err != nil {
		return fmt.Errorf("storage: wipe checkpoint: %w", err)
	}
	if busy != 0 {
		return errors.New("storage: wipe checkpoint: a reader is still active")
	}
	if _, err := conn.ExecContext(ctx, `DELETE FROM app_settings WHERE key = ?`, wipePendingKey); err != nil {
		return fmt.Errorf("storage: clear wipe mark: %w", err)
	}
	return nil
}

func wipeTables(ctx context.Context, conn *sql.Conn) error {
	tx, err := conn.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("storage: wipe begin: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	exec := func(query string, args ...any) {
		if err == nil {
			if _, e := tx.ExecContext(ctx, query, args...); e != nil {
				err = fmt.Errorf("storage: wipe: %w", e)
			}
		}
	}
	// The search index and its triggers are rebuilt from their own
	// definitions: emptying it through them is the slowest part.
	definitions, err := searchIndexDefinitions(ctx, tx)
	if err != nil {
		return err
	}
	for _, d := range definitions {
		if d.kind == "trigger" {
			exec(`DROP TRIGGER ` + d.name)
		}
	}
	exec(`DROP TABLE messages_fts`)
	for _, table := range []string{
		"reactions", "media", "local_message_state", "messages",
		"group_participants", "chats", "contacts", "accounts", "app_settings",
	} {
		exec(`DELETE FROM ` + table)
	}
	for _, d := range definitions {
		exec(d.sql)
	}
	exec(`INSERT INTO app_settings (key, value) VALUES (?, '1')`, wipePendingKey)
	if err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("storage: wipe commit: %w", err)
	}
	return nil
}

type definition struct{ kind, name, sql string }

// searchIndexDefinitions returns messages_fts, then its triggers.
func searchIndexDefinitions(ctx context.Context, tx *sql.Tx) ([]definition, error) {
	rows, err := tx.QueryContext(ctx, `
		SELECT type, name, sql FROM sqlite_master
		WHERE (type = 'table' AND name = 'messages_fts')
		   OR (type = 'trigger' AND tbl_name = 'messages')
		ORDER BY type = 'trigger', name`)
	if err != nil {
		return nil, fmt.Errorf("storage: wipe definitions: %w", err)
	}
	defer rows.Close()
	var out []definition
	for rows.Next() {
		var d definition
		if err := rows.Scan(&d.kind, &d.name, &d.sql); err != nil {
			return nil, fmt.Errorf("storage: wipe definitions: %w", err)
		}
		out = append(out, d)
	}
	return out, rows.Err()
}
