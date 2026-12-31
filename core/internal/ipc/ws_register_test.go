package ipc_test

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// hijackHook runs a callback at the moment the WebSocket upgrade takes over
// the connection — before websocket.Accept returns to the handler.
type hijackHook struct {
	http.ResponseWriter
	before func()
}

func (h hijackHook) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	h.before()
	return http.NewResponseController(h.ResponseWriter).Hijack()
}

// The client may start reading as soon as the 101 is out, which is before
// Accept returns. An event emitted in that gap must still reach it: seq is
// per connection, so a loss there leaves no gap for the client to notice.
func TestWebSocketDeliversEventsEmittedDuringUpgrade(t *testing.T) {
	e := newEnv(t)
	api := e.srv.Config.Handler
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		api.ServeHTTP(hijackHook{w, func() {
			if _, err := e.api.SendText(context.Background(), alice, "during upgrade", nil, nil); err != nil {
				t.Errorf("send: %v", err)
			}
			time.Sleep(50 * time.Millisecond) // let the hub broadcast it
		}}, r)
	}))
	t.Cleanup(srv.Close)

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, srv.URL+"/ws", &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}},
	})
	if err != nil {
		t.Fatalf("ws dial: %v", err)
	}
	defer conn.CloseNow()

	_, data, err := conn.Read(ctx)
	if err != nil {
		t.Fatalf("event emitted during the upgrade was lost: %v", err)
	}
	if !strings.Contains(string(data), "during upgrade") {
		t.Fatalf("first frame = %s", data)
	}
}
