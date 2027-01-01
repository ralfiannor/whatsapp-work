package app

import (
	"context"
	"errors"

	"github.com/ralfiannor/whatsapp-work/internal/core"
)

// maxPinnedChats mirrors the limit WhatsApp's own clients enforce. The pin
// syncs to the phone, so we never send a state an official client cannot
// produce. More pins than this arriving from the phone are kept as they are.
const maxPinnedChats = 3

// ErrPinLimit is returned when pinning would exceed maxPinnedChats.
var ErrPinLimit = errors.New("only 3 chats can be pinned; unpin one first")

// SetChatMute mutes a chat until a unix deadline (core.MutedForever = no
// end, 0 = unmute), on WhatsApp first and locally once that succeeded.
func (a *App) SetChatMute(ctx context.Context, jid string, until int64) error {
	if _, err := a.store.GetChat(ctx, jid); err != nil {
		return err
	}
	if err := a.wa.SetChatMute(ctx, jid, until); err != nil {
		return err
	}
	return a.applyChatSettings(ctx, []core.ChatSettings{{JID: jid, MutedUntil: &until}})
}

// SetChatPinned pins or unpins a chat, on WhatsApp first and locally once
// that succeeded.
func (a *App) SetChatPinned(ctx context.Context, jid string, pinned bool) error {
	a.pinMu.Lock()
	defer a.pinMu.Unlock()
	chat, err := a.store.GetChat(ctx, jid)
	if err != nil {
		return err
	}
	if pinned && !chat.IsPinned {
		n, err := a.store.PinnedCount(ctx)
		if err != nil {
			return err
		}
		if n >= maxPinnedChats {
			return ErrPinLimit
		}
	}
	if err := a.wa.SetChatPinned(ctx, jid, pinned); err != nil {
		return err
	}
	return a.applyChatSettings(ctx, []core.ChatSettings{{JID: jid, Pinned: &pinned}})
}

func (a *App) applyChatSettings(ctx context.Context, settings []core.ChatSettings) error {
	changed, err := a.store.ApplyChatSettings(ctx, settings)
	if err != nil {
		return err
	}
	for _, jid := range changed {
		a.emitChatUpdated(ctx, jid)
	}
	return nil
}

// WithPinned puts the pinned chats in front of the first chat-list page,
// including those whose last activity lies further back than the page. Every
// chat appears once: clients key the page by jid.
func (a *App) WithPinned(ctx context.Context, page []core.Chat) ([]core.Chat, error) {
	pinned, err := a.store.PinnedChats(ctx)
	if err != nil || len(pinned) == 0 {
		return page, err
	}
	a.fillDirectLIDs(ctx, pinned)
	seen := make(map[string]bool, len(pinned))
	for _, c := range pinned {
		seen[c.JID] = true
	}
	for _, c := range page {
		if !seen[c.JID] {
			pinned = append(pinned, c)
		}
	}
	return pinned, nil
}
