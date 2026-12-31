package core

import "strings"

// lidMask starts the display name of a chat known only by a hidden identity.
const lidMask = "\u2022\u2022\u2022"

// FallbackChatName is the display-only name for chats without a stored
// name. Never surfaces raw JIDs like "999000111222333@lid".
func FallbackChatName(jid string, kind ChatKind) string {
	if kind == KindGroup {
		return "Group " + strings.SplitN(jid, "-", 2)[0]
	}
	if jid == "0@s.whatsapp.net" {
		return "WhatsApp" // official service account (PSA)
	}
	if i := strings.IndexByte(jid, '@'); i > 0 {
		user := jid[:i]
		if strings.HasSuffix(jid, "@lid") && len(user) > 6 {
			return lidMask + user[len(user)-4:]
		}
		return "+" + user
	}
	return jid
}

// IsFallbackName reports whether name is derived from an identifier rather
// than chosen by someone. It matches the exact shapes this code base ever
// stored: a looser rule ("starts with Group", "contains @") rejects real
// group subjects such as "Group Marketing" or "Ops @ HQ".
func IsFallbackName(name, jid string, kind ChatKind) bool {
	if jid == "0@s.whatsapp.net" {
		return name == "" // "WhatsApp" is that account's real name
	}
	user, _, _ := strings.Cut(jid, "@")
	switch {
	case name == "", name == FallbackChatName(jid, kind), name == "Group "+user,
		strings.HasPrefix(name, lidMask),
		strings.HasSuffix(name, "@s.whatsapp.net"), strings.HasSuffix(name, "@lid"), strings.HasSuffix(name, "@g.us"):
		return true
	}
	digits, phone := strings.CutPrefix(name, "+")
	return phone && digits != "" && strings.Trim(digits, "0123456789") == ""
}
