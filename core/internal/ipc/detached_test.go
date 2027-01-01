package ipc_test

import (
	"context"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

// Once the request is on its way to WhatsApp, a client that gives up must
// not keep the result from being recorded here.
func TestActionsOutliveTheirClient(t *testing.T) {
	e := newEnv(t)
	code, m := e.post("/messages", `{"chat_jid":"`+alice+`","text":"oops"}`)
	if code != http.StatusCreated {
		t.Fatalf("send: %d", code)
	}
	message := fmt.Sprintf("/messages/%d", int64(m["id"].(float64)))
	for _, tc := range []struct{ path, body string }{
		{message + "/react", `{"emoji":"👍"}`},
		{message + "/delete", ``},
		{"/chats/" + alice + "/mute", `{"until":-1}`},
		{"/chats/" + alice + "/pin", `{"pinned":true}`},
	} {
		t.Run(tc.path[strings.LastIndex(tc.path, "/")+1:], func(t *testing.T) {
			gone := make(chan struct{})
			result := make(chan error, 1)
			e.wa.slow = func(ctx context.Context) error {
				<-gone
				time.Sleep(50 * time.Millisecond) // the server notices the closed connection
				result <- ctx.Err()
				return ctx.Err()
			}
			ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
			defer cancel()
			req, err := http.NewRequestWithContext(ctx, http.MethodPost, e.srv.URL+tc.path, strings.NewReader(tc.body))
			if err != nil {
				t.Fatal(err)
			}
			req.Header.Set("Authorization", "Bearer "+token)
			if res, err := http.DefaultClient.Do(req); err == nil {
				res.Body.Close()
				t.Fatalf("the call did not wait for WhatsApp: %s", res.Status)
			}
			close(gone)
			select {
			case err := <-result:
				if err != nil {
					t.Fatalf("the call was cut off with its client: %v", err)
				}
			case <-time.After(2 * time.Second):
				t.Fatal("WhatsApp was never asked")
			}
		})
	}
}
