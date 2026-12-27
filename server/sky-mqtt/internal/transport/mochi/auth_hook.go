package mochi

import (
	"bytes"
	"crypto/subtle"
	"strings"

	mqtt "github.com/mochi-mqtt/server/v2"
	"github.com/mochi-mqtt/server/v2/packets"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
)

// TokenValidator validates a client's credentials and returns whether the client
// is allowed to operate on the sessionID encoded in its ClientID.
type TokenValidator func(clientID, sessionID, username string, password []byte) bool

// StaticTokenValidator is a convenient default validator for development/shared-secret deployments.
func StaticTokenValidator(expectedToken string) TokenValidator {
	return func(_, _, _ string, password []byte) bool {
		if expectedToken == "" {
			return true
		}
		return subtle.ConstantTimeCompare(password, []byte(expectedToken)) == 1
	}
}

// AuthHook enforces session-scoped authentication and strict topic ACL isolation:
// A client with ClientID "{device}:{session_id}:{lane}" can ONLY publish to
// v1/s/{session_id}/up/* (and sys/presence) and subscribe to v1/s/{session_id}/dn/*.
type AuthHook struct {
	mqtt.HookBase
	validate TokenValidator
}

func NewAuthHook(validate TokenValidator) *AuthHook {
	if validate == nil {
		validate = StaticTokenValidator("")
	}
	return &AuthHook{validate: validate}
}

func (h *AuthHook) ID() string { return "sky-auth-acl" }

func (h *AuthHook) Provides(b byte) bool {
	return bytes.Contains([]byte{
		mqtt.OnConnectAuthenticate,
		mqtt.OnACLCheck,
	}, []byte{b})
}

func (h *AuthHook) OnConnectAuthenticate(cl *mqtt.Client, pk packets.Packet) bool {
	if cl.Net.Inline {
		return true
	}
	_, sid, _, ok := protocol.ParseClientID(cl.ID)
	if !ok {
		return false
	}
	return h.validate(cl.ID, sid, string(pk.Connect.Username), pk.Connect.Password)
}

func (h *AuthHook) OnACLCheck(cl *mqtt.Client, topic string, write bool) bool {
	if cl.Net.Inline {
		return true
	}
	_, sid, _, ok := protocol.ParseClientID(cl.ID)
	if !ok {
		return false
	}
	prefix := protocol.TopicPrefix + "/" + sid + "/"
	if !strings.HasPrefix(topic, prefix) {
		return false
	}
	rest := strings.TrimPrefix(topic, prefix)
	if write {
		// Clients may only publish to up/* or sys/presence.
		return strings.HasPrefix(rest, "up/") || rest == "sys/presence"
	}
	// Clients may only subscribe to dn/* (including wildcards like dn/# or dn/+).
	return strings.HasPrefix(rest, "dn/") || rest == "dn/#"
}
