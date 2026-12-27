package skymqtt_test

import (
	"bytes"
	"context"
	"image"
	"image/color"
	"io"
	"log/slog"
	"sync/atomic"
	"testing"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/client"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/session"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/transport"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/transport/mochi"
)

func startTestGateway(t *testing.T, token string, onCtrl session.InboundControlHandler) (*mochi.Broker, *session.Manager) {
	t.Helper()
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	mgr := session.NewManager(logger, onCtrl, nil)
	broker, err := mochi.NewBroker(mochi.Config{
		TCPAddr:   "127.0.0.1:0",
		TokenAuth: mochi.StaticTokenValidator(token),
		Logger:    logger,
	}, mgr)
	if err != nil {
		t.Fatalf("NewBroker failed: %v", err)
	}
	mgr.AttachTransport(broker)
	if err := broker.Start(context.Background()); err != nil {
		t.Fatalf("Broker.Start failed: %v", err)
	}
	t.Cleanup(func() {
		mgr.CloseAll()
		_ = broker.Close()
	})
	return broker, mgr
}

func makeSolidCanvas(w, h int, c color.RGBA) *image.RGBA {
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	paintRect(img, img.Bounds(), c)
	return img
}

func paintRect(img *image.RGBA, r image.Rectangle, c color.RGBA) {
	r = r.Intersect(img.Bounds())
	for y := r.Min.Y; y < r.Max.Y; y++ {
		for x := r.Min.X; x < r.Max.X; x++ {
			img.SetRGBA(x, y, c)
		}
	}
}

func waitUntil(t *testing.T, timeout time.Duration, desc string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for: %s", desc)
}

// TestDualLaneMultimodalEndToEnd verifies:
// - Dual-lane (:rt + :media) connection + ClockSync RTT
// - 20ms audio streaming with Topic Alias -> Go AudioJitterRing
// - Keyframe + multi-rect Deltaframe lossless pixel-exact canvas reconstruction
// - Zstd AX Full + Dedup + Patch merge
// - TimelineAligner matching screen frame_id with ax_rev
func TestDualLaneMultimodalEndToEnd(t *testing.T) {
	broker, mgr := startTestGateway(t, "secret-123", nil)

	cl := client.NewDualClient(client.Config{
		BrokerTCPAddr: broker.TCPAddr(),
		DeviceID:      "mac-test",
		SessionID:     "sess-e2e",
		Token:         "secret-123",
	})
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	if err := cl.Connect(ctx); err != nil {
		t.Fatalf("DualClient.Connect failed: %v", err)
	}
	defer func() { _ = cl.Close() }()

	// 1. ClockSync handshake
	rtt, ack, err := cl.ClockSync(ctx)
	if err != nil {
		t.Fatalf("ClockSync failed: %v", err)
	}
	if ack.Phase != protocol.AckPhaseDone || ack.ClockSyncReply == nil {
		t.Fatalf("unexpected clock sync ack: %+v", ack)
	}
	t.Logf("clock_sync RTT=%.2fms", rtt)

	// 2. Stream 12 x 20ms audio frames on :rt lane (Topic Alias active after frame #1)
	audioChunk := bytes.Repeat([]byte{0x42}, 640)
	for i := 0; i < 12; i++ {
		if _, err := cl.SendAudioFrame(ctx, protocol.AudioCodecPCM16, protocol.AudioFlagVADSpeech, 16000, 1, audioChunk); err != nil {
			t.Fatalf("SendAudioFrame #%d failed: %v", i, err)
		}
	}

	// 3. AX Full + Dedup skip + Patch update on :media lane
	axFull := protocol.AxSnapshot{
		Mode:          protocol.AxModeFull,
		RefFrameID:    1,
		FocusedNodeID: "input-1",
		ActiveURL:     "https://ohmydive.local",
		Nodes: []protocol.AxNode{
			{ID: "btn-1", Role: "AXButton", Title: "Run", ScreenRect: protocol.Rect{X: 10, Y: 10, W: 60, H: 24}},
			{ID: "input-1", Role: "AXTextField", Title: "Prompt", Value: "v1", ScreenRect: protocol.Rect{X: 80, Y: 10, W: 200, H: 24}},
		},
	}
	rev1, sent1, err := cl.SendAxSnapshot(ctx, axFull, false)
	if err != nil || !sent1 || rev1 != 1 {
		t.Fatalf("SendAxSnapshot full failed: rev=%d sent=%v err=%v", rev1, sent1, err)
	}
	// Identical AX must be deduplicated on client!
	revDup, sentDup, err := cl.SendAxSnapshot(ctx, axFull, false)
	if err != nil || sentDup || revDup != 1 {
		t.Fatalf("expected AX dedup skip: rev=%d sent=%v err=%v", revDup, sentDup, err)
	}
	// Patch update: update input-1 value and remove btn-1.
	rev2, sent2, err := cl.SendAxSnapshot(ctx, protocol.AxSnapshot{
		Mode:           protocol.AxModePatch,
		BaseAxRev:      1,
		RefFrameID:     2,
		FocusedNodeID:  "input-1",
		Nodes:          []protocol.AxNode{{ID: "input-1", Role: "AXTextField", Title: "Prompt", Value: "v2", ScreenRect: protocol.Rect{X: 80, Y: 10, W: 200, H: 24}}},
		DeletedNodeIDs: []string{"btn-1"},
	}, false)
	if err != nil || !sent2 || rev2 != 2 {
		t.Fatalf("SendAxSnapshot patch failed: rev=%d sent=%v err=%v", rev2, sent2, err)
	}

	// 4. Keyframe + Multi-Rect Deltaframe using lossless PNG codec to assert exact pixel equality.
	pol := client.DefaultCapturePolicy()
	pol.Codec = protocol.ScreenCodecPNG
	pol.MinInterval = 10 * time.Millisecond
	fsm := client.NewCaptureFSM(pol, cl.MonoMs, nil)
	defer fsm.Stop()

	canvas := makeSolidCanvas(256, 128, color.RGBA{20, 30, 40, 255})
	f1, ok := fsm.Submit(canvas, uint16(rev1), protocol.TriggerInit)
	if !ok || f1.Header.FrameType != protocol.FrameTypeKeyframe {
		t.Fatalf("expected initial Keyframe, got ok=%v hdr=%+v", ok, f1.Header)
	}
	if err := cl.SendScreenFrame(ctx, f1, true); err != nil {
		t.Fatalf("SendScreenFrame key failed: %v", err)
	}

	time.Sleep(15 * time.Millisecond)
	// Paint TWO disconnected dirty regions -> must emit a single Deltaframe with 2 rects!
	paintRect(canvas, image.Rect(16, 16, 48, 48), color.RGBA{255, 60, 80, 255})
	paintRect(canvas, image.Rect(192, 64, 224, 96), color.RGBA{40, 220, 120, 255})
	f2, ok := fsm.Submit(canvas, uint16(rev2), 0)
	if !ok || f2.Header.FrameType != protocol.FrameTypeDeltaframe || f2.Header.RectCount != 2 {
		t.Fatalf("expected 2-rect Deltaframe, got ok=%v hdr=%+v", ok, f2.Header)
	}
	if err := cl.SendScreenFrame(ctx, f2, false); err != nil {
		t.Fatalf("SendScreenFrame delta failed: %v", err)
	}

	// Also send lightweight StateMeta.
	if err := cl.SendStateMeta(ctx, protocol.StateMeta{
		RefFrameID:   f2.Header.FrameID,
		CurrentAxRev: rev2,
		AppName:      "Google Chrome",
		WindowTitle:  "Excalidraw",
	}); err != nil {
		t.Fatalf("SendStateMeta failed: %v", err)
	}

	sess, ok := mgr.Get("sess-e2e")
	if !ok {
		t.Fatalf("server session not found")
	}

	waitUntil(t, 2*time.Second, "all modalities received on server", func() bool {
		st := sess.Snapshot()
		return st.Audio.Received == 12 &&
			st.Screen.KeyframesApplied == 1 &&
			st.Screen.DeltaframesApplied == 1 &&
			st.Screen.DeltaRectsApplied == 2 &&
			st.Ax.CurrentAxRev == 2 &&
			st.Ax.NodeCount == 1 &&
			st.StateMeta != nil
	})

	// Verify pixel-exact canvas reconstruction after Keyframe + 2-rect Deltaframe!
	reconstructed, meta, ok := sess.Screen.SnapshotCopy()
	if !ok || meta.FrameID != 2 {
		t.Fatalf("expected reconstructed frame #2, got ok=%v meta=%+v", ok, meta)
	}
	if !bytes.Equal(reconstructed.Pix, canvas.Pix) {
		t.Fatalf("reconstructed canvas pixels differ from client canvas!")
	}

	// Verify TimelineAligner matches frame #2 with ax_rev #2.
	aligned := sess.AlignedContext()
	if !aligned.AxMatched || aligned.FrameMeta == nil || aligned.AxSnapshot == nil {
		t.Fatalf("expected aligned context with AxMatched=true, got %+v", aligned)
	}
	if aligned.AxSnapshot.Nodes[0].Value != "v2" {
		t.Fatalf("expected patched AX node value=v2, got %+v", aligned.AxSnapshot.Nodes)
	}

	// Verify SnapshotJPEG works on demand.
	jpg, _, err := sess.Screen.SnapshotJPEG(70)
	if err != nil || len(jpg) < 100 {
		t.Fatalf("SnapshotJPEG failed: len=%d err=%v", len(jpg), err)
	}
}

// TestDeltaframeLossRecoveryPLI verifies that dropping a Deltaframe on QoS 0
// triggers the server's PLI RequestKeyframe over :rt, and the client recovers
// the server's canvas pixel-for-pixel.
func TestDeltaframeLossRecoveryPLI(t *testing.T) {
	broker, mgr := startTestGateway(t, "", nil)

	var pliCount atomic.Int32
	var fsm *client.CaptureFSM
	var cl *client.DualClient

	cl = client.NewDualClient(client.Config{
		BrokerTCPAddr: broker.TCPAddr(),
		DeviceID:      "mac-pli",
		SessionID:     "sess-pli",
		OnReqKeyframe: func(req protocol.RequestKeyframe) {
			pliCount.Add(1)
			fsm.ForceKeyframe(protocol.TriggerDemand)
		},
	})

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := cl.Connect(ctx); err != nil {
		t.Fatalf("Connect failed: %v", err)
	}
	defer func() { _ = cl.Close() }()

	pol := client.DefaultCapturePolicy()
	pol.Codec = protocol.ScreenCodecPNG
	pol.MinInterval = 5 * time.Millisecond
	fsm = client.NewCaptureFSM(pol, cl.MonoMs, func(frame client.EncodedScreenFrame) {
		// Automatically send demand Keyframes triggered by PLI.
		if frame.Header.Trigger == protocol.TriggerDemand {
			_ = cl.SendScreenFrame(context.Background(), frame, false)
		}
	})
	defer fsm.Stop()

	// Frame 1: Keyframe -> delivered.
	canvas := makeSolidCanvas(160, 120, color.RGBA{10, 10, 10, 255})
	f1, _ := fsm.Submit(canvas, 1, protocol.TriggerInit)
	if err := cl.SendScreenFrame(ctx, f1, false); err != nil {
		t.Fatalf("send f1 failed: %v", err)
	}
	sess := mgr.GetOrCreate("sess-pli")
	waitUntil(t, 2*time.Second, "f1 applied", func() bool {
		return sess.Screen.Stats().CurrentFrameID == 1
	})

	// Frame 2: Deltaframe -> SIMULATED NETWORK DROP (do not send!).
	time.Sleep(10 * time.Millisecond)
	paintRect(canvas, image.Rect(0, 0, 32, 32), color.RGBA{255, 0, 0, 255})
	f2, ok := fsm.Submit(canvas, 1, 0)
	if !ok || f2.Header.FrameType != protocol.FrameTypeDeltaframe {
		t.Fatalf("expected f2 deltaframe")
	}
	_ = f2 // intentionally dropped

	// Frame 3: Deltaframe (depends on f2!) -> delivered -> server must detect gap & send PLI!
	time.Sleep(10 * time.Millisecond)
	paintRect(canvas, image.Rect(64, 64, 96, 96), color.RGBA{0, 255, 0, 255})
	f3, ok := fsm.Submit(canvas, 1, 0)
	if !ok || f3.Header.BaseFrameID != 2 {
		t.Fatalf("expected f3 depending on frame 2, got %+v", f3.Header)
	}
	if err := cl.SendScreenFrame(ctx, f3, false); err != nil {
		t.Fatalf("send f3 failed: %v", err)
	}

	// Server should detect delta_gap, emit PLI, receive Keyframe #4, and match latest canvas pixel-for-pixel!
	waitUntil(t, 2*time.Second, "PLI keyframe recovery", func() bool {
		st := sess.Screen.Stats()
		return st.DeltaGaps >= 1 && st.PLIRequestsSent >= 1 && st.KeyframesApplied >= 2 && pliCount.Load() >= 1
	})

	reconstructed, _, ok := sess.Screen.SnapshotCopy()
	if !ok || !bytes.Equal(reconstructed.Pix, canvas.Pix) {
		t.Fatalf("post-PLI reconstructed canvas did not recover to exact client state")
	}
}

// TestControlThreeClassAckIdempotencyAndPrecondition verifies:
// - Class 2 EXEC control with intermediate ACCEPTED -> terminal DONE
// - Idempotent dedup: duplicate cmd_id executes action strictly once
// - Precondition check rejects stale screen frame_id
func TestControlThreeClassAckIdempotencyAndPrecondition(t *testing.T) {
	broker, mgr := startTestGateway(t, "", nil)

	var execCount atomic.Int32
	var cl *client.DualClient
	cl = client.NewDualClient(client.Config{
		BrokerTCPAddr: broker.TCPAddr(),
		DeviceID:      "mac-ctrl",
		SessionID:     "sess-ctrl",
		OnControl: func(cmd protocol.ControlCommand) (protocol.ControlAck, bool) {
			if cmd.Type == protocol.CtrlGuiAction {
				// Emit intermediate ACCEPTED first, then simulate brief work.
				_ = cl.SendAck(context.Background(), protocol.ControlAck{
					CmdID: cmd.CmdID,
					Phase: protocol.AckPhaseAccepted,
				})
				time.Sleep(40 * time.Millisecond)
				execCount.Add(1)
				return protocol.ControlAck{
					CmdID:         cmd.CmdID,
					Phase:         protocol.AckPhaseDone,
					ResultFrameID: 43,
				}, true
			}
			return protocol.ControlAck{}, false
		},
	})

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := cl.Connect(ctx); err != nil {
		t.Fatalf("Connect failed: %v", err)
	}
	defer func() { _ = cl.Close() }()

	cl.SetCurrentScreenState(42, 7)
	sess := mgr.GetOrCreate("sess-ctrl")

	// 1. Valid precondition + Class 2 EXEC (ACCEPTED -> DONE).
	ack, err := sess.SendControl(ctx, protocol.CtrlGuiAction, protocol.AckModeExec,
		&protocol.Precondition{ExpectedFrameID: 42, MaxFrameDrift: 0, ExpectedWindowID: 7},
		protocol.GuiAction{ActionType: "click", Target: &protocol.Point{X: 100, Y: 200}, EmitPostFrame: true},
	)
	if err != nil {
		t.Fatalf("SendControl valid click failed: %v", err)
	}
	if ack.Phase != protocol.AckPhaseDone || ack.ResultFrameID != 43 {
		t.Fatalf("unexpected click ack: %+v", ack)
	}
	if sess.Ack.Stats().Accepted < 1 || execCount.Load() != 1 {
		t.Fatalf("expected ACCEPTED observed and execCount=1, got accepted=%d exec=%d",
			sess.Ack.Stats().Accepted, execCount.Load())
	}

	// 2. Stale precondition -> must be rejected without executing!
	staleAck, err := sess.SendControl(ctx, protocol.CtrlGuiAction, protocol.AckModeExec,
		&protocol.Precondition{ExpectedFrameID: 30, MaxFrameDrift: 2},
		protocol.GuiAction{ActionType: "click", Target: &protocol.Point{X: 10, Y: 10}},
	)
	if err != nil {
		t.Fatalf("SendControl stale check failed: %v", err)
	}
	if staleAck.Phase != protocol.AckPhaseStalePrecondition || staleAck.ErrorCode != "STALE_FRAME" {
		t.Fatalf("expected stale_precondition rejection, got %+v", staleAck)
	}
	if execCount.Load() != 1 {
		t.Fatalf("stale command must not execute; execCount=%d", execCount.Load())
	}

	// 3. Duplicate cmd_id redelivery simulation -> client dedup cache must NOT re-execute!
	rawDup := `{"cmd_id":"` + ack.CmdID + `","seq":99,"sent_mono_ms":1,"ack_mode":"exec","type":"gui_action","payload":{"action_type":"click"}}`
	if err := broker.Publish(ctx, protocol.DnTopic("sess-ctrl", protocol.KindCtrl), []byte(rawDup), transport.PublishOptions{QoS: 1}); err != nil {
		t.Fatalf("redeliver publish failed: %v", err)
	}
	time.Sleep(100 * time.Millisecond)
	if execCount.Load() != 1 {
		t.Fatalf("duplicate cmd_id executed twice! execCount=%d", execCount.Load())
	}
}

// TestCaptureFSMStaticZeroFPSAndTrailingSettle verifies event-driven capture rules:
// 0 fps when static, trailing-edge settle on rapid bursts, and automatic Keyframe on >38% area change.
func TestCaptureFSMStaticZeroFPSAndTrailingSettle(t *testing.T) {
	var emitted []client.EncodedScreenFrame
	pol := client.DefaultCapturePolicy()
	pol.Codec = protocol.ScreenCodecPNG
	pol.MinInterval = 80 * time.Millisecond
	pol.SettleDelay = 40 * time.Millisecond

	ch := make(chan client.EncodedScreenFrame, 10)
	fsm := client.NewCaptureFSM(pol, nil, func(f client.EncodedScreenFrame) {
		ch <- f
	})
	defer fsm.Stop()

	canvas := makeSolidCanvas(256, 128, color.RGBA{0, 0, 0, 255})
	// 1. Initial frame -> Keyframe.
	f1, ok := fsm.Submit(canvas, 1, protocol.TriggerInit)
	if !ok || f1.Header.FrameType != protocol.FrameTypeKeyframe {
		t.Fatalf("expected initial Keyframe")
	}
	emitted = append(emitted, <-ch)

	// 2. Identical frame after cooldown -> 0 fps (not emitted!).
	time.Sleep(90 * time.Millisecond)
	if _, ok := fsm.Submit(canvas, 1, 0); ok {
		t.Fatalf("static frame should not be emitted (must be 0 fps)")
	}

	// 3. Small dirty change -> immediate Deltaframe.
	paintRect(canvas, image.Rect(0, 0, 32, 32), color.RGBA{200, 100, 50, 255})
	f2, ok := fsm.Submit(canvas, 1, 0)
	if !ok || f2.Header.FrameType != protocol.FrameTypeDeltaframe {
		t.Fatalf("expected immediate Deltaframe, got ok=%v hdr=%+v", ok, f2.Header)
	}
	emitted = append(emitted, <-ch)

	// 4. Rapid change during cooldown -> deferred, then emitted as trailing-edge settle frame!
	paintRect(canvas, image.Rect(64, 0, 96, 32), color.RGBA{50, 200, 100, 255})
	if _, ok := fsm.Submit(canvas, 1, 0); ok {
		t.Fatalf("rapid frame during cooldown should defer to trailing settle")
	}
	select {
	case settle := <-ch:
		if settle.Header.Trigger != protocol.TriggerSettle || settle.Header.FrameType != protocol.FrameTypeDeltaframe {
			t.Fatalf("expected trailing settle Deltaframe, got %+v", settle.Header)
		}
		emitted = append(emitted, settle)
	case <-time.After(300 * time.Millisecond):
		t.Fatalf("trailing-edge settle frame never fired")
	}

	// 5. Large area change (>50% of screen) after cooldown -> automatic Keyframe fallback!
	time.Sleep(90 * time.Millisecond)
	paintRect(canvas, image.Rect(0, 0, 256, 96), color.RGBA{80, 90, 200, 255})
	f4, ok := fsm.Submit(canvas, 1, 0)
	if !ok || f4.Header.FrameType != protocol.FrameTypeKeyframe {
		t.Fatalf("expected auto Keyframe on >38%% dirty area, got ok=%v hdr=%+v", ok, f4.Header)
	}
	emitted = append(emitted, <-ch)

	if len(emitted) != 4 {
		t.Fatalf("expected 4 emitted frames, got %d", len(emitted))
	}
}

// TestDualLaneAntiHeadOfLineIsolation blasts bulk screen frames on :media while
// measuring control ACK & 20ms audio latency on :rt.
func TestDualLaneAntiHeadOfLineIsolation(t *testing.T) {
	broker, mgr := startTestGateway(t, "", nil)
	cl := client.NewDualClient(client.Config{
		BrokerTCPAddr: broker.TCPAddr(),
		DeviceID:      "mac-hol",
		SessionID:     "sess-hol",
	})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := cl.Connect(ctx); err != nil {
		t.Fatalf("Connect failed: %v", err)
	}
	defer func() { _ = cl.Close() }()

	// Blast 15 large ~80KB payloads on :media concurrently.
	bulkPayload := bytes.Repeat([]byte{0x7E}, 80*1024)
	doneBulk := make(chan struct{})
	go func() {
		defer close(doneBulk)
		for i := 0; i < 15; i++ {
			_ = cl.RawPublish(ctx, true, protocol.UpTopic("sess-hol", protocol.KindScreen), 0, bulkPayload)
			time.Sleep(10 * time.Millisecond)
		}
	}()

	// Measure 5 ClockSync control round-trips + 10 audio frames on :rt while :media is saturated.
	var maxRTT float64
	audioChunk := make([]byte, 640)
	for i := 0; i < 5; i++ {
		_, _ = cl.SendAudioFrame(ctx, protocol.AudioCodecPCM16, protocol.AudioFlagVADSpeech, 16000, 1, audioChunk)
		start := time.Now()
		_, _, err := cl.ClockSync(ctx)
		if err != nil {
			t.Fatalf("ClockSync on :rt failed during bulk load: %v", err)
		}
		elapsedMs := float64(time.Since(start).Microseconds()) / 1000.0
		if elapsedMs > maxRTT {
			maxRTT = elapsedMs
		}
		time.Sleep(20 * time.Millisecond)
	}
	<-doneBulk

	if maxRTT > 50 {
		t.Fatalf(":rt control latency exceeded 50ms under :media load: maxRTT=%.2fms", maxRTT)
	}
	t.Logf("anti-HoL verified: max :rt ctrl RTT under 15x80KB :media load = %.2f ms", maxRTT)

	sess := mgr.GetOrCreate("sess-hol")
	waitUntil(t, time.Second, "audio received on :rt", func() bool {
		return sess.Audio.Stats().Received == 5
	})
}

// TestSessionACLIsolation verifies a client for sess-A cannot inject into sess-B.
func TestSessionACLIsolation(t *testing.T) {
	broker, mgr := startTestGateway(t, "tok", nil)

	// Wrong token must fail connection.
	badCl := client.NewDualClient(client.Config{
		BrokerTCPAddr: broker.TCPAddr(),
		DeviceID:      "dev",
		SessionID:     "sess-A",
		Token:         "wrong-tok",
	})
	if err := badCl.Connect(context.Background()); err == nil {
		_ = badCl.Close()
		t.Fatalf("expected auth failure for wrong token")
	}

	clA := client.NewDualClient(client.Config{
		BrokerTCPAddr: broker.TCPAddr(),
		DeviceID:      "dev",
		SessionID:     "sess-A",
		Token:         "tok",
	})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := clA.Connect(ctx); err != nil {
		t.Fatalf("clA connect failed: %v", err)
	}
	defer func() { _ = clA.Close() }()

	// Attempt cross-session publish from sess-A into sess-B -> ACL hook must block it!
	_ = clA.RawPublish(ctx, false, protocol.UpTopic("sess-B", protocol.KindAudio), 0, make([]byte, 32))
	time.Sleep(80 * time.Millisecond)
	if _, exists := mgr.Get("sess-B"); exists {
		t.Fatalf("ACL violation: sess-A was able to publish to sess-B")
	}
}
