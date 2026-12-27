package mochi

import (
	"bytes"
	"sync"
	"time"

	mqtt "github.com/mochi-mqtt/server/v2"
	"github.com/mochi-mqtt/server/v2/packets"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/transport"
)

// IngressHook intercepts client publishes inside the embedded Mochi-MQTT broker
// and dispatches them zero-hop into the Go session runtime without blocking the read loop.
// It also resolves MQTT v5 inbound Topic Aliases in OnPacketRead before Mochi's ACL check.
type IngressHook struct {
	mqtt.HookBase
	handler transport.IngressHandler

	aliasMu sync.Mutex
	aliases map[string]map[uint16]string // clientID -> alias -> topic
}

func NewIngressHook(handler transport.IngressHandler) *IngressHook {
	return &IngressHook{
		handler: handler,
		aliases: make(map[string]map[uint16]string),
	}
}

func (h *IngressHook) ID() string { return "sky-ingress-router" }

func (h *IngressHook) Provides(b byte) bool {
	return bytes.Contains([]byte{
		mqtt.OnConnect,
		mqtt.OnDisconnect,
		mqtt.OnPacketRead,
		mqtt.OnPublish,
		mqtt.OnWillSent,
	}, []byte{b})
}

func (h *IngressHook) OnPacketRead(cl *mqtt.Client, pk packets.Packet) (packets.Packet, error) {
	if cl.Net.Inline || pk.FixedHeader.Type != packets.Publish {
		return pk, nil
	}
	if pk.Properties.TopicAliasFlag && pk.Properties.TopicAlias > 0 {
		h.aliasMu.Lock()
		tbl := h.aliases[cl.ID]
		if pk.TopicName != "" {
			if tbl == nil {
				tbl = make(map[uint16]string, 8)
				h.aliases[cl.ID] = tbl
			}
			tbl[pk.Properties.TopicAlias] = pk.TopicName
		} else if tbl != nil {
			if resolved, ok := tbl[pk.Properties.TopicAlias]; ok {
				pk.TopicName = resolved
			}
		}
		h.aliasMu.Unlock()
	}
	return pk, nil
}

func (h *IngressHook) OnConnect(cl *mqtt.Client, pk packets.Packet) error {
	if cl.Net.Inline || h.handler == nil {
		return nil
	}
	_, sid, lane, ok := protocol.ParseClientID(cl.ID)
	if ok {
		h.handler.OnClientConnect(cl.ID, sid, lane)
	}
	return nil
}

func (h *IngressHook) OnDisconnect(cl *mqtt.Client, err error, _ bool) {
	h.aliasMu.Lock()
	delete(h.aliases, cl.ID)
	h.aliasMu.Unlock()
	if cl.Net.Inline || h.handler == nil {
		return
	}
	_, sid, lane, ok := protocol.ParseClientID(cl.ID)
	if ok {
		h.handler.OnClientDisconnect(cl.ID, sid, lane, err)
	}
}

func (h *IngressHook) OnWillSent(cl *mqtt.Client, pk packets.Packet) {
	if h.handler == nil {
		return
	}
	h.dispatchPacket(cl.ID, pk)
}

func (h *IngressHook) OnPublish(cl *mqtt.Client, pk packets.Packet) (packets.Packet, error) {
	if cl.Net.Inline || h.handler == nil {
		return pk, nil
	}
	if parsed, ok := h.dispatchPacket(cl.ID, pk); ok && parsed.Direction == "up" {
		// Uplink multimodal payloads are consumed directly by the Go gateway;
		// skip broker subscriber tree fanout to avoid wasted CPU/memory.
		pk.Ignore = true
	}
	return pk, nil
}

func (h *IngressHook) dispatchPacket(clientID string, pk packets.Packet) (protocol.ParsedTopic, bool) {
	parsed, ok := protocol.ParseTopic(pk.TopicName)
	if !ok {
		return protocol.ParsedTopic{}, false
	}
	// Copy payload slice so Mochi can reuse its network read buffer safely.
	payloadCopy := make([]byte, len(pk.Payload))
	copy(payloadCopy, pk.Payload)

	h.handler.OnIngress(transport.IngressMessage{
		ClientID:      clientID,
		SessionID:     parsed.SessionID,
		Direction:     parsed.Direction,
		Kind:          string(parsed.Kind),
		Topic:         pk.TopicName,
		Payload:       payloadCopy,
		ContentType:   pk.Properties.ContentType,
		ResponseTopic: pk.Properties.ResponseTopic,
		CorrelationID: string(pk.Properties.CorrelationData),
		ReceivedAt:    time.Now(),
	})
	return parsed, true
}
