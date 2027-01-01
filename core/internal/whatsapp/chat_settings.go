package whatsapp

import (
	"context"
	"fmt"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/types"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

// Mute and pin live in WhatsApp's app state, which syncs them between the
// account's devices. whatsmeow keeps the current values in its own store
// (whatsmeow_chat_settings) and reports changes as events.

// SetChatMute implements core.WAClient.
func (c *Client) SetChatMute(ctx context.Context, chatJID string, until int64) error {
	to, err := c.settingsJID(ctx, chatJID)
	if err != nil {
		return err
	}
	var end *int64 // nil = no end
	if until > 0 && until < core.MutedForever {
		ms := until * 1000
		end = &ms
	}
	if err := c.client().SendAppState(ctx, appstate.BuildMuteAbs(to, until > 0, end)); err != nil {
		return fmt.Errorf("whatsapp: mute: %w", err)
	}
	return nil
}

// SetChatPinned implements core.WAClient.
func (c *Client) SetChatPinned(ctx context.Context, chatJID string, pinned bool) error {
	to, err := c.settingsJID(ctx, chatJID)
	if err != nil {
		return err
	}
	if err := c.client().SendAppState(ctx, appstate.BuildPin(to, pinned)); err != nil {
		return fmt.Errorf("whatsapp: pin: %w", err)
	}
	return nil
}

// settingsJID picks the identity form a chat's settings are filed under.
// App state is keyed by JID, so writing the phone form for a chat the phone
// files under its LID would create a second entry the phone ignores. The LID
// is used only when the account already has settings under it.
func (c *Client) settingsJID(ctx context.Context, chatJID string) (types.JID, error) {
	jid, err := types.ParseJID(chatJID)
	if err != nil || jid.IsEmpty() {
		return types.JID{}, fmt.Errorf("whatsapp: bad chat jid %q", chatJID)
	}
	dev := c.device()
	if jid.Server != types.DefaultUserServer || dev.ID == nil {
		return jid, nil
	}
	lid, err := dev.LIDs.GetLIDForPN(ctx, jid)
	if err != nil {
		return types.JID{}, fmt.Errorf("whatsapp: lid lookup: %w", err)
	}
	if lid.IsEmpty() {
		return jid, nil
	}
	stored, err := dev.ChatSettings.GetChatSettings(ctx, lid)
	if err != nil {
		return types.JID{}, fmt.Errorf("whatsapp: chat settings lookup: %w", err)
	}
	if stored.Found {
		return lid, nil
	}
	return jid, nil
}

// emitChatSettings replays every stored mute/pin. Changes made while this
// device was offline, or before our database knew the chat, would otherwise
// never reach it: whatsmeow reports each change once.
func (c *Client) emitChatSettings() {
	dev := c.device()
	if dev.ID == nil {
		return
	}
	lidToPN := c.ResolveLIDs(context.Background())
	// LID rows last: they win over a leftover phone-form row of the same
	// chat, matching settingsJID.
	rows, err := c.sessDB.QueryContext(context.Background(), `
		SELECT chat_jid, muted_until, pinned FROM whatsmeow_chat_settings
		WHERE our_jid = ? ORDER BY chat_jid LIKE '%@lid'`, dev.ID.String())
	if err != nil {
		c.log.Warn("whatsapp: chat settings read", "err", err)
		return
	}
	defer rows.Close()
	index := map[string]int{}
	var out []core.ChatSettings
	for rows.Next() {
		var jid string
		var until int64
		var pinned bool
		if err := rows.Scan(&jid, &until, &pinned); err != nil {
			c.log.Warn("whatsapp: chat settings scan", "err", err)
			return
		}
		if until < 0 {
			until = core.MutedForever
		}
		if pn := lidToPN[jid]; pn != "" {
			jid = pn
		}
		cs := core.ChatSettings{JID: jid, Pinned: &pinned, MutedUntil: &until}
		if i, ok := index[jid]; ok {
			out[i] = cs
			continue
		}
		index[jid] = len(out)
		out = append(out, cs)
	}
	if err := rows.Err(); err != nil {
		c.log.Warn("whatsapp: chat settings rows", "err", err)
		return
	}
	if len(out) > 0 {
		c.emit(core.EventChatSettings{Settings: out})
	}
}

// emitChatSetting forwards one change made on another device (or the echo
// of our own), keyed by the canonical chat JID.
func (c *Client) emitChatSetting(jid types.JID, cs core.ChatSettings) {
	if jid.IsEmpty() {
		return
	}
	cs.JID = jid.ToNonAD().String()
	if pn := c.ResolveLIDs(context.Background())[cs.JID]; pn != "" {
		cs.JID = pn
	}
	c.emit(core.EventChatSettings{Settings: []core.ChatSettings{cs}})
}

// muteDeadline converts WhatsApp's mute action (milliseconds, negative = no
// end) to the stored deadline.
func muteDeadline(a *waSyncAction.MuteAction) int64 {
	switch end := a.GetMuteEndTimestamp(); {
	case !a.GetMuted():
		return 0
	case end < 0:
		return core.MutedForever
	default:
		return end / 1000
	}
}
