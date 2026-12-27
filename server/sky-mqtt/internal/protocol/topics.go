package protocol

import (
	"fmt"
	"strings"
)

const (
	TopicPrefix = "v1/s"

	// Recommended MQTT v5 Topic Aliases for high-frequency streams.
	AliasUpAudio     uint16 = 1
	AliasUpScreen    uint16 = 2
	AliasUpMetaState uint16 = 3
	AliasUpMetaAx    uint16 = 4
	AliasUpCtrl      uint16 = 5
	AliasUpCtrlAck   uint16 = 6

	AliasDnAudio   uint16 = 11
	AliasDnCtrl    uint16 = 12
	AliasDnCtrlAck uint16 = 13
)

// StreamKind identifies the logical stream under v1/s/{session_id}/{dir}/{kind}.
type StreamKind string

const (
	KindAudio     StreamKind = "audio"
	KindScreen    StreamKind = "screen"
	KindMetaState StreamKind = "meta/state"
	KindMetaAx    StreamKind = "meta/ax"
	KindCtrl      StreamKind = "ctrl"
	KindCtrlAck   StreamKind = "ctrl/ack"
	KindPresence  StreamKind = "presence"
)

func UpTopic(sessionID string, kind StreamKind) string {
	return fmt.Sprintf("%s/%s/up/%s", TopicPrefix, sessionID, kind)
}

func DnTopic(sessionID string, kind StreamKind) string {
	return fmt.Sprintf("%s/%s/dn/%s", TopicPrefix, sessionID, kind)
}

func PresenceTopic(sessionID string) string {
	return fmt.Sprintf("%s/%s/sys/presence", TopicPrefix, sessionID)
}

type ParsedTopic struct {
	SessionID string
	Direction string // "up", "dn", "sys"
	Kind      StreamKind
}

// ParseTopic parses v1/s/{session_id}/{dir}/{kind...}.
func ParseTopic(topic string) (ParsedTopic, bool) {
	parts := strings.SplitN(topic, "/", 5)
	if len(parts) < 5 || parts[0] != "v1" || parts[1] != "s" || parts[2] == "" {
		return ParsedTopic{}, false
	}
	return ParsedTopic{
		SessionID: parts[2],
		Direction: parts[3],
		Kind:      StreamKind(parts[4]),
	}, true
}

// ParseClientID parses "{device_id}:{session_id}:{lane}" (e.g. "mac1:sess-42:rt").
func ParseClientID(clientID string) (deviceID, sessionID, lane string, ok bool) {
	parts := strings.Split(clientID, ":")
	if len(parts) != 3 || parts[0] == "" || parts[1] == "" || parts[2] == "" {
		return "", "", "", false
	}
	return parts[0], parts[1], parts[2], true
}
