package ipc_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/ralfiannor/whatsapp-work/internal/app"
	"github.com/ralfiannor/whatsapp-work/internal/core"
	"github.com/ralfiannor/whatsapp-work/internal/events"
	"github.com/ralfiannor/whatsapp-work/internal/ipc"
	"github.com/ralfiannor/whatsapp-work/internal/storage"
)

func TestErrorStatuses(t *testing.T) {
	e := newEnv(t)
	for _, c := range []struct {
		path, body string
		want       int
	}{
		{"/chats/254700000009@s.whatsapp.net/star", `{"starred":true}`, 404},
		{"/chats/254700000009@s.whatsapp.net/work", `{"work":true}`, 404},
		{"/messages/99999/star", `{"starred":true}`, 404},
		{"/messages/99999/done", `{"done":true}`, 404},
		{"/messages/99999/snooze", `{"until":4000000000}`, 404},
		{"/messages", `{"chat_jid":"254700000002@s.whatsapp.net","text":"   "}`, 400},
	} {
		if code, out := e.post(c.path, c.body); code != c.want {
			t.Errorf("POST %s = %d %v, want %d", c.path, code, out["error"], c.want)
		}
	}
	for _, size := range []int{20<<20 + 1, 21<<20 + 1} { // over our limit, over the body reader's
		req, _ := http.NewRequest("POST", e.srv.URL+"/chats/254700000002@s.whatsapp.net/media", bytes.NewReader(make([]byte, size)))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "image/png")
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != http.StatusRequestEntityTooLarge {
			t.Errorf("%d byte upload = %d, want 413", size, res.StatusCode)
		}
	}
}

type slowJSON struct{}

func (slowJSON) MarshalJSON() ([]byte, error) {
	time.Sleep(time.Millisecond)
	return []byte("{}"), nil
}

// Events dropped before they reach the hub must show as a seq jump: that is
// the client's only cue to refetch.
func TestDroppedEventsLeaveSeqGap(t *testing.T) {
	e := newEnv(t)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, e.srv.URL+"/ws", &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}}})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseNow()
	e.disp.Emit(events.Event{Type: "contacts.updated", Data: map[string]any{}})
	read := func() (typ string, seq int64) {
		_, data, err := conn.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		var env struct {
			Type string
			Seq  int64
		}
		if err := json.Unmarshal(data, &env); err != nil {
			t.Fatal(err)
		}
		return env.Type, env.Seq
	}
	if _, seq := read(); seq != 1 {
		t.Fatalf("first seq = %d, want 1", seq)
	}
	const burst = 600
	for range burst { // the hub stalls on marshaling, its subscription overflows
		e.disp.Emit(events.Event{Type: "contacts.updated", Data: slowJSON{}})
	}
	dropped := int64(e.disp.Dropped())
	if dropped == 0 {
		t.Fatal("setup: nothing dropped")
	}
	delivered := burst - dropped
	for range delivered {
		read()
	}
	e.disp.Emit(events.Event{Type: "inbox.changed", Data: map[string]any{}})
	if typ, seq := read(); typ != "inbox.changed" || seq != burst+2 {
		t.Fatalf("%s seq = %d after %d drops, want %d", typ, seq, dropped, burst+2)
	}
}

func TestShutdownRightAfterServe(t *testing.T) { // meaningful with -race
	st, err := storage.Open(context.Background(), t.TempDir(), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	d := events.NewDispatcher()
	s := ipc.New(app.New(nil, st, &fakeWA{evCh: make(chan core.RawEvent, 1)}, d), d, token, "t", nil)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	served := make(chan error, 1)
	go func() { served <- s.Serve(ln) }()
	if err := s.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := <-served; err != nil {
		t.Fatal(err)
	}
}
