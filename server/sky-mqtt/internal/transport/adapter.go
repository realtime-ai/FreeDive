package transport

import (
	"context"
	"time"
)

// PublishOptions configures MQTT v5 publish attributes on downlink messages.
type PublishOptions struct {
	QoS            byte
	Retain         bool
	ContentType    string
	MessageExpiry  uint32 // Seconds (MQTT v5 Message Expiry Interval)
	ResponseTopic  string
	CorrelationID  string
}

// IngressMessage is a non-blocking envelope delivered from MQTT transport into session runtime.
type IngressMessage struct {
	ClientID       string
	SessionID      string
	Direction      string
	Kind           string
	Topic          string
	Payload        []byte
	ContentType    string
	ResponseTopic  string
	CorrelationID  string
	ReceivedAt     time.Time
}

// IngressHandler processes incoming MQTT events without blocking the transport read loop.
type IngressHandler interface {
	OnClientConnect(clientID, sessionID, lane string)
	OnClientDisconnect(clientID, sessionID, lane string, err error)
	OnIngress(msg IngressMessage)
}

// TransportAdapter decouples sky-mqtt gateway business logic from the underlying MQTT broker.
// v1 uses Embedded Mochi-MQTT (zero-hop); v2 can swap in EMQX + paho.golang ($share) with zero protocol changes.
type TransportAdapter interface {
	Start(ctx context.Context) error
	Close() error
	Publish(ctx context.Context, topic string, payload []byte, opts PublishOptions) error
	TCPAddr() string
}
