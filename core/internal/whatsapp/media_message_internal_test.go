package whatsapp

import (
	"testing"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

func TestMediaMessageCarriesReplyAndMentions(t *testing.T) {
	reply := &core.ReplyRef{ID: "Q1", Sender: "254700000002@s.whatsapp.net"}
	for _, kind := range []string{"image", "video", "audio", "document"} {
		msg, inner := mediaMessage(kind, whatsmeow.UploadResponse{URL: "u", FileLength: 3}, "x/y", "f.bin", "", reply, []string{"254700000003@s.whatsapp.net"})
		ci := inner.(interface{ GetContextInfo() *waE2E.ContextInfo }).GetContextInfo()
		if ci.GetStanzaID() != "Q1" || ci.GetParticipant() != reply.Sender {
			t.Errorf("%s: context = %v", kind, ci)
		}
		if m := ci.GetMentionedJID(); len(m) != 1 || m[0] != "254700000003@s.whatsapp.net" {
			t.Errorf("%s: mentions = %v", kind, m)
		}
		inc := rawKindOf(msg) // must be a media payload, not an unknown wrapper
		if inc != "unknown" {
			t.Errorf("%s: wrapped as %q", kind, inc)
		}
	}
}
