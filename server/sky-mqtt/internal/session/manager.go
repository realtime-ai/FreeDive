package session

import (
	"encoding/json"
	"log/slog"
	"sync"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/transport"
)

// Manager implements transport.IngressHandler and manages all active Session instances.
type Manager struct {
	mu       sync.RWMutex
	sessions map[string]*Session
	pub      transport.TransportAdapter
	logger   *slog.Logger
	onCtrl   InboundControlHandler
	onFrame  func(ScreenFrameEvent)
}

func NewManager(logger *slog.Logger, onCtrl InboundControlHandler, onFrame func(ScreenFrameEvent)) *Manager {
	if logger == nil {
		logger = slog.Default()
	}
	return &Manager{
		sessions: make(map[string]*Session),
		logger:   logger,
		onCtrl:   onCtrl,
		onFrame:  onFrame,
	}
}

// AttachTransport binds the outbound publisher after the broker/adapter is created.
func (m *Manager) AttachTransport(pub transport.TransportAdapter) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.pub = pub
	for _, s := range m.sessions {
		s.pub = pub
	}
}

func (m *Manager) GetOrCreate(sessionID string) *Session {
	m.mu.RLock()
	s, ok := m.sessions[sessionID]
	m.mu.RUnlock()
	if ok {
		return s
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	if s, ok = m.sessions[sessionID]; ok {
		return s
	}
	s = NewSession(sessionID, m.pub, m.logger, m.onCtrl, m.onFrame)
	m.sessions[sessionID] = s
	return s
}

func (m *Manager) Get(sessionID string) (*Session, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	s, ok := m.sessions[sessionID]
	return s, ok
}

func (m *Manager) Remove(sessionID string) {
	m.mu.Lock()
	s, ok := m.sessions[sessionID]
	if ok {
		delete(m.sessions, sessionID)
	}
	m.mu.Unlock()
	if ok {
		s.Close()
	}
}

func (m *Manager) CloseAll() {
	m.mu.Lock()
	all := make([]*Session, 0, len(m.sessions))
	for id, s := range m.sessions {
		all = append(all, s)
		delete(m.sessions, id)
	}
	m.mu.Unlock()
	for _, s := range all {
		s.Close()
	}
}

func (m *Manager) Snapshots() []SessionSnapshot {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]SessionSnapshot, 0, len(m.sessions))
	for _, s := range m.sessions {
		out = append(out, s.Snapshot())
	}
	return out
}

// --- transport.IngressHandler implementation ---

func (m *Manager) OnClientConnect(clientID, sessionID, lane string) {
	if sessionID == "" {
		return
	}
	s := m.GetOrCreate(sessionID)
	s.SetLaneOnline(lane, true)
	m.logger.Info("mqtt lane connected", "client_id", clientID, "session_id", sessionID, "lane", lane)
}

func (m *Manager) OnClientDisconnect(clientID, sessionID, lane string, err error) {
	if sessionID == "" {
		return
	}
	if s, ok := m.Get(sessionID); ok {
		s.SetLaneOnline(lane, false)
	}
	m.logger.Info("mqtt lane disconnected", "client_id", clientID, "session_id", sessionID, "lane", lane, "err", err)
}

func (m *Manager) OnIngress(msg transport.IngressMessage) {
	if msg.SessionID == "" {
		return
	}
	s := m.GetOrCreate(msg.SessionID)

	if msg.Direction == "sys" && protocol.StreamKind(msg.Kind) == protocol.KindPresence {
		var p protocol.PresenceEvent
		if err := json.Unmarshal(msg.Payload, &p); err == nil {
			s.SetLaneOnline(p.Lane, p.State == "online")
		}
		return
	}

	if msg.Direction != "up" {
		return
	}

	switch protocol.StreamKind(msg.Kind) {
	case protocol.KindAudio:
		s.OfferAudio(msg.Payload, msg.ReceivedAt)
	case protocol.KindScreen:
		s.OfferScreen(msg.Payload)
	case protocol.KindMetaState:
		s.OfferStateMeta(msg.Payload)
	case protocol.KindMetaAx:
		s.OfferAx(msg.Payload, msg.ContentType)
	case protocol.KindCtrl:
		s.OfferInboundCtrl(msg.Payload)
	case protocol.KindCtrlAck:
		s.HandleInboundAck(msg.Payload)
	}
}
