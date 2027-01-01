package whatsapp

import (
	"encoding/hex"
	"fmt"
	"strings"

	"google.golang.org/protobuf/proto"

	waCommon "go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

// Normalize converts one whatsmeow Message event into a domain Incoming.
// myJIDs holds the account's own JIDs (primary + LID twin) and drives mention
// detection. source is "live" or "history". Unknown content types degrade to
// kind=unsupported, never error — ingest must survive anything the protocol
// sends (docs/architecture.md R11).
func Normalize(myJIDs []string, evt *events.Message, source string, lidToPN map[string]string) (core.Incoming, error) {
	return normalize(withOwnLIDs(myJIDs, lidToPN), evt, source, lidToPN)
}

// normalize is Normalize for a caller that already added the own LIDs.
func normalize(myJIDs []string, evt *events.Message, source string, lidToPN map[string]string) (core.Incoming, error) {
	ignore := core.Incoming{Kind: core.IncomingIgnore}
	if evt == nil || evt.Message == nil || evt.Info.ID == "" {
		return ignore, nil
	}
	m, ok := envelope(&evt.Info, source, lidToPN)
	if !ok {
		return ignore, nil
	}
	msg := evt.Message

	// Control-plane messages first.
	if pm := msg.GetProtocolMessage(); pm != nil {
		target := pm.GetKey()
		switch pm.GetType() {
		case waE2E.ProtocolMessage_REVOKE:
			// The revoke names the original sender by Key.Participant, which
			// in LID-addressed groups carries the @lid form — the stored row
			// is canonical (phone form), so map it or the revoke matches 0
			// rows and silently no-ops. AD-suffixed forms
			// ("user:9@lid") must be stripped before the map lookup.
			part := m.SenderJID
			if evt.Info.Chat.Server == types.GroupServer {
				// Only group admins delete for others; in a direct chat the
				// sender of the revoke is the author, whatever the key says.
				// The key is encrypted, so the server cannot check it: any
				// member could name someone else's message there. The stanza
				// of a live admin revoke says what it is.
				if source != "live" || m.FromMe || evt.Info.Edit == types.EditAttributeAdminRevoke {
					part = participantOr(target, part)
				}
			}
			if p, err := types.ParseJID(part); err == nil && !p.IsEmpty() {
				part = p.ToNonAD().String()
			}
			if pn, ok := lidToPN[part]; ok && pn != "" {
				part = pn
			}
			return core.Incoming{
				Kind: core.IncomingRevoke,
				Revoke: core.RevokeRef{
					ChatJID:   m.ChatJID,
					MessageID: target.GetID(),
					SenderJID: part,
					Timestamp: m.Timestamp,
				},
			}, nil
		case waE2E.ProtocolMessage_MESSAGE_EDIT:
			edited := pm.GetEditedMessage()
			if edited == nil {
				return ignore, nil
			}
			em := m
			em.MessageID = target.GetID() // edits target the original stanza id
			em.Kind = core.KindText
			text, ci := editedContent(edited)
			em.Text = truncateRunes(text, maxTextRunes)
			// An edit replaces the payload — its forwarding marker wins,
			// but never drop a flag the outer stanza carried.
			em.Forwarded = isForwarded(edited) || em.Forwarded
			em.EditedTS = m.Timestamp
			fillReply(ci, &em, myJIDs)
			return core.Incoming{Kind: core.IncomingEdit, Message: em}, nil
		default:
			return ignore, nil // app-state sync noise, ephemeral settings, …
		}
	}

	if rm := msg.GetReactionMessage(); rm != nil {
		return core.Incoming{
			Kind: core.IncomingReaction,
			Reaction: core.ReactionRef{
				ChatJID:         m.ChatJID,
				TargetMessageID: rm.GetKey().GetID(),
				ReactorJID:      m.SenderJID,
				Emoji:           truncateRunes(rm.GetText(), maxReactionRunes),
				Timestamp:       m.Timestamp,
			},
		}, nil
	}

	// Add-ons act on another message; as rows of their own they would count as
	// unread and reach the inbox.
	if msg.GetPollUpdateMessage() != nil || msg.GetPollAddOptionMessage() != nil ||
		msg.GetPinInChatMessage() != nil || msg.GetKeepInChatMessage() != nil ||
		msg.GetEncReactionMessage() != nil || msg.GetEncCommentMessage() != nil ||
		msg.GetEncEventResponseMessage() != nil ||
		msg.GetSecretEncryptedMessage().GetSecretEncType() == waE2E.SecretEncryptedMessage_EVENT_EDIT {
		return ignore, nil
	}

	// System/stub messages (group joins/leaves/subject changes; mostly history).
	if evt.SourceWebMsg != nil &&
		evt.SourceWebMsg.GetMessageStubType() != waWeb.WebMessageInfo_UNKNOWN {
		m.Kind = core.KindSystem
		m.Text = stubText(evt)
		return core.Incoming{Kind: core.IncomingNew, Message: m}, nil
	}

	// Forwarded marker: any payload context carrying a nonzero forwarding
	// score (WhatsApp's own re-share indicator). Checked before the kind
	// switch so text, media and rich types all get it.
	m.Forwarded = isForwarded(msg)

	if txt := msg.GetConversation(); txt != "" {
		m.Kind, m.Text = core.KindText, truncateRunes(txt, maxTextRunes)
		return core.Incoming{Kind: core.IncomingNew, Message: m}, nil
	}
	if etm := msg.GetExtendedTextMessage(); etm != nil {
		m.Kind, m.Text = core.KindText, truncateRunes(etm.GetText(), maxTextRunes)
		fillReply(etm.GetContextInfo(), &m, myJIDs)
		return core.Incoming{Kind: core.IncomingNew, Message: m}, nil
	}

	var (
		md *core.MediaMeta
		pm proto.Message
		ci *waE2E.ContextInfo
	)
	switch {
	case msg.GetImageMessage() != nil:
		x := msg.GetImageMessage()
		m.Kind, m.Text = core.KindImage, x.GetCaption()
		md = mediaMeta("image", x.GetURL(), x.GetDirectPath(), x.GetMimetype(),
			int64(x.GetFileLength()), x.GetFileSHA256(), x.GetFileEncSHA256(), x.GetMediaKey(),
			int(x.GetWidth()), int(x.GetHeight()), 0, "")
		pm, ci = x, x.GetContextInfo()
	case msg.GetVideoMessage() != nil, msg.GetPtvMessage() != nil:
		x := msg.GetVideoMessage()
		if x == nil {
			x = msg.GetPtvMessage() // round video note
		}
		m.Kind, m.Text = core.KindVideo, x.GetCaption()
		md = mediaMeta("video", x.GetURL(), x.GetDirectPath(), x.GetMimetype(),
			int64(x.GetFileLength()), x.GetFileSHA256(), x.GetFileEncSHA256(), x.GetMediaKey(),
			int(x.GetWidth()), int(x.GetHeight()), int64(x.GetSeconds())*1000, "")
		pm, ci = x, x.GetContextInfo()
	case msg.GetAudioMessage() != nil:
		x := msg.GetAudioMessage()
		m.Kind, m.Text = core.KindAudio, ""
		md = mediaMeta("audio", x.GetURL(), x.GetDirectPath(), x.GetMimetype(),
			int64(x.GetFileLength()), x.GetFileSHA256(), x.GetFileEncSHA256(), x.GetMediaKey(),
			0, 0, int64(x.GetSeconds())*1000, "")
		pm, ci = x, x.GetContextInfo()
	case msg.GetDocumentMessage() != nil:
		x := msg.GetDocumentMessage()
		name := x.GetFileName()
		if name == "" {
			name = x.GetTitle()
		}
		m.Kind, m.Text = core.KindDocument, x.GetCaption()
		md = mediaMeta("document", x.GetURL(), x.GetDirectPath(), x.GetMimetype(),
			int64(x.GetFileLength()), x.GetFileSHA256(), x.GetFileEncSHA256(), x.GetMediaKey(),
			0, 0, 0, name)
		pm, ci = x, x.GetContextInfo()
	case msg.GetStickerMessage() != nil:
		x := msg.GetStickerMessage()
		m.Kind, m.Text = core.KindSticker, ""
		md = mediaMeta("sticker", x.GetURL(), x.GetDirectPath(), x.GetMimetype(),
			int64(x.GetFileLength()), x.GetFileSHA256(), x.GetFileEncSHA256(), x.GetMediaKey(),
			int(x.GetWidth()), int(x.GetHeight()), 0, "")
		pm, ci = x, x.GetContextInfo()
	default:
		// Rich interactive types (bot menus, templates, events) carry real
		// text in their own fields — extract before declaring unsupported.
		if txt := extractRichText(msg); txt != "" {
			m.Kind = core.KindText
			m.Text = truncateRunes(txt, maxTextRunes)
			fillReply(richContext(msg), &m, myJIDs)
			return core.Incoming{Kind: core.IncomingNew, Message: m}, nil
		}
		m.Kind = core.KindUnsupported
		m.RawKind = rawKindOf(msg)
		// Sender-key envelopes precede the real message; storing them creates
		// noise rows ("not synced") that never gain content. Checked last: a
		// re-sent group message carries its new sender key along with the
		// content.
		if m.RawKind == "skdm" || m.RawKind == "unknown" && msg.GetFastRatchetKeySenderKeyDistributionMessage() != nil {
			return ignore, nil
		}
		return core.Incoming{Kind: core.IncomingNew, Message: m}, nil
	}

	if len(md.FileEncSHA256) > 0 {
		// The hex ID becomes the cache filename — bound it (a hostile
		// multi-MB field would exceed NAME_MAX at rename time).
		if len(md.FileEncSHA256) > 64 {
			md.FileEncSHA256 = md.FileEncSHA256[:64]
		}
		md.ID = hex.EncodeToString(md.FileEncSHA256)
	}
	// A hostile proto can lie about fileLength: zero/negative (int64 wrap)
	// would slip past the manager's positive-size pre-check.
	if md.Size <= 0 {
		md.Size = 0
	}
	md.Filename = truncateRunes(md.Filename, 255)
	if blob, err := proto.Marshal(pm); err == nil {
		md.Proto = blob // re-download material for later on-demand fetch (R4)
	}
	m.Text = truncateRunes(m.Text, maxTextRunes)
	m.Media = md
	fillReply(ci, &m, myJIDs)
	return core.Incoming{Kind: core.IncomingNew, Message: m}, nil
}

// NormalizeUndecryptable turns a message that failed to decrypt into a
// placeholder row, so the gap shows in the transcript instead of vanishing.
// The re-sent copy (sender retry or the account's own phone) carries the
// same chat/sender/id and upgrades the row in place. Senders flag failures
// that must stay invisible (reactions, poll votes, …) with DecryptFailHide.
func NormalizeUndecryptable(evt *events.UndecryptableMessage, lidToPN map[string]string) core.Incoming {
	ignore := core.Incoming{Kind: core.IncomingIgnore}
	if evt == nil || evt.Info.ID == "" || evt.DecryptFailMode == events.DecryptFailHide {
		return ignore
	}
	m, ok := envelope(&evt.Info, "live", lidToPN)
	if !ok {
		return ignore
	}
	m.Kind, m.RawKind = core.KindUnsupported, core.RawKindPending
	if evt.UnavailableType == events.UnavailableTypeViewOnce {
		m.RawKind = core.RawKindViewOnce
	}
	return core.Incoming{Kind: core.IncomingNew, Message: m}
}

// envelope builds the addressing half of a stored message — canonical chat
// and sender, clamped timestamp — for decrypted messages and placeholders
// alike, so both land on the same (chat, sender, message_id) key. ok=false
// means the chat is out of scope.
func envelope(info *types.MessageInfo, source string, lidToPN map[string]string) (core.Message, bool) {
	sender := canonicalSender(info, lidToPN)
	chat := canonicalChat(info, sender, lidToPN)

	switch chat.Server {
	case types.DefaultUserServer, types.HiddenUserServer, types.GroupServer:
		// ok
	default:
		return core.Message{}, false // newsletter, status, call, … (non-goals)
	}
	// A JID with an empty user part passes whatsmeow's IsEmpty (it only
	// checks the server) — ingesting it creates junk chat/sender rows keyed
	// by the bare server string.
	if chat.User == "" || sender.User == "" {
		return core.Message{}, false
	}

	// Sender-stamped envelope timestamps are remote input: a far-future
	// stamp poisons last_read_ts permanently (every honest message after it
	// is born read and the recompute cannot heal it) and pins the chat to
	// the top of the list; a zero stamp lands at unix-epoch-minus-one in
	// Unix() and breaks keyset cursors. Clamp to a sane window.
	ts := info.Timestamp.Unix()
	if ts < minSaneTS {
		ts = minSaneTS
	} else if ts > maxSaneTS {
		ts = maxSaneTS
	}

	return core.Message{
		MessageID: truncateRunes(info.ID, 128),
		ChatJID:   chat.String(),
		SenderJID: sender.ToNonAD().String(),
		FromMe:    info.IsFromMe,
		Timestamp: ts,
		Source:    source,
	}, true
}

// withOwnLIDs adds the LID twin of each own phone JID known to the lid→pn
// map. whatsmeow persists Device.LID at pair/connect, so the stored list
// normally covers both forms — but a session whose stored LID is empty (lost
// or predating LID addressing) still learns the own mapping live in the lid
// table. Without this fold, a mention of us in a LID-addressed group
// references a JID that matches neither stored identity form.
//
// The search walks the whole table (thousands of pairs), so it only runs for
// such a session: an account has one LID.
func withOwnLIDs(myJIDs []string, lidToPN map[string]string) []string {
	if len(myJIDs) == 0 || len(lidToPN) == 0 {
		return myJIDs
	}
	own := make(map[string]bool, len(myJIDs))
	for _, j := range myJIDs {
		if strings.HasSuffix(j, "@"+types.HiddenUserServer) {
			return myJIDs
		}
		own[j] = true
		own[bare(j)] = true
	}
	for lid, pn := range lidToPN {
		if (own[pn] || own[bare(pn)]) && !own[lid] {
			myJIDs = append(myJIDs, lid)
			own[lid] = true
		}
	}
	return myJIDs
}

// canonicalSender resolves a message sender to its phone-number JID:
// prefer the per-message SenderAlt (LID migrations carry both forms), fall
// back to the learned lid→pn table. Returns the chat JID when absent.
func canonicalSender(info *types.MessageInfo, lidToPN map[string]string) types.JID {
	sender := info.Sender
	if sender.IsEmpty() {
		return info.Chat
	}
	if alt := info.SenderAlt; !alt.IsEmpty() && alt.Server == types.DefaultUserServer {
		return alt.ToNonAD()
	}
	if sender.Server == types.HiddenUserServer {
		if pn, ok := lidToPN[sender.ToNonAD().String()]; ok && pn != "" {
			if jid, err := types.ParseJID(pn); err == nil && !jid.IsEmpty() {
				return jid.ToNonAD()
			}
		}
	}
	return sender.ToNonAD()
}

// canonicalChat resolves a LID-addressed direct chat to the peer's
// phone-number JID. WhatsApp migrates 1:1 chats to LID addressing
// server-side; storing the raw LID splits one contact into two chat rows
// (the "new thread for the same contact" bug). Incoming 1:1 chats are the
// peer themselves, so the already-canonical sender names the phone thread;
// from-me echoes and unmapped LIDs fall back to the learned table. Groups
// and unmapped LIDs pass through unchanged — never guess a phone JID.
func canonicalChat(info *types.MessageInfo, sender types.JID, lidToPN map[string]string) types.JID {
	chat := info.Chat
	if info.IsIncomingBroadcast() && !info.IsFromMe {
		return sender // sent through a broadcast list: shows in the direct chat
	}
	if chat.Server != types.HiddenUserServer {
		return chat
	}
	if !info.IsFromMe && sender.Server == types.DefaultUserServer {
		return sender
	}
	if pn, ok := lidToPN[chat.ToNonAD().String()]; ok && pn != "" {
		if jid, err := types.ParseJID(pn); err == nil && !jid.IsEmpty() {
			return jid.ToNonAD()
		}
	}
	return chat
}

func mediaMeta(kind, url, directPath, mime string, size int64, sha, encSha, key []byte, w, h int, durMS int64, filename string) *core.MediaMeta {
	return &core.MediaMeta{
		Kind: kind, URL: url, DirectPath: directPath, MIME: mime, Size: size,
		FileSHA256: sha, FileEncSHA256: encSha, MediaKey: key,
		Width: w, Height: h, DurationMS: durMS, Filename: filename, State: "not_downloaded",
	}
}

// rawKindOf labels an unrecognized message with its protocol type for the
// "unsupported message" placeholder row.
func rawKindOf(msg *waE2E.Message) string {
	switch {
	case msg.GetContactsArrayMessage() != nil:
		return "contacts"
	case msg.GetContactMessage() != nil:
		return "contact_card"
	case msg.GetLocationMessage() != nil:
		return "location"
	case msg.GetLiveLocationMessage() != nil:
		return "live_location"
	case msg.GetPollCreationMessage() != nil, msg.GetPollCreationMessageV2() != nil,
		msg.GetPollCreationMessageV3() != nil, msg.GetPollCreationMessageV4() != nil,
		msg.GetPollCreationMessageV5() != nil, msg.GetPollCreationMessageV6() != nil:
		return "poll"
	case msg.GetAlbumMessage() != nil:
		return "album"
	case msg.GetProductMessage() != nil:
		return "product"
	case msg.GetCall() != nil:
		return "call"
	case msg.GetGroupInviteMessage() != nil:
		return "group_invite"
	case msg.GetTemplateMessage() != nil:
		return "template"
	case msg.GetButtonsMessage() != nil, msg.GetListMessage() != nil,
		msg.GetInteractiveMessage() != nil, msg.GetButtonsResponseMessage() != nil,
		msg.GetListResponseMessage() != nil:
		return "interactive"
	case msg.GetSenderKeyDistributionMessage() != nil:
		return "skdm"
	case msg.GetStickerSyncRmrMessage() != nil:
		return "sticker_sync"
	default:
		return "unknown"
	}
}

func textOf(m *waE2E.Message) string {
	if m == nil {
		return ""
	}
	if t := m.GetConversation(); t != "" {
		return t
	}
	return m.GetExtendedTextMessage().GetText()
}

// editedContent is the new text of an edit — a caption when the edited
// message is media — with the context (mentions) that belongs to it.
func editedContent(m *waE2E.Message) (string, *waE2E.ContextInfo) {
	if inner := m.GetDocumentWithCaptionMessage().GetMessage(); inner != nil {
		m = inner
	}
	switch {
	case m.GetImageMessage() != nil:
		return m.GetImageMessage().GetCaption(), m.GetImageMessage().GetContextInfo()
	case m.GetVideoMessage() != nil:
		return m.GetVideoMessage().GetCaption(), m.GetVideoMessage().GetContextInfo()
	case m.GetDocumentMessage() != nil:
		return m.GetDocumentMessage().GetCaption(), m.GetDocumentMessage().GetContextInfo()
	}
	return textOf(m), m.GetExtendedTextMessage().GetContextInfo()
}

// isForwarded reports whether the payload carries WhatsApp's forwarding
// marker (a nonzero forwarding score on any per-type ContextInfo). Plain
// conversation messages cannot be forwarded natively, but the check is
// uniform across payload types anyway.
func isForwarded(msg *waE2E.Message) bool {
	if msg == nil {
		return false
	}
	for _, ci := range []*waE2E.ContextInfo{
		msg.GetExtendedTextMessage().GetContextInfo(),
		msg.GetImageMessage().GetContextInfo(),
		msg.GetVideoMessage().GetContextInfo(),
		msg.GetAudioMessage().GetContextInfo(),
		msg.GetDocumentMessage().GetContextInfo(),
		msg.GetStickerMessage().GetContextInfo(),
		msg.GetContactMessage().GetContextInfo(),
		msg.GetLocationMessage().GetContextInfo(),
		msg.GetLiveLocationMessage().GetContextInfo(),
	} {
		if ci != nil && ci.GetForwardingScore() > 0 {
			return true
		}
	}
	return false
}

func fillReply(ci *waE2E.ContextInfo, m *core.Message, myJIDs []string) {
	if ci == nil {
		return
	}
	if ci.GetStanzaID() != "" {
		m.ReplyToID = truncateRunes(ci.GetStanzaID(), 128)
		m.ReplyToSender = truncateRunes(ci.GetParticipant(), 128)
		if q := ci.GetQuotedMessage(); q != nil {
			m.QuotedText = truncateRunes(textOf(q), maxTextRunes)
		}
	}
	// Mention lists are remote-controlled length: cap the stored copy (the
	// send path caps at 32 — sanitizeMentions) so one envelope with
	// thousands of entries cannot bloat every page read.
	// Whether we are mentioned is decided on the full list: "tag everyone"
	// in a big group can name us past the cap.
	for i, jid := range ci.GetMentionedJID() {
		if i < maxMentionEntries {
			m.MentionedJIDs = append(m.MentionedJIDs, jid)
		} else if m.HasMention {
			break
		}
		for _, own := range myJIDs {
			if jid == own || bare(jid) == bare(own) {
				m.HasMention = true
				break
			}
		}
	}
}

// Remote-input bounds: nothing the protocol sends may store unbounded
// strings or out-of-window timestamps — chat previews, FTS rows and
// keyset cursors all inherit whatever lands here.
const (
	maxTextRunes    = 65_536 // WhatsApp's own text cap; hostile servers can exceed it
	maxMentionEntries = 32
	maxReactionRunes  = 32 // one emoji, with every modifier and joiner
	// Timestamp window: from before WhatsApp existed (2009-01-01; history
	// goes back years and must keep its real dates) to a fixed future bound.
	minSaneTS int64 = 1_230_768_000
	maxSaneTS int64 = 1_900_000_000 // ~2030: comfortably ahead of "now"
)

// truncateRunes bounds s to at most n runes without splitting one.
func truncateRunes(s string, n int) string {
	if len(s) <= n {
		return s // fast path: byte length under the cap implies rune count too
	}
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n])
}

// bare strips the resource part of a JID for tolerant user comparison.
func bare(jid string) string {
	for i := 0; i < len(jid); i++ {
		if jid[i] == '@' || jid[i] == ':' {
			return jid[:i]
		}
	}
	return jid
}

func participantOr(key *waCommon.MessageKey, fallback string) string {
	if p := key.GetParticipant(); p != "" {
		return p
	}
	return fallback
}

// stubText renders a readable line for system/stub messages.
func stubText(evt *events.Message) string {
	web := evt.SourceWebMsg
	parts := web.GetMessageStubParameters()
	name := evt.Info.PushName
	if name == "" {
		name = evt.Info.Sender.User
	}
	switch web.GetMessageStubType() {
	case waWeb.WebMessageInfo_GROUP_PARTICIPANT_ADD,
		waWeb.WebMessageInfo_GROUP_PARTICIPANT_INVITE:
		return fmt.Sprintf("%s added %s", name, joinUsers(parts))
	case waWeb.WebMessageInfo_GROUP_PARTICIPANT_REMOVE,
		waWeb.WebMessageInfo_GROUP_PARTICIPANT_LEAVE:
		return fmt.Sprintf("%s left/was removed", name)
	case waWeb.WebMessageInfo_GROUP_CREATE:
		return fmt.Sprintf("%s created the group", name)
	case waWeb.WebMessageInfo_GROUP_CHANGE_SUBJECT:
		return "Group subject changed"
	case waWeb.WebMessageInfo_GROUP_CHANGE_ICON:
		return "Group icon changed"
	default:
		if len(parts) > 0 {
			return fmt.Sprintf("%v", parts)
		}
		return "System message"
	}
}

func joinUsers(parts []string) string {
	out := ""
	for i, p := range parts {
		if i > 0 {
			out += ", "
		}
		out += p
	}
	return out
}

// extractRichText pulls displayable text from interactive/bot message types
// that keep their text in dedicated fields.
func extractRichText(msg *waE2E.Message) string {
	if t := msg.GetTemplateMessage(); t != nil {
		if h := t.GetHydratedTemplate(); h != nil && h.GetHydratedContentText() != "" {
			return h.GetHydratedContentText()
		}
		if h := t.GetHydratedFourRowTemplate(); h != nil && h.GetHydratedContentText() != "" {
			return h.GetHydratedContentText()
		}
	}
	if b := msg.GetButtonsResponseMessage(); b != nil {
		return b.GetSelectedDisplayText()
	}
	if l := msg.GetListResponseMessage(); l != nil {
		if l.GetTitle() != "" {
			return l.GetTitle()
		}
		return l.GetDescription()
	}
	if i := msg.GetInteractiveMessage(); i != nil {
		if body := i.GetBody(); body != nil {
			return body.GetText()
		}
	}
	if e := msg.GetEventMessage(); e != nil {
		if e.GetName() != "" {
			return e.GetName() + " — " + e.GetDescription()
		}
		return e.GetDescription()
	}
	if sp := msg.GetStickerPackMessage(); sp != nil {
		return "Sticker pack: " + sp.GetName()
	}
	return ""
}

func richContext(msg *waE2E.Message) *waE2E.ContextInfo {
	switch {
	case msg.GetTemplateMessage() != nil:
		return msg.GetTemplateMessage().GetContextInfo()
	case msg.GetButtonsResponseMessage() != nil:
		return msg.GetButtonsResponseMessage().GetContextInfo()
	case msg.GetListResponseMessage() != nil:
		return msg.GetListResponseMessage().GetContextInfo()
	case msg.GetInteractiveMessage() != nil:
		return msg.GetInteractiveMessage().GetContextInfo()
	default:
		return nil
	}
}
