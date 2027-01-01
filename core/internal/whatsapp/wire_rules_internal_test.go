package whatsapp

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

const (
	fixMe     = "254700000001@s.whatsapp.net"
	fixMember = "254700000009@s.whatsapp.net"
	fixGroup  = "120363000000000001@g.us"
)

func fixInfo(chat, sender, id string, edit types.EditAttribute) types.MessageInfo {
	c, _ := types.ParseJID(chat)
	s, _ := types.ParseJID(sender)
	return types.MessageInfo{
		MessageSource: types.MessageSource{Chat: c, Sender: s, IsGroup: c.Server == types.GroupServer},
		ID:            id, Edit: edit, Timestamp: time.Unix(1700000000, 0),
	}
}

// The text typed with a file has to be on the wire for every kind of file.
func TestDocumentCaptionUsesTheEnvelope(t *testing.T) {
	up := whatsmeow.UploadResponse{URL: "u", FileLength: 3}
	msg, inner := mediaMessage("document", up, "application/pdf", "offer.pdf", "please approve", nil, nil)
	doc := msg.GetDocumentWithCaptionMessage().GetMessage().GetDocumentMessage()
	if doc.GetCaption() != "please approve" || proto.Message(doc) != inner {
		t.Fatalf("captioned document = %v", msg)
	}
	msg, _ = mediaMessage("document", up, "application/pdf", "offer.pdf", "", nil, nil)
	if msg.GetDocumentMessage() == nil || msg.GetDocumentWithCaptionMessage() != nil {
		t.Fatalf("document without a caption = %v", msg)
	}
}

func TestAudioWithTextGoesAsDocument(t *testing.T) {
	for _, tc := range []struct{ mime, caption, want string }{
		{"audio/mpeg", "", "audio"},
		{"audio/mpeg", "please listen", "document"},
		{"image/png", "please look", "image"},
		{"application/pdf", "please read", "document"},
	} {
		if _, kind := mediaTypeFor(tc.mime, tc.caption); kind != tc.want {
			t.Errorf("%s with caption %q = %s, want %s", tc.mime, tc.caption, kind, tc.want)
		}
	}
}

// Only an admin deletes what others wrote, and only the stanza can prove it.
func TestRevokeOfAnotherAuthor(t *testing.T) {
	revoke := func(edit types.EditAttribute, source string) string {
		evt := &events.Message{Info: fixInfo(fixGroup, fixMember, "R1", edit),
			Message: &waE2E.Message{ProtocolMessage: &waE2E.ProtocolMessage{Type: waE2E.ProtocolMessage_REVOKE.Enum(),
				Key: &waCommon.MessageKey{ID: proto.String("MINE1"), Participant: proto.String(fixMe)}}}}
		inc, err := Normalize([]string{fixMe}, evt, source, nil)
		if err != nil || inc.Kind != core.IncomingRevoke {
			t.Fatalf("normalize = %+v, %v", inc, err)
		}
		return inc.Revoke.SenderJID
	}
	if got := revoke(types.EditAttributeSenderRevoke, "live"); got != fixMember {
		t.Errorf("a member deletes a message of %s", got)
	}
	if got := revoke(types.EditAttributeAdminRevoke, "live"); got != fixMe {
		t.Errorf("an admin's delete names %s", got)
	}
	if got := revoke("", "history"); got != fixMe {
		t.Errorf("a delete in the history names %s", got)
	}
}

func TestAddOnsAreNoMessages(t *testing.T) {
	for name, m := range map[string]*waE2E.Message{
		"event answer": {EncEventResponseMessage: &waE2E.EncEventResponseMessage{}},
		"event edit":   {SecretEncryptedMessage: &waE2E.SecretEncryptedMessage{SecretEncType: waE2E.SecretEncryptedMessage_EVENT_EDIT.Enum()}},
		"poll option":  {PollAddOptionMessage: &waE2E.PollAddOptionMessage{}},
		"comment":      {EncCommentMessage: &waE2E.EncCommentMessage{}},
	} {
		inc, err := Normalize(nil, &events.Message{Info: fixInfo(fixGroup, fixMember, "X", ""), Message: m}, "live", nil)
		if err != nil || inc.Kind != core.IncomingIgnore {
			t.Errorf("%s = %v, %v", name, inc.Kind, err)
		}
	}
}

// "-" is what WhatsApp sends for a person without a push name.
func TestDashIsNoPushName(t *testing.T) {
	c := pairedClient(t)
	jid, _ := types.ParseJID(fixMember)
	for _, name := range []string{"-", "Sample Contact"} {
		info := fixInfo(fixMember, fixMember, "A"+name, "")
		info.PushName = name
		c.onEvent(&events.Message{Info: info, Message: &waE2E.Message{Conversation: proto.String("hi")}})
		c.onEvent(&events.PushName{JID: jid, NewPushName: name})
	}
	named := 0
	for len(c.evCh) > 0 {
		if e, ok := (<-c.evCh).(core.EventContacts); ok {
			for _, contact := range e.Contacts {
				if contact.PushName != "Sample Contact" {
					t.Errorf("contact named %q", contact.PushName)
				}
				named++
			}
		}
	}
	if named == 0 {
		t.Error("the real name did not arrive")
	}
}

// A recipient may ask for a message again after we were restarted.
func TestSentMessagesSurviveARestart(t *testing.T) {
	ctx := context.Background()
	c := pairedClient(t)
	to, _ := types.ParseJID(fixMember)
	if err := c.client().DangerousInternals().AddRecentMessage(ctx, to, "M1", &waE2E.Message{Conversation: proto.String("hi")}, nil); err != nil {
		t.Fatal(err)
	}
	c.useDevice(c.device()) // a new whatsmeow client, as after a restart
	receipt := &events.Receipt{MessageSource: types.MessageSource{Chat: to, Sender: to}}
	if m, err := c.client().DangerousInternals().GetMessageForRetry(ctx, receipt, "M1"); err != nil || m.IsEmpty() {
		t.Fatalf("message for the retry = %v, %v", m, err)
	}
}

// History waits for a slow ingest instead of dropping a conversation.
func TestHistoryWaitsForTheQueue(t *testing.T) {
	c := pairedClient(t)
	for range cap(c.evCh) {
		c.evCh <- core.EventSyncProgress{}
	}
	done := make(chan struct{})
	go func() {
		c.emitHistory(core.EventHistoryBatch{})
		close(done)
	}()
	select {
	case <-done:
		t.Fatal("the batch did not wait")
	case <-time.After(50 * time.Millisecond):
	}
	c.Disconnect()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("a shutdown does not end the wait")
	}
}

// The retry store holds the text of sent messages. After a logout it is in
// no file any more, and neither after one that a crash interrupted.
func TestLogoutRemovesSentTextFromDisk(t *testing.T) {
	ctx := context.Background()
	to, _ := types.ParseJID(fixMember)
	onDisk := func(dir string) (n int) {
		for _, name := range []string{"session.db", "session.db-wal"} {
			b, err := os.ReadFile(filepath.Join(dir, name))
			if err != nil && !os.IsNotExist(err) {
				t.Fatal(err)
			}
			n += bytes.Count(b, []byte("confidential"))
		}
		return n
	}
	linked := func(dir string) *Client {
		c := pairedClientIn(t, dir)
		for i := range 20 {
			msg := &waE2E.Message{Conversation: proto.String(fmt.Sprintf("confidential %d", i))}
			if err := c.client().DangerousInternals().AddRecentMessage(ctx, to, fmt.Sprintf("M%d", i), msg, nil); err != nil {
				t.Fatal(err)
			}
		}
		if onDisk(dir) == 0 {
			t.Fatal("the test cannot see the stored text")
		}
		return c
	}

	dir := t.TempDir()
	if err := linked(dir).Logout(ctx); err != nil {
		t.Fatal(err)
	}
	if n := onDisk(dir); n != 0 {
		t.Errorf("after a logout the text is still %d times on the disk", n)
	}

	dir = t.TempDir()
	c := linked(dir)
	if err := c.device().Delete(ctx); err != nil { // and nothing after it
		t.Fatal(err)
	}
	next, err := New(ctx, dir, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { next.sessDB.Close() })
	if n := onDisk(dir); n != 0 {
		t.Errorf("after the next start the text is still %d times on the disk", n)
	}

	dir = t.TempDir()
	c = linked(dir)
	if err := c.device().Delete(ctx); err != nil { // as whatsmeow does when the phone unlinks us
		t.Fatal(err)
	}
	c.forgetDevice()
	c.renewDevice()
	if n := onDisk(dir); n != 0 {
		t.Errorf("when linking again the text is still %d times on the disk", n)
	}
}
