package main

import (
	"context"
	"flag"
	"fmt"
	"image"
	"image/color"
	"log"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/client"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
)

func main() {
	var (
		addr      = flag.String("addr", "127.0.0.1:1883", "Gateway MQTT TCP address")
		sessionID = flag.String("session", "demo-session", "Logical session ID")
		token     = flag.String("token", "", "Auth token")
		duration  = flag.Duration("duration", 5*time.Second, "Simulation duration")
	)
	flag.Parse()

	var fsm *client.CaptureFSM
	cl := client.NewDualClient(client.Config{
		BrokerTCPAddr: *addr,
		DeviceID:      "sim-mac",
		SessionID:     *sessionID,
		Token:         *token,
		OnReqKeyframe: func(req protocol.RequestKeyframe) {
			log.Printf("[client] PLI RequestKeyframe received: reason=%s last_ok=%d", req.Reason, req.LastOKFrameID)
			if fsm != nil {
				fsm.ForceKeyframe(protocol.TriggerDemand)
			}
		},
		OnRateHint: func(hint protocol.RateHint) {
			log.Printf("[client] RateHint received: fps=%d quality=%d width=%d", hint.TargetMaxFPS, hint.TargetQuality, hint.TargetMaxWidth)
		},
	})

	ctx, cancel := context.WithTimeout(context.Background(), *duration+5*time.Second)
	defer cancel()

	if err := cl.Connect(ctx); err != nil {
		log.Fatalf("connect failed: %v", err)
	}
	defer func() { _ = cl.Close() }()

	rtt, _, err := cl.ClockSync(ctx)
	if err != nil {
		log.Fatalf("clock_sync failed: %v", err)
	}
	log.Printf("[client] connected dual-lane (:rt + :media), clock_sync RTT=%.2f ms", rtt)

	fsm = client.NewCaptureFSM(client.DefaultCapturePolicy(), cl.MonoMs, func(frame client.EncodedScreenFrame) {
		kind := "KEY"
		if frame.Header.FrameType == protocol.FrameTypeDeltaframe {
			kind = fmt.Sprintf("DELTA(%d rects)", frame.Header.RectCount)
		}
		if err := cl.SendScreenFrame(context.Background(), frame, false); err != nil {
			log.Printf("[client] send screen error: %v", err)
			return
		}
		log.Printf("[client] sent frame #%d [%s] bytes=%d", frame.Header.FrameID, kind, len(frame.Wire))
	})
	defer fsm.Stop()

	// Send initial AX snapshot.
	axRev, _, err := cl.SendAxSnapshot(ctx, protocol.AxSnapshot{
		Mode:          protocol.AxModeFull,
		FocusedNodeID: "input-1",
		ActiveURL:     "https://excalidraw.com",
		Nodes: []protocol.AxNode{
			{ID: "btn-1", Role: "AXButton", Title: "Draw", ScreenRect: protocol.Rect{X: 20, Y: 20, W: 64, H: 32}},
			{ID: "input-1", Role: "AXTextField", Title: "Search", Value: "hello", ScreenRect: protocol.Rect{X: 120, Y: 20, W: 240, H: 32}},
		},
	}, true)
	if err != nil {
		log.Fatalf("send ax failed: %v", err)
	}

	// Prepare synthetic 640x360 desktop canvas.
	canvas := image.NewRGBA(image.Rect(0, 0, 640, 360))
	fillRect(canvas, canvas.Bounds(), color.RGBA{24, 28, 38, 255})
	fsm.Submit(canvas, uint16(axRev), protocol.TriggerInit)

	audioTicker := time.NewTicker(20 * time.Millisecond)
	screenTicker := time.NewTicker(220 * time.Millisecond)
	defer audioTicker.Stop()
	defer screenTicker.Stop()

	endAt := time.Now().Add(*duration)
	pcm20ms := make([]byte, 640) // 16kHz mono PCM16 20ms = 640 bytes
	step := 0
	for time.Now().Before(endAt) {
		select {
		case <-audioTicker.C:
			_, _ = cl.SendAudioFrame(ctx, protocol.AudioCodecPCM16, protocol.AudioFlagVADSpeech, 16000, 1, pcm20ms)
		case <-screenTicker.C:
			step++
			// Mutate a small 64x48 UI patch (simulating typing/cursor) -> triggers Deltaframe!
			x := (step * 40) % 540
			fillRect(canvas, image.Rect(x, 80, x+64, 128), color.RGBA{uint8((step * 53) % 255), 140, 230, 255})
			fsm.Submit(canvas, uint16(axRev), 0)
		}
	}
	log.Printf("[client] simulation complete")
}

func fillRect(img *image.RGBA, r image.Rectangle, c color.RGBA) {
	r = r.Intersect(img.Bounds())
	for y := r.Min.Y; y < r.Max.Y; y++ {
		for x := r.Min.X; x < r.Max.X; x++ {
			img.SetRGBA(x, y, c)
		}
	}
}
