package whatsapp_test

import (
	"fmt"
	"testing"

	"go.mau.fi/whatsmeow/proto/waE2E"
	waHistory "go.mau.fi/whatsmeow/proto/waHistorySync"

	"github.com/ralfiannor/whatsapp-work/internal/whatsapp"
)

// BenchmarkConvertHistory converts one sync payload of 500 LID-addressed
// direct chats whose phone numbers only the payload knows, next to a mapping
// table the size of a busy account's.
func BenchmarkConvertHistory(b *testing.B) {
	known := make(map[string]string, 6_000)
	for i := range 6_000 {
		known[fmt.Sprintf("1000%010d@lid", i)] = fmt.Sprintf("2547%08d@s.whatsapp.net", i)
	}
	data := &waHistory.HistorySync{}
	for i := range 500 {
		conv := &waHistory.Conversation{
			ID:    strp(fmt.Sprintf("2000%010d@lid", i)),
			PnJID: strp(fmt.Sprintf("2548%08d@s.whatsapp.net", i)),
		}
		for j := range 10 {
			conv.Messages = append(conv.Messages, &waHistory.HistorySyncMsg{
				Message: webMsg(fmt.Sprintf("h%d-%d", i, j), false, uint64(1_700_000_000+j),
					&waE2E.Message{Conversation: strp("about the meeting")}),
			})
		}
		data.Conversations = append(data.Conversations, conv)
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		whatsapp.ConvertHistory([]string{me}, data, fakeParse, known)
	}
}
