package storage_test

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/ralfiannor/whatsapp-work/internal/core"
	"github.com/ralfiannor/whatsapp-work/internal/storage"
)

// After a logout the text is gone from the disk, not only from the tables,
// and the database works as a new one does.
func TestWipeLeavesNothingBehind(t *testing.T) {
	ctx, dir := context.Background(), t.TempDir()
	st, err := storage.Open(ctx, dir, nil)
	must(t, err)
	t.Cleanup(func() { st.Close() })
	schema := func() (out string) {
		rows, err := openRaw(t, st).Query(`SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name`)
		must(t, err)
		defer rows.Close()
		for rows.Next() {
			var kind, name, sql string
			must(t, rows.Scan(&kind, &name, &sql))
			out += kind + " " + name + ": " + sql + "\n"
		}
		return out
	}
	onDisk := func() (n int) {
		for _, name := range []string{"app.db", "app.db-wal"} {
			b, err := os.ReadFile(filepath.Join(dir, name))
			if err != nil && !os.IsNotExist(err) {
				t.Fatal(err)
			}
			n += bytes.Count(b, []byte("confidential"))
		}
		return n
	}
	must(t, st.EnsureChat(ctx, chat(cPeer, core.KindDirect, "P")))
	for i := range 500 {
		insert(t, st, msg(fmt.Sprintf("m%d", i), cPeer, cPeer, false, 1700000100+int64(i), fmt.Sprintf("confidential %d", i)))
	}
	before := schema()
	if onDisk() == 0 {
		t.Fatal("the test cannot see the stored text")
	}

	must(t, st.SetWipePending(ctx, true))
	must(t, st.Wipe(ctx))

	if n := onDisk(); n != 0 {
		t.Errorf("the text is still %d times on the disk", n)
	}
	if after := schema(); after != before {
		t.Errorf("schema changed from\n%s\nto\n%s", before, after)
	}
	if pending, err := st.WipePending(ctx); pending || err != nil {
		t.Errorf("pending %v, %v", pending, err)
	}
	// Foreign keys are enforced again, and the search index follows along.
	must(t, st.EnsureChat(ctx, chat(cPeer, core.KindDirect, "P")))
	insert(t, st, msg("n1", cPeer, cPeer, false, 1700000900, "fresh start"))
	if hits, err := st.SearchMessages(ctx, "fresh", 10); err != nil || len(hits) != 1 {
		t.Errorf("search after the wipe: %d hits, %v", len(hits), err)
	}
	orphan := msg("n2", "254700000077@s.whatsapp.net", cPeer, false, 1700000901, "no such chat")
	if _, err := st.InsertMessage(ctx, &orphan); err == nil {
		t.Error("a message without a chat was accepted: foreign keys are off")
	}
}
