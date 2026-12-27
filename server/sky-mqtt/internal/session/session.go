package session

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/adaptive"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/transport"
)

// ServerMonotonicMs returns a monotonic millisecond timestamp relative to server boot.
var serverBoot = time.Now()

func ServerMonoMs() uint64 {
	return uint64(time.Since(serverBoot).Milliseconds())
}

// InboundControlHandler lets upper-layer applications (e.g. sky-server / voice runtime)
// react to client-initiated control commands (session_hello, barge_in, custom commands).
type InboundControlHandler func(sessionID string, cmd protocol.ControlCommand) (protocol.ControlAck, bool)

// ScreenFrameEvent is delivered to subscribers when a Keyframe or Deltaframe is reconstructed.
type ScreenFrameEvent struct {
	SessionID string
	Meta      ReconstructedFrameMeta
}

type SessionSnapshot struct {
	SessionID     string                  `json:"session_id"`
	LanesOnline   map[string]bool         `json:"lanes_online"`
	Audio         AudioStats              `json:"audio"`
	Screen        ScreenStats             `json:"screen"`
	Ax            AxStats                 `json:"ax"`
	Ack           AckTrackerStats         `json:"ack"`
	Clock         ClockStats              `json:"clock"`
	StateMeta     *protocol.StateMeta     `json:"state_meta,omitempty"`
	DroppedScreen uint64                  `json:"dropped_screen_slot"`
	LastActivity  time.Time               `json:"last_activity"`
}

// Session aggregates all multimodal state for a single logical client session
// across Dual-Lane (:rt + :media) or Single-Lane connections.
type Session struct {
	ID      string
	logger  *slog.Logger
	pub     transport.TransportAdapter
	onCtrl  InboundControlHandler
	onFrame func(ScreenFrameEvent)

	ctx    context.Context
	cancel context.CancelFunc

	Audio   *AudioJitterRing
	Screen  *FrameReconstructor
	Ax      *AxStore
	Ack     *AckTracker
	Dedup   *CmdDedupCache
	Aligner *TimelineAligner
	Adapt   *adaptive.Controller

	// Non-blocking per-modality queues.
	// Screen uses a Keyframe-safe latest-wins mailbox (a Deltaframe NEVER overwrites an unprocessed Keyframe!).
	screenMu      sync.Mutex
	pendingScreen []byte
	pendingIsKey  bool
	screenNotify  chan struct{}
	droppedScreen atomic.Uint64

	axCh   chan rawAxItem
	ctrlCh chan protocol.ControlCommand

	mu           sync.Mutex
	lanesOnline  map[string]bool
	lastState    *protocol.StateMeta
	lastActivity time.Time
	outSeq       uint64
	lastDeltaGap uint64
}

type rawAxItem struct {
	payload     []byte
	contentType string
}

func NewSession(
	id string,
	pub transport.TransportAdapter,
	logger *slog.Logger,
	onCtrl InboundControlHandler,
	onFrame func(ScreenFrameEvent),
) *Session {
	if logger == nil {
		logger = slog.Default()
	}
	ctx, cancel := context.WithCancel(context.Background())
	s := &Session{
		ID:           id,
		logger:       logger.With("session_id", id),
		pub:          pub,
		onCtrl:       onCtrl,
		onFrame:      onFrame,
		ctx:          ctx,
		cancel:       cancel,
		Audio:        NewAudioJitterRing(2, 12),
		Ack:          NewAckTracker(),
		Dedup:        NewCmdDedupCache(60 * time.Second),
		Aligner:      NewTimelineAligner(),
		Adapt:        adaptive.NewController(adaptive.DefaultConfig()),
		screenNotify: make(chan struct{}, 1),
		axCh:         make(chan rawAxItem, 8),
		ctrlCh:       make(chan protocol.ControlCommand, 64),
		lanesOnline:  make(map[string]bool),
		lastActivity: time.Now(),
	}

	s.Screen = NewFrameReconstructor(200*time.Millisecond, func(reason string, lastOK uint32) {
		_ = s.SendRequestKeyframe(context.Background(), reason, lastOK, false)
	})
	s.Ax = NewAxStore(func(reason string) {
		_ = s.SendRequestAxFull(context.Background(), reason)
	})

	go s.screenWorker()
	go s.axWorker()
	go s.ctrlWorker()
	return s
}

func (s *Session) Close() {
	s.cancel()
}

func (s *Session) SetLaneOnline(lane string, online bool) {
	s.mu.Lock()
	if lane == "" {
		lane = "single"
	}
	s.lanesOnline[lane] = online
	s.lastActivity = time.Now()
	s.mu.Unlock()
}

func (s *Session) touch() {
	s.mu.Lock()
	s.lastActivity = time.Now()
	s.mu.Unlock()
}

// OfferAudio decodes and pushes a 20ms audio packet into the jitter ring without blocking.
func (s *Session) OfferAudio(raw []byte, receivedAt time.Time) {
	s.touch()
	hdr, payload, err := protocol.DecodeAudioPacket(raw)
	if err != nil {
		s.logger.Warn("drop invalid audio packet", "err", err)
		return
	}
	s.Audio.Push(AudioPacket{
		Header:     hdr,
		Payload:    payload,
		ReceivedAt: receivedAt,
	})
}

// OfferScreen enqueues a Keyframe or Deltaframe packet into the 1-slot Keyframe-safe mailbox.
// Rule: A Keyframe overwrites any pending frame; a Deltaframe does NOT overwrite an unprocessed Keyframe.
func (s *Session) OfferScreen(raw []byte) {
	s.touch()
	isKey := len(raw) >= 3 && raw[2] == protocol.FrameTypeKeyframe

	s.screenMu.Lock()
	if s.pendingScreen != nil {
		if s.pendingIsKey && !isKey {
			// Keep pending Keyframe intact; drop this Delta (subsequent frame or PLI will follow).
			s.droppedScreen.Add(1)
			s.screenMu.Unlock()
			return
		}
		s.droppedScreen.Add(1)
	}
	s.pendingScreen = raw
	s.pendingIsKey = isKey
	s.screenMu.Unlock()

	select {
	case s.screenNotify <- struct{}{}:
	default:
	}
}

func (s *Session) screenWorker() {
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-s.screenNotify:
			for {
				s.screenMu.Lock()
				raw := s.pendingScreen
				s.pendingScreen = nil
				s.pendingIsKey = false
				s.screenMu.Unlock()
				if raw == nil {
					break
				}
				hdr, payload, err := protocol.DecodeScreenPacket(raw)
				if err != nil {
					s.logger.Warn("drop invalid screen packet", "err", err)
					continue
				}
				meta, err := s.Screen.Apply(hdr, payload)
				if err != nil {
					s.logger.Debug("screen apply skipped", "frame_id", hdr.FrameID, "err", err)
					continue
				}
				if s.onFrame != nil {
					s.onFrame(ScreenFrameEvent{SessionID: s.ID, Meta: meta})
				}
				s.maybeSendRateHint()
			}
		}
	}
}

func (s *Session) OfferStateMeta(raw []byte) {
	s.touch()
	var st protocol.StateMeta
	if err := json.Unmarshal(raw, &st); err != nil {
		s.logger.Warn("invalid state meta", "err", err)
		return
	}
	s.mu.Lock()
	s.lastState = &st
	s.mu.Unlock()
}

func (s *Session) OfferAx(raw []byte, contentType string) {
	s.touch()
	select {
	case s.axCh <- rawAxItem{payload: raw, contentType: contentType}:
	default:
		// Drop oldest AX item to keep latest state fresh.
		select {
		case <-s.axCh:
		default:
		}
		select {
		case s.axCh <- rawAxItem{payload: raw, contentType: contentType}:
		default:
		}
	}
}

func (s *Session) axWorker() {
	for {
		select {
		case <-s.ctx.Done():
			return
		case item := <-s.axCh:
			if _, err := s.Ax.ApplyRaw(item.payload, item.contentType); err != nil {
				s.logger.Debug("ax apply skipped", "err", err)
			}
		}
	}
}

func (s *Session) OfferInboundCtrl(raw []byte) {
	s.touch()
	var cmd protocol.ControlCommand
	if err := json.Unmarshal(raw, &cmd); err != nil {
		s.logger.Warn("invalid inbound ctrl", "err", err)
		return
	}
	select {
	case s.ctrlCh <- cmd:
	default:
		// Control queue full: send explicit failure ACK rather than silently dropping.
		if cmd.AckMode != protocol.AckModeNone && cmd.CmdID != "" {
			_ = s.publishDownlinkAck(protocol.ControlAck{
				CmdID:        cmd.CmdID,
				Phase:        protocol.AckPhaseFailed,
				ErrorCode:    "SERVER_BUSY",
				ErrorMessage: "control queue saturated",
			})
		}
	}
}

func (s *Session) ctrlWorker() {
	for {
		select {
		case <-s.ctx.Done():
			return
		case cmd := <-s.ctrlCh:
			s.handleInboundControl(cmd)
		}
	}
}

func (s *Session) handleInboundControl(cmd protocol.ControlCommand) {
	recvMs := ServerMonoMs()

	// Idempotency dedup for Class 1 / Class 2 client commands.
	if cmd.CmdID != "" && cmd.AckMode != protocol.AckModeNone {
		if prev, hit := s.Dedup.Lookup(cmd.CmdID); hit {
			prev.Phase = protocol.AckPhaseDuplicate
			_ = s.publishDownlinkAck(prev)
			return
		}
	}

	var ack protocol.ControlAck
	handled := false

	switch cmd.Type {
	case protocol.CtrlClockSync:
		var cs protocol.ClockSync
		if err := json.Unmarshal(cmd.Payload, &cs); err == nil {
			s.Aligner.ObserveServerSample(cs.ClientT1Ms, recvMs)
			cs.ServerT2Ms = recvMs
			cs.ServerT3Ms = ServerMonoMs()
			ack = protocol.ControlAck{
				CmdID:           cmd.CmdID,
				Phase:           protocol.AckPhaseDone,
				ReceivedMonoMs:  recvMs,
				CompletedMonoMs: cs.ServerT3Ms,
				ClockSyncReply:  &cs,
			}
			handled = true
		}
	case protocol.CtrlSessionHello:
		var hello protocol.SessionHello
		if err := json.Unmarshal(cmd.Payload, &hello); err == nil {
			s.SetLaneOnline(hello.Lane, true)
			ack = protocol.ControlAck{
				CmdID:           cmd.CmdID,
				Phase:           protocol.AckPhaseDone,
				ReceivedMonoMs:  recvMs,
				CompletedMonoMs: ServerMonoMs(),
			}
			handled = true
		}
	}

	if !handled && s.onCtrl != nil {
		if customAck, ok := s.onCtrl(s.ID, cmd); ok {
			ack = customAck
			handled = true
		}
	}
	if !handled {
		ack = protocol.ControlAck{
			CmdID:           cmd.CmdID,
			Phase:           protocol.AckPhaseDone,
			ReceivedMonoMs:  recvMs,
			CompletedMonoMs: ServerMonoMs(),
		}
	}

	if cmd.AckMode != protocol.AckModeNone && cmd.CmdID != "" {
		s.Dedup.Record(cmd.CmdID, ack)
		_ = s.publishDownlinkAck(ack)
	}
}

func (s *Session) HandleInboundAck(raw []byte) {
	s.touch()
	var ack protocol.ControlAck
	if err := json.Unmarshal(raw, &ack); err != nil {
		s.logger.Warn("invalid inbound ctrl/ack", "err", err)
		return
	}
	s.Ack.Resolve(ack)
}

func (s *Session) nextOutSeq() uint64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.outSeq++
	return s.outSeq
}

func (s *Session) publishDownlinkAck(ack protocol.ControlAck) error {
	if s.pub == nil {
		return nil
	}
	b, err := json.Marshal(ack)
	if err != nil {
		return err
	}
	return s.pub.Publish(s.ctx, protocol.DnTopic(s.ID, protocol.KindCtrlAck), b, transport.PublishOptions{
		QoS:           1,
		ContentType:   protocol.ContentTypeJSON,
		MessageExpiry: 10,
		CorrelationID: ack.CmdID,
	})
}

// SendControl dispatches a server -> client control command on the :rt lane.
// Class 0 (AckModeNone) returns immediately; Class 1/2 wait for business ACK via AckTracker.
func (s *Session) SendControl(
	ctx context.Context,
	ctrlType protocol.ControlType,
	ackMode protocol.AckMode,
	pre *protocol.Precondition,
	payload any,
) (protocol.ControlAck, error) {
	if s.pub == nil {
		return protocol.ControlAck{}, fmt.Errorf("transport publisher not configured")
	}
	var rawPayload json.RawMessage
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			return protocol.ControlAck{}, err
		}
		rawPayload = b
	}

	cmdID := uuid.NewString()
	deadlineMs := uint64(5000)
	if dl, ok := ctx.Deadline(); ok {
		rem := time.Until(dl).Milliseconds()
		if rem > 0 {
			deadlineMs = uint64(rem)
		}
	}

	cmd := protocol.ControlCommand{
		CmdID:        cmdID,
		Seq:          s.nextOutSeq(),
		SentMonoMs:   ServerMonoMs(),
		DeadlineMs:   deadlineMs,
		AckMode:      ackMode,
		Precondition: pre,
		Type:         ctrlType,
		Payload:      rawPayload,
	}
	wire, err := json.Marshal(cmd)
	if err != nil {
		return protocol.ControlAck{}, err
	}

	qos := byte(0)
	if ackMode != protocol.AckModeNone {
		qos = 1
	}
	opts := transport.PublishOptions{
		QoS:           qos,
		ContentType:   protocol.ContentTypeJSON,
		MessageExpiry: uint32(max(1, int(deadlineMs/1000))),
		ResponseTopic: protocol.UpTopic(s.ID, protocol.KindCtrlAck),
		CorrelationID: cmdID,
	}

	topic := protocol.DnTopic(s.ID, protocol.KindCtrl)
	if ackMode == protocol.AckModeNone {
		return protocol.ControlAck{CmdID: cmdID, Phase: protocol.AckPhaseDone}, s.pub.Publish(ctx, topic, wire, opts)
	}

	return s.Ack.SendAndWait(ctx, cmdID, 400*time.Millisecond, 3, func() error {
		return s.pub.Publish(ctx, topic, wire, opts)
	})
}

func (s *Session) SendRequestKeyframe(ctx context.Context, reason string, lastOK uint32, includeAx bool) error {
	_, err := s.SendControl(ctx, protocol.CtrlRequestKeyframe, protocol.AckModeNone, nil, protocol.RequestKeyframe{
		Reason:        reason,
		LastOKFrameID: lastOK,
		IncludeAx:     includeAx,
	})
	return err
}

func (s *Session) SendRequestAxFull(ctx context.Context, reason string) error {
	_, err := s.SendControl(ctx, protocol.CtrlRequestAxFull, protocol.AckModeNone, nil, protocol.RequestAxFull{
		Reason: reason,
	})
	return err
}

// SendDownlinkAudio publishes a 20ms TTS audio chunk back to the client on :rt dn/audio (QoS 0).
func (s *Session) SendDownlinkAudio(ctx context.Context, hdr protocol.AudioHeader, pcmOrOpus []byte) error {
	if s.pub == nil {
		return fmt.Errorf("transport publisher not configured")
	}
	pkt, err := protocol.EncodeAudioPacket(hdr, pcmOrOpus)
	if err != nil {
		return err
	}
	return s.pub.Publish(ctx, protocol.DnTopic(s.ID, protocol.KindAudio), pkt, transport.PublishOptions{
		QoS:           0,
		MessageExpiry: 1,
	})
}

func (s *Session) maybeSendRateHint() {
	scr := s.Screen.Stats()
	aud := s.Audio.Stats()
	clk := s.Aligner.Clock()

	s.mu.Lock()
	gapDelta := scr.DeltaGaps - s.lastDeltaGap
	s.lastDeltaGap = scr.DeltaGaps
	s.mu.Unlock()

	if hint, ok := s.Adapt.Evaluate(clk.RTTMs, aud.LossRate, gapDelta); ok {
		_, _ = s.SendControl(s.ctx, protocol.CtrlRateHint, protocol.AckModeNone, nil, hint)
	}
}

// AlignedContext returns the current multimodal snapshot (frame + matching AX + state + audio stats).
func (s *Session) AlignedContext() AlignedContext {
	var framePtr *ReconstructedFrameMeta
	if fm, ok := s.Screen.CurrentMeta(); ok {
		framePtr = &fm
	}
	var axPtr *protocol.AxSnapshot
	if ax, ok := s.Ax.Latest(); ok {
		axPtr = &ax
	}
	s.mu.Lock()
	var stPtr *protocol.StateMeta
	if s.lastState != nil {
		cp := *s.lastState
		stPtr = &cp
	}
	s.mu.Unlock()

	return s.Aligner.Align(s.ID, framePtr, axPtr, stPtr, s.Audio.Stats())
}

func (s *Session) Snapshot() SessionSnapshot {
	s.mu.Lock()
	lanes := make(map[string]bool, len(s.lanesOnline))
	for k, v := range s.lanesOnline {
		lanes[k] = v
	}
	var stCopy *protocol.StateMeta
	if s.lastState != nil {
		cp := *s.lastState
		stCopy = &cp
	}
	lastAct := s.lastActivity
	s.mu.Unlock()

	return SessionSnapshot{
		SessionID:     s.ID,
		LanesOnline:   lanes,
		Audio:         s.Audio.Stats(),
		Screen:        s.Screen.Stats(),
		Ax:            s.Ax.Stats(),
		Ack:           s.Ack.Stats(),
		Clock:         s.Aligner.Clock(),
		StateMeta:     stCopy,
		DroppedScreen: s.droppedScreen.Load(),
		LastActivity:  lastAct,
	}
}
