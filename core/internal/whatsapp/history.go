package whatsapp

import (
	"maps"
	"strings"

	"go.mau.fi/whatsmeow/proto/waHistorySync"
	waWeb "go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

// webMessageParser is the whatsmeow call ConvertHistory needs; injected so
// the conversion is unit-testable without a live client.
type webMessageParser func(chat types.JID, web *waWeb.WebMessageInfo) (*events.Message, error)

// ConvertHistory turns a HistorySync payload into ordered core events:
// one EventHistoryBatch per conversation, then one EventContacts for the
// pushnames. Pushnames come from the payload's top-level list AND from the
// per-message envelopes (the top-level list only covers recent/direct
// chats — big-group senders would otherwise stay masked). Unparsable
// conversations/messages are skipped silently — history sync must never
// abort on partial data (R3, R11).
func ConvertHistory(myJIDs []string, data *waHistorySync.HistorySync, parse webMessageParser, lidToPN map[string]string) []core.RawEvent {
	if data == nil {
		return nil
	}
	var out []core.RawEvent
	extended := false // lidToPN is ours to write: a copy with the payload's own pairs
	pushByJID := map[string]string{}
	myJIDs = withOwnLIDs(myJIDs, lidToPN) // once per payload, not per message
	own := make(map[string]bool, len(myJIDs))
	for _, j := range myJIDs {
		own[j] = true
	}
	for _, conv := range data.GetConversations() {
		chatJID, err := types.ParseJID(conv.GetID())
		if err != nil || chatJID.IsEmpty() {
			continue
		}
		switch chatJID.Server {
		case types.DefaultUserServer, types.HiddenUserServer, types.GroupServer:
		default:
			continue
		}
		kind := core.KindDirect
		if chatJID.Server == types.GroupServer {
			kind = core.KindGroup
		}

		// The batch must name the same chat Normalize files its messages
		// under: the peer's phone JID when it is known.
		chatKey := chatJID.ToNonAD().String()
		if chatJID.Server == types.HiddenUserServer {
			if pn, err := types.ParseJID(conv.GetPnJID()); lidToPN[chatKey] == "" && err == nil &&
				pn.Server == types.DefaultUserServer && pn.User != "" {
				if !extended {
					// Readers share the caller's map. One copy per payload:
					// it holds thousands of pairs.
					lidToPN = maps.Clone(lidToPN)
					if lidToPN == nil {
						lidToPN = map[string]string{}
					}
					extended = true
				}
				lidToPN[chatKey] = pn.ToNonAD().String()
				if own[lidToPN[chatKey]] && !own[chatKey] { // the chat with ourselves
					myJIDs = append(myJIDs, chatKey)
					own[chatKey] = true
				}
			}
			if pn := lidToPN[chatKey]; pn != "" {
				chatKey = pn
			}
		}

		batch := core.EventHistoryBatch{Chat: core.Chat{
			JID:  chatKey,
			Kind: kind,
			// Synced history counts as read (docs/schema.md): the read
			// position starts at the newest synced timestamp.
			LastReadTS: int64(conv.GetLastMsgTimestamp()),
		}}
		if name := conv.GetName(); name != "" {
			batch.Chat.DisplayName = name
		}
		for _, hm := range conv.GetMessages() {
			web := hm.GetMessage()
			if web == nil {
				continue
			}
			msgEvt, err := parse(chatJID, web)
			if err != nil || msgEvt == nil {
				continue
			}
			inc, err := normalize(myJIDs, msgEvt, "history", lidToPN)
			if err != nil || inc.Kind == core.IncomingIgnore {
				continue
			}
			batch.Items = append(batch.Items, inc)
			batch.Items = append(batch.Items, historyReactions(web, inc, chatKey, myJIDs, lidToPN)...)
			if pn := pushName(msgEvt.Info.PushName); pn != "" && !inc.Message.FromMe && !own[inc.Message.SenderJID] {
				pushByJID[inc.Message.SenderJID] = pn
			}
		}
		out = append(out, batch)
	}

	// The top-level list is the server's curated view; it wins on conflict
	// with per-message snapshots.
	for _, p := range data.GetPushnames() {
		if pushName(p.GetPushname()) == "" {
			continue
		}
		if jid, err := types.ParseJID(p.GetID()); err == nil && !jid.IsEmpty() {
			pushByJID[jid.String()] = p.GetPushname()
		}
	}
	var contacts []core.Contact
	for jid, pn := range pushByJID {
		contacts = append(contacts, core.Contact{JID: jid, PushName: pn})
	}
	if len(contacts) > 0 {
		out = append(out, core.EventContacts{Contacts: contacts})
	}
	return out
}

// historyReactions reads the reactions a history record carries along with its
// message; live ones arrive as messages of their own. A reaction's key names
// its author the way any message key does.
func historyReactions(web *waWeb.WebMessageInfo, target core.Incoming, chatJID string, myJIDs []string, lidToPN map[string]string) []core.Incoming {
	if target.Kind != core.IncomingNew {
		return nil
	}
	var out []core.Incoming
	for _, r := range web.GetReactions() {
		reactor := chatJID
		if key := r.GetKey(); key.GetFromMe() {
			reactor = firstOwnPN(myJIDs)
		} else if p, err := types.ParseJID(key.GetParticipant()); err == nil && !p.IsEmpty() {
			reactor = p.ToNonAD().String()
		} else if strings.HasSuffix(chatJID, "@g.us") {
			continue // no author named: only a direct chat has an obvious one
		}
		if pn := lidToPN[reactor]; pn != "" {
			reactor = pn
		}
		if reactor == "" {
			continue
		}
		out = append(out, core.Incoming{Kind: core.IncomingReaction, Reaction: core.ReactionRef{
			ChatJID:         target.Message.ChatJID,
			TargetMessageID: target.Message.MessageID,
			ReactorJID:      reactor,
			Emoji:           r.GetText(),
			Timestamp:       r.GetSenderTimestampMS() / 1000,
		}})
	}
	return out
}

// GroupInfoToChat maps a group-metadata event into a chat upsert when it
// carries a name change; nil when there is nothing name-worthy.
func GroupInfoToChat(evt *events.GroupInfo) *core.Chat {
	if evt == nil || evt.Name == nil || evt.Name.Name == "" {
		return nil
	}
	return &core.Chat{
		JID:         evt.JID.String(),
		Kind:        core.KindGroup,
		DisplayName: evt.Name.Name,
	}
}
