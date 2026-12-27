package client

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/eclipse/paho.golang/paho"
	"github.com/google/uuid"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/session"
)

// Config configures a Dual-Lane MQTT v5 client (:rt Fast Lane + :media Bulk Lane).
type Config struct {
	BrokerTCPAddr string // e.g. "127.0.0.1:1883"
	DeviceID      string
	SessionID     string
	Token         string
	KeepAliveSec  uint16 // Default 10s
	SingleLane    bool   // Optional fallback to single connection
	OnControl     func(cmd protocol.ControlCommand) (protocol.ControlAck, bool)
	OnDownAudio   func(hdr protocol.AudioHeader, payload []byte)
	OnRateHint    func(hint protocol.RateHint)
	OnReqKeyframe func(req protocol.RequestKeyframe)
	OnReqAxFull   func(req protocol.RequestAxFull)
}

// DualClient connects to the Go MQTT v5 gateway using two isolated TCP connections:
//   - Conn A (:rt): TCP_NODELAY + 32KB send buffer -> 20ms audio + control/ACK + LWT
//   - Conn B (:media): screen Keyframe/Deltaframe + AX tree + state meta
type DualClient struct {
	cfg Config

	rtClient    *paho.Client
	rtConn      net.Conn
	mediaClient *paho.Client
	mediaConn   net.Conn

	startTime time.Time
	audioSeq  atomic.Uint32
	ctrlSeq   atomic.Uint64
	stateSeq  atomic.Uint64
	axRev     atomic.Uint32

	mu               sync.Mutex
	audioAliasBound  bool
	screenAliasBound bool
	downlinkAliases  map[uint16]string
	lastAxHash       uint64
	currentFrameID   uint32
	currentWindowID  uint32

	ackTracker *session.AckTracker
	dedup      *session.CmdDedupCache
}

func NewDualClient(cfg Config) *DualClient {
	if cfg.DeviceID == "" {
		cfg.DeviceID = "dev1"
	}
	if cfg.SessionID == "" {
		cfg.SessionID = uuid.NewString()
	}
	if cfg.KeepAliveSec == 0 {
		cfg.KeepAliveSec = 10
	}
	return &DualClient{
		cfg:             cfg,
		startTime:       time.Now(),
		downlinkAliases: make(map[uint16]string, 8),
		ackTracker:      session.NewAckTracker(),
		dedup:           session.NewCmdDedupCache(60 * time.Second),
	}
}

func (c *DualClient) MonoMs() uint64 {
	return uint64(time.Since(c.startTime).Milliseconds())
}

func (c *DualClient) SetCurrentScreenState(frameID, windowID uint32) {
	c.mu.Lock()
	c.currentFrameID = frameID
	c.currentWindowID = windowID
	c.mu.Unlock()
}

// Connect establishes the :rt lane (and :media lane unless SingleLane is set) and subscribes to dn/#.
func (c *DualClient) Connect(ctx context.Context) error {
	rtLane := "rt"
	if c.cfg.SingleLane {
		rtLane = "single"
	}
	rtCl, rtConn, err := c.dialLane(ctx, rtLane, true)
	if err != nil {
		return fmt.Errorf("connect %s lane: %w", rtLane, err)
	}
	c.rtClient = rtCl
	c.rtConn = rtConn

	// Subscribe to downlink control, ack, and audio on the :rt Fast Lane.
	dnFilter := fmt.Sprintf("%s/%s/dn/#", protocol.TopicPrefix, c.cfg.SessionID)
	subResp, err := c.rtClient.Subscribe(ctx, &paho.Subscribe{
		Subscriptions: []paho.SubscribeOptions{
			{Topic: dnFilter, QoS: 1},
		},
	})
	if err != nil {
		_ = c.Close()
		return fmt.Errorf("subscribe %s: %w", dnFilter, err)
	}
	if len(subResp.Reasons) > 0 && subResp.Reasons[0] >= 0x80 {
		_ = c.Close()
		return fmt.Errorf("subscribe rejected with reason=0x%02x", subResp.Reasons[0])
	}

	// Publish online presence on :rt.
	onlinePayload, _ := json.Marshal(protocol.PresenceEvent{State: "online", Lane: rtLane})
	_, _ = c.rtClient.Publish(ctx, &paho.Publish{
		Topic:   protocol.PresenceTopic(c.cfg.SessionID),
		QoS:     1,
		Retain:  true,
		Payload: onlinePayload,
	})

	if c.cfg.SingleLane {
		c.mediaClient = c.rtClient
		c.mediaConn = c.rtConn
		return nil
	}

	mediaCl, mediaConn, err := c.dialLane(ctx, "media", false)
	if err != nil {
		_ = c.Close()
		return fmt.Errorf("connect media lane: %w", err)
	}
	c.mediaClient = mediaCl
	c.mediaConn = mediaConn
	return nil
}

func (c *DualClient) dialLane(ctx context.Context, lane string, isRT bool) (*paho.Client, net.Conn, error) {
	dialer := &net.Dialer{Timeout: 5 * time.Second}
	conn, err := dialer.DialContext(ctx, "tcp", c.cfg.BrokerTCPAddr)
	if err != nil {
		return nil, nil, err
	}
	if tc, ok := conn.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
		if isRT {
			// Keep :rt send buffer tight so control/audio never bloat in kernel queue.
			_ = tc.SetWriteBuffer(32 * 1024)
		}
	}

	clientID := fmt.Sprintf("%s:%s:%s", c.cfg.DeviceID, c.cfg.SessionID, lane)
	clientCfg := paho.ClientConfig{
		ClientID: clientID,
		Conn:     conn,
	}
	if isRT {
		clientCfg.OnPublishReceived = []func(paho.PublishReceived) (bool, error){
			func(pr paho.PublishReceived) (bool, error) {
				c.handleDownlink(pr.Packet)
				return true, nil
			},
		}
	}

	cl := paho.NewClient(clientCfg)
	willPayload, _ := json.Marshal(protocol.PresenceEvent{
		State:  "offline",
		Lane:   lane,
		Reason: "ungraceful_lwt",
	})
	cp := &paho.Connect{
		KeepAlive:  c.cfg.KeepAliveSec,
		ClientID:   clientID,
		CleanStart: true,
		Username:   c.cfg.DeviceID,
		Password:   []byte(c.cfg.Token),
		Properties: &paho.ConnectProperties{
			TopicAliasMaximum: uint16Ptr(32),
		},
		WillMessage: &paho.WillMessage{
			Topic:   protocol.PresenceTopic(c.cfg.SessionID),
			QoS:     1,
			Retain:  true,
			Payload: willPayload,
		},
	}
	if c.cfg.Token != "" {
		cp.UsernameFlag = true
		cp.PasswordFlag = true
	}

	ack, err := cl.Connect(ctx, cp)
	if err != nil {
		_ = conn.Close()
		return nil, nil, err
	}
	if ack.ReasonCode != 0 {
		_ = conn.Close()
		return nil, nil, fmt.Errorf("mqtt connect refused reason=0x%02x", ack.ReasonCode)
	}
	return cl, conn, nil
}

func (c *DualClient) Close() error {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if c.mediaClient != nil && c.mediaClient != c.rtClient {
		_ = c.mediaClient.Disconnect(&paho.Disconnect{ReasonCode: 0})
		_ = c.mediaConn.Close()
	}
	if c.rtClient != nil {
		off, _ := json.Marshal(protocol.PresenceEvent{State: "offline", Lane: "rt", Reason: "graceful"})
		_, _ = c.rtClient.Publish(ctx, &paho.Publish{
			Topic:   protocol.PresenceTopic(c.cfg.SessionID),
			QoS:     0,
			Retain:  true,
			Payload: off,
		})
		_ = c.rtClient.Disconnect(&paho.Disconnect{ReasonCode: 0})
		_ = c.rtConn.Close()
	}
	return nil
}

// SendAudioFrame publishes one 20ms audio frame on the :rt Fast Lane using QoS 0 + MQTT v5 Topic Alias.
func (c *DualClient) SendAudioFrame(ctx context.Context, codec, flags uint8, sampleRate uint16, turnID uint16, raw []byte) (uint32, error) {
	seq := c.audioSeq.Add(1)
	wire, err := protocol.EncodeAudioPacket(protocol.AudioHeader{
		Codec:      codec,
		Flags:      flags,
		Seq:        seq,
		PtsMs:      c.MonoMs(),
		SampleRate: sampleRate,
		Channels:   1,
		FrameMs:    20,
		TurnID:     turnID,
	}, raw)
	if err != nil {
		return 0, err
	}

	c.mu.Lock()
	topic := protocol.UpTopic(c.cfg.SessionID, protocol.KindAudio)
	alias := protocol.AliasUpAudio
	if c.audioAliasBound {
		topic = "" // Topic Alias already registered on this connection: 0-byte topic string!
	} else {
		c.audioAliasBound = true
	}
	c.mu.Unlock()

	_, err = c.rtClient.Publish(ctx, &paho.Publish{
		Topic:   topic,
		QoS:     0,
		Payload: wire,
		Properties: &paho.PublishProperties{
			TopicAlias:    &alias,
			MessageExpiry: uint32Ptr(1),
		},
	})
	return seq, err
}

// SendScreenFrame publishes a Keyframe or Deltaframe on the :media Bulk Lane.
func (c *DualClient) SendScreenFrame(ctx context.Context, frame EncodedScreenFrame, keyframeQoS1 bool) error {
	qos := byte(0)
	if keyframeQoS1 && frame.Header.FrameType == protocol.FrameTypeKeyframe {
		qos = 1
	}
	c.mu.Lock()
	c.currentFrameID = frame.Header.FrameID
	topic := protocol.UpTopic(c.cfg.SessionID, protocol.KindScreen)
	alias := protocol.AliasUpScreen
	if c.screenAliasBound {
		topic = ""
	} else {
		c.screenAliasBound = true
	}
	c.mu.Unlock()

	_, err := c.mediaClient.Publish(ctx, &paho.Publish{
		Topic:   topic,
		QoS:     qos,
		Payload: frame.Wire,
		Properties: &paho.PublishProperties{
			TopicAlias:    &alias,
			MessageExpiry: uint32Ptr(2),
		},
	})
	return err
}

// SendStateMeta publishes lightweight window/focus/cursor telemetry on :media.
func (c *DualClient) SendStateMeta(ctx context.Context, st protocol.StateMeta) error {
	st.Seq = c.stateSeq.Add(1)
	if st.ClientMonoMs == 0 {
		st.ClientMonoMs = c.MonoMs()
	}
	b, err := json.Marshal(st)
	if err != nil {
		return err
	}
	_, err = c.mediaClient.Publish(ctx, &paho.Publish{
		Topic:   protocol.UpTopic(c.cfg.SessionID, protocol.KindMetaState),
		QoS:     0,
		Payload: b,
		Properties: &paho.PublishProperties{
			ContentType:   protocol.ContentTypeJSON,
			MessageExpiry: uint32Ptr(2),
		},
	})
	return err
}

// SendAxSnapshot deduplicates by ContentHash, compresses with Zstd, and publishes on :media.
// Returns (axRev, sent, err). If unchanged and !force, sent is false.
func (c *DualClient) SendAxSnapshot(ctx context.Context, snap protocol.AxSnapshot, force bool) (uint32, bool, error) {
	if snap.Mode == "" {
		snap.Mode = protocol.AxModeFull
	}
	if snap.ContentHash == 0 && snap.Mode == protocol.AxModeFull {
		snap.ContentHash = protocol.HashAxNodes(snap.Nodes, snap.FocusedNodeID, snap.ActiveURL)
	}

	c.mu.Lock()
	if !force && snap.Mode == protocol.AxModeFull && snap.ContentHash != 0 && snap.ContentHash == c.lastAxHash {
		rev := c.axRev.Load()
		c.mu.Unlock()
		return rev, false, nil
	}
	c.lastAxHash = snap.ContentHash
	c.mu.Unlock()

	if snap.AxRev == 0 {
		snap.AxRev = c.axRev.Add(1)
	} else {
		c.axRev.Store(snap.AxRev)
	}
	if snap.ClientMonoMs == 0 {
		snap.ClientMonoMs = c.MonoMs()
	}

	raw, err := json.Marshal(snap)
	if err != nil {
		return 0, false, err
	}
	comp := protocol.CompressZstd(raw)

	qos := byte(0)
	if snap.Mode == protocol.AxModeFull {
		qos = 1
	}
	_, err = c.mediaClient.Publish(ctx, &paho.Publish{
		Topic:   protocol.UpTopic(c.cfg.SessionID, protocol.KindMetaAx),
		QoS:     qos,
		Payload: comp,
		Properties: &paho.PublishProperties{
			ContentType:   protocol.ContentTypeJSONZstd,
			MessageExpiry: uint32Ptr(3),
		},
	})
	return snap.AxRev, err == nil, err
}

// SendControl publishes a client -> server control command on :rt and optionally waits for dn/ctrl/ack.
func (c *DualClient) SendControl(ctx context.Context, ctrlType protocol.ControlType, ackMode protocol.AckMode, payload any) (protocol.ControlAck, error) {
	var rawPayload json.RawMessage
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			return protocol.ControlAck{}, err
		}
		rawPayload = b
	}
	cmdID := uuid.NewString()
	cmd := protocol.ControlCommand{
		CmdID:      cmdID,
		Seq:        c.ctrlSeq.Add(1),
		SentMonoMs: c.MonoMs(),
		DeadlineMs: 5000,
		AckMode:    ackMode,
		Type:       ctrlType,
		Payload:    rawPayload,
	}
	wire, err := json.Marshal(cmd)
	if err != nil {
		return protocol.ControlAck{}, err
	}
	qos := byte(0)
	if ackMode != protocol.AckModeNone {
		qos = 1
	}
	pub := &paho.Publish{
		Topic:   protocol.UpTopic(c.cfg.SessionID, protocol.KindCtrl),
		QoS:     qos,
		Payload: wire,
		Properties: &paho.PublishProperties{
			ContentType:     protocol.ContentTypeJSON,
			ResponseTopic:   protocol.DnTopic(c.cfg.SessionID, protocol.KindCtrlAck),
			CorrelationData: []byte(cmdID),
		},
	}
	if ackMode == protocol.AckModeNone {
		_, err = c.rtClient.Publish(ctx, pub)
		return protocol.ControlAck{CmdID: cmdID, Phase: protocol.AckPhaseDone}, err
	}
	return c.ackTracker.SendAndWait(ctx, cmdID, 400*time.Millisecond, 3, func() error {
		_, err := c.rtClient.Publish(ctx, pub)
		return err
	})
}

// ClockSync runs the NTP-style 3-timestamp handshake and returns RTT (ms).
func (c *DualClient) ClockSync(ctx context.Context) (rttMs float64, ack protocol.ControlAck, err error) {
	t1 := c.MonoMs()
	ack, err = c.SendControl(ctx, protocol.CtrlClockSync, protocol.AckModeRecv, protocol.ClockSync{
		ClientT1Ms: t1,
	})
	if err != nil {
		return 0, ack, err
	}
	t4 := c.MonoMs()
	if ack.ClockSyncReply == nil {
		return float64(t4 - t1), ack, nil
	}
	cs := ack.ClockSyncReply
	rtt := float64(int64(t4-t1) - int64(cs.ServerT3Ms-cs.ServerT2Ms))
	if rtt < 0 {
		rtt = 0
	}
	return rtt, ack, nil
}

// SendAck publishes an explicit ControlAck to v1/s/{sid}/up/ctrl/ack (used for intermediate ACCEPTED or custom handlers).
func (c *DualClient) SendAck(ctx context.Context, ack protocol.ControlAck) error {
	b, err := json.Marshal(ack)
	if err != nil {
		return err
	}
	_, err = c.rtClient.Publish(ctx, &paho.Publish{
		Topic:   protocol.UpTopic(c.cfg.SessionID, protocol.KindCtrlAck),
		QoS:     1,
		Payload: b,
		Properties: &paho.PublishProperties{
			ContentType:     protocol.ContentTypeJSON,
			CorrelationData: []byte(ack.CmdID),
			MessageExpiry:   uint32Ptr(10),
		},
	})
	return err
}

func (c *DualClient) handleDownlink(pk *paho.Publish) {
	topic := pk.Topic
	if pk.Properties != nil && pk.Properties.TopicAlias != nil && *pk.Properties.TopicAlias > 0 {
		alias := *pk.Properties.TopicAlias
		c.mu.Lock()
		if topic != "" {
			c.downlinkAliases[alias] = topic
		} else if resolved, ok := c.downlinkAliases[alias]; ok {
			topic = resolved
		}
		c.mu.Unlock()
	}
	parsed, ok := protocol.ParseTopic(topic)
	if !ok || parsed.Direction != "dn" {
		return
	}
	switch parsed.Kind {
	case protocol.KindCtrlAck:
		var ack protocol.ControlAck
		if err := json.Unmarshal(pk.Payload, &ack); err == nil {
			c.ackTracker.Resolve(ack)
		}
	case protocol.KindAudio:
		if c.cfg.OnDownAudio != nil {
			if hdr, payload, err := protocol.DecodeAudioPacket(pk.Payload); err == nil {
				c.cfg.OnDownAudio(hdr, payload)
			}
		}
	case protocol.KindCtrl:
		var cmd protocol.ControlCommand
		if err := json.Unmarshal(pk.Payload, &cmd); err != nil {
			return
		}
		go c.dispatchServerControl(cmd)
	}
}

func (c *DualClient) dispatchServerControl(cmd protocol.ControlCommand) {
	recvMs := c.MonoMs()

	// Idempotency dedup: prevent double-execution if MQTT QoS 1 redelivers cmd_id.
	if cmd.CmdID != "" && cmd.AckMode != protocol.AckModeNone {
		if cached, hit := c.dedup.Lookup(cmd.CmdID); hit {
			cached.Phase = protocol.AckPhaseDuplicate
			_ = c.SendAck(context.Background(), cached)
			return
		}
	}

	// Precondition check (guards against clicking on a stale screen/window).
	if cmd.Precondition != nil {
		c.mu.Lock()
		curFrame := c.currentFrameID
		curWin := c.currentWindowID
		c.mu.Unlock()

		if cmd.Precondition.ExpectedFrameID != 0 {
			drift := uint32(0)
			if curFrame > cmd.Precondition.ExpectedFrameID {
				drift = curFrame - cmd.Precondition.ExpectedFrameID
			} else {
				drift = cmd.Precondition.ExpectedFrameID - curFrame
			}
			if drift > cmd.Precondition.MaxFrameDrift {
				ack := protocol.ControlAck{
					CmdID:           cmd.CmdID,
					Phase:           protocol.AckPhaseStalePrecondition,
					ReceivedMonoMs:  recvMs,
					CompletedMonoMs: c.MonoMs(),
					ResultFrameID:   curFrame,
					ErrorCode:       "STALE_FRAME",
					ErrorMessage:    fmt.Sprintf("expected frame %d (drift<=%d), current=%d", cmd.Precondition.ExpectedFrameID, cmd.Precondition.MaxFrameDrift, curFrame),
				}
				c.dedup.Record(cmd.CmdID, ack)
				if cmd.AckMode != protocol.AckModeNone {
					_ = c.SendAck(context.Background(), ack)
				}
				return
			}
		}
		if cmd.Precondition.ExpectedWindowID != 0 && curWin != 0 && curWin != cmd.Precondition.ExpectedWindowID {
			ack := protocol.ControlAck{
				CmdID:           cmd.CmdID,
				Phase:           protocol.AckPhaseStalePrecondition,
				ReceivedMonoMs:  recvMs,
				CompletedMonoMs: c.MonoMs(),
				ErrorCode:       "STALE_WINDOW",
				ErrorMessage:    fmt.Sprintf("expected window %d, current=%d", cmd.Precondition.ExpectedWindowID, curWin),
			}
			c.dedup.Record(cmd.CmdID, ack)
			if cmd.AckMode != protocol.AckModeNone {
				_ = c.SendAck(context.Background(), ack)
			}
			return
		}
	}

	// Built-in system directives.
	switch cmd.Type {
	case protocol.CtrlRequestKeyframe:
		var req protocol.RequestKeyframe
		if err := json.Unmarshal(cmd.Payload, &req); err == nil && c.cfg.OnReqKeyframe != nil {
			c.cfg.OnReqKeyframe(req)
		}
	case protocol.CtrlRequestAxFull:
		var req protocol.RequestAxFull
		if err := json.Unmarshal(cmd.Payload, &req); err == nil && c.cfg.OnReqAxFull != nil {
			c.cfg.OnReqAxFull(req)
		}
	case protocol.CtrlRateHint:
		var hint protocol.RateHint
		if err := json.Unmarshal(cmd.Payload, &hint); err == nil && c.cfg.OnRateHint != nil {
			c.cfg.OnRateHint(hint)
		}
	}

	var ack protocol.ControlAck
	if c.cfg.OnControl != nil {
		if customAck, ok := c.cfg.OnControl(cmd); ok {
			ack = customAck
		}
	}
	if ack.CmdID == "" {
		ack.CmdID = cmd.CmdID
	}
	if ack.Phase == "" {
		ack.Phase = protocol.AckPhaseDone
	}
	if ack.ReceivedMonoMs == 0 {
		ack.ReceivedMonoMs = recvMs
	}
	if ack.CompletedMonoMs == 0 {
		ack.CompletedMonoMs = c.MonoMs()
	}
	if ack.CompletedMonoMs >= ack.ReceivedMonoMs {
		ack.ExecLatencyMs = uint32(ack.CompletedMonoMs - ack.ReceivedMonoMs)
	}

	if cmd.AckMode != protocol.AckModeNone && cmd.CmdID != "" {
		c.dedup.Record(cmd.CmdID, ack)
		_ = c.SendAck(context.Background(), ack)
	}
}

// RawPublishForTest exposes low-level publish on the :rt or :media connection (used for ACL & loss tests).
func (c *DualClient) RawPublish(ctx context.Context, useMedia bool, topic string, qos byte, payload []byte) error {
	cl := c.rtClient
	if useMedia {
		cl = c.mediaClient
	}
	if cl == nil {
		return errors.New("client not connected")
	}
	_, err := cl.Publish(ctx, &paho.Publish{
		Topic:   topic,
		QoS:     qos,
		Payload: payload,
	})
	return err
}

func uint16Ptr(v uint16) *uint16 { return &v }
func uint32Ptr(v uint32) *uint32 { return &v }
