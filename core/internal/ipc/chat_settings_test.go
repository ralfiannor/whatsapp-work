package ipc_test

import (
	"fmt"
	"net/http"
	"testing"
	"time"
)

func TestChatMuteAndPinRoutes(t *testing.T) {
	e := newEnv(t)
	send := func(jid string) {
		t.Helper()
		if code, body := e.post("/messages", `{"chat_jid":"`+jid+`","text":"hi"}`); code != http.StatusCreated {
			t.Fatalf("send = %d %v", code, body)
		}
	}
	send(alice)
	chat := func() map[string]any {
		t.Helper()
		_, body := e.get("/chats?limit=10")
		for _, c := range body["chats"].([]any) {
			if c := c.(map[string]any); c["jid"] == alice {
				return c
			}
		}
		t.Fatal("chat missing")
		return nil
	}
	expect := func(want int, path, body string) {
		t.Helper()
		if code, resp := e.post(path, body); code != want {
			t.Fatalf("POST %s %s = %d %v, want %d", path, body, code, resp, want)
		}
	}
	mute, pin := "/chats/"+alice+"/mute", "/chats/"+alice+"/pin"

	expect(204, mute, `{"muted":true}`)
	if c := chat(); c["is_muted"] != true || c["muted_until"] == nil {
		t.Fatalf("muted forever: %v", c)
	}
	until := time.Now().Add(8 * time.Hour).Unix()
	expect(204, mute, fmt.Sprintf(`{"muted":true,"until":%d}`, until))
	if c := chat(); int64(c["muted_until"].(float64)) != until {
		t.Fatalf("muted_until = %v, want %d", c["muted_until"], until)
	}
	expect(400, mute, `{"muted":true,"until":1700000000}`)
	expect(400, mute, `{"muted":true,"until":-1}`)
	expect(204, mute, `{"muted":false}`)
	if c := chat(); c["is_muted"] != false || c["muted_until"] != nil {
		t.Fatalf("unmuted: %v", c)
	}
	expect(404, "/chats/254700000099@s.whatsapp.net/mute", `{"muted":true}`)

	expect(204, pin, `{"pinned":true}`)
	if c := chat(); c["is_pinned"] != true {
		t.Fatalf("pinned: %v", c)
	}
	for i := range 3 {
		jid := fmt.Sprintf("25470000020%d@s.whatsapp.net", i)
		send(jid)
		want := 204
		if i == 2 {
			want = http.StatusConflict
		}
		expect(want, "/chats/"+jid+"/pin", `{"pinned":true}`)
	}

	// A one-row page still carries every pinned chat, and its cursor keeps
	// paging the recency order.
	_, body := e.get("/chats?limit=1")
	if n := len(body["chats"].([]any)); n != 4 {
		t.Fatalf("first page = %d chats, want 3 pinned + 1", n)
	}
	if body["next_cursor"] == nil {
		t.Fatal("no cursor")
	}
	_, body = e.get("/chats?limit=1&cursor=" + body["next_cursor"].(string))
	if n := len(body["chats"].([]any)); n != 1 {
		t.Fatalf("second page = %d chats, want 1", n)
	}
}
