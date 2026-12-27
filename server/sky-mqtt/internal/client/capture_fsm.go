package client

import (
	"bytes"
	"image"
	"image/jpeg"
	"image/png"
	"sync"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
)

// CapturePolicy tunes the event-driven (~5fps cap) Keyframe + Deltaframe state machine.
type CapturePolicy struct {
	MinInterval           time.Duration // Default 200ms (~5fps max)
	SettleDelay           time.Duration // Default 100ms trailing-edge settle
	TileSize              int           // Pixel tile grid for dirty rect detection (default 32)
	PixelDeltaThreshold   uint8         // Per-channel diff threshold to mark pixel changed (default 20)
	ChangeRatioThreshold  float64       // Minimum changed tile ratio to emit frame (default 0.005)
	KeyframeAreaThreshold float64       // Dirty area ratio above which we emit full Keyframe (default 0.38)
	MaxDeltaChain         int           // Periodic Keyframe after N consecutive Deltaframes (default 30)
	MaxDeltaRects         int           // Fallback to Keyframe if merged dirty rects exceed N (default 8)
	Codec                 uint8         // protocol.ScreenCodecJPEG or ScreenCodecPNG
	JPEGQuality           int           // Default 65
	AnchorToKeyframe      bool          // High-loss mode: anchor deltas to last Keyframe instead of previous frame
}

func DefaultCapturePolicy() CapturePolicy {
	return CapturePolicy{
		MinInterval:           200 * time.Millisecond,
		SettleDelay:           100 * time.Millisecond,
		TileSize:              32,
		PixelDeltaThreshold:   20,
		ChangeRatioThreshold:  0.004,
		KeyframeAreaThreshold: 0.38,
		MaxDeltaChain:         30,
		MaxDeltaRects:         8,
		Codec:                 protocol.ScreenCodecJPEG,
		JPEGQuality:           65,
	}
}

// EncodedScreenFrame is ready to send over the MQTT :media lane.
type EncodedScreenFrame struct {
	Header protocol.ScreenHeader
	Wire   []byte
}

// CaptureFSM implements the event-driven variable-FPS screen capture state machine:
//   - Emits 0 fps when screen is static
//   - Emits immediately on meaningful visual change when dt >= MinInterval
//   - Arms trailing-edge settle timer when rapid changes occur during cooldown
//   - Automatically switches between Keyframe and multi-rect Deltaframe
//   - Honors forced Keyframes (init, PLI request_keyframe, action_post)
type CaptureFSM struct {
	mu           sync.Mutex
	policy       CapturePolicy
	prevSent     *image.RGBA
	keyframeImg  *image.RGBA
	lastSentAt   time.Time
	frameID      uint32
	keyframeID   uint32
	deltaChain   int
	forceKeyNext bool
	forceTrigger uint8

	pendingImg   *image.RGBA
	pendingAxRev uint16
	settleTimer  *time.Timer
	onEmit       func(EncodedScreenFrame)
	clockFn      func() uint64
}

func NewCaptureFSM(policy CapturePolicy, clockFn func() uint64, onEmit func(EncodedScreenFrame)) *CaptureFSM {
	if policy.TileSize <= 0 {
		policy = DefaultCapturePolicy()
	}
	if clockFn == nil {
		start := time.Now()
		clockFn = func() uint64 { return uint64(time.Since(start).Milliseconds()) }
	}
	return &CaptureFSM{
		policy:       policy,
		forceKeyNext: true,
		forceTrigger: protocol.TriggerInit,
		onEmit:       onEmit,
		clockFn:      clockFn,
	}
}

func (f *CaptureFSM) Stop() {
	f.mu.Lock()
	if f.settleTimer != nil {
		f.settleTimer.Stop()
		f.settleTimer = nil
	}
	f.mu.Unlock()
}

func (f *CaptureFSM) UpdatePolicy(p CapturePolicy) {
	f.mu.Lock()
	f.policy = p
	f.mu.Unlock()
}

// ForceKeyframe marks the next frame (or immediately re-emits the latest image if available) as a Keyframe.
func (f *CaptureFSM) ForceKeyframe(trigger uint8) {
	f.mu.Lock()
	f.forceKeyNext = true
	f.forceTrigger = trigger
	img := f.pendingImg
	if img == nil {
		img = f.prevSent
	}
	axRev := f.pendingAxRev
	f.mu.Unlock()

	if img != nil && trigger == protocol.TriggerDemand {
		_, _ = f.Submit(img, axRev, trigger)
	}
}

// Submit feeds a new raw screen image into the event-driven capture FSM.
// Returns (frame, true) if emitted synchronously, or (zero, false) if static or deferred to settle timer.
func (f *CaptureFSM) Submit(img *image.RGBA, axRevHint uint16, explicitTrigger uint8) (EncodedScreenFrame, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()

	if img == nil {
		return EncodedScreenFrame{}, false
	}

	now := time.Now()
	forced := f.forceKeyNext || explicitTrigger == protocol.TriggerActionPost || explicitTrigger == protocol.TriggerDemand || explicitTrigger == protocol.TriggerInit

	// Check if resolution changed -> must emit Keyframe.
	dimChanged := f.prevSent == nil || f.prevSent.Bounds().Dx() != img.Bounds().Dx() || f.prevSent.Bounds().Dy() != img.Bounds().Dy()
	if dimChanged {
		forced = true
	}

	var dirtyRects []image.Rectangle
	var dirtyRatio float64
	if !dimChanged {
		ref := f.prevSent
		if f.policy.AnchorToKeyframe && f.keyframeImg != nil {
			ref = f.keyframeImg
		}
		dirtyRects, dirtyRatio = detectDirtyRects(ref, img, f.policy.TileSize, f.policy.PixelDeltaThreshold)
		if !forced && (len(dirtyRects) == 0 || dirtyRatio < f.policy.ChangeRatioThreshold) {
			// Screen is static: 0 fps!
			return EncodedScreenFrame{}, false
		}
	}

	// Rate-cap cooldown check (bypassed for forced frames like Init / PLI / ActionPost).
	if !forced && !f.lastSentAt.IsZero() && now.Sub(f.lastSentAt) < f.policy.MinInterval {
		f.pendingImg = cloneRGBA(img)
		f.pendingAxRev = axRevHint
		wait := f.policy.MinInterval - now.Sub(f.lastSentAt)
		if wait < f.policy.SettleDelay {
			wait = f.policy.SettleDelay
		}
		if f.settleTimer == nil {
			f.settleTimer = time.AfterFunc(wait, f.emitTrailingSettle)
		} else {
			f.settleTimer.Reset(wait)
		}
		return EncodedScreenFrame{}, false
	}

	if f.settleTimer != nil {
		f.settleTimer.Stop()
		f.settleTimer = nil
	}
	f.pendingImg = nil

	trigger := explicitTrigger
	if trigger == 0 {
		if f.forceKeyNext && f.forceTrigger != 0 {
			trigger = f.forceTrigger
		} else {
			trigger = protocol.TriggerDirty
		}
	}

	frame, err := f.encodeFrameLocked(img, dirtyRects, dirtyRatio, axRevHint, trigger, forced || dimChanged)
	if err != nil {
		return EncodedScreenFrame{}, false
	}
	f.lastSentAt = now
	if f.onEmit != nil {
		go f.onEmit(frame)
	}
	return frame, true
}

func (f *CaptureFSM) emitTrailingSettle() {
	f.mu.Lock()
	img := f.pendingImg
	axRev := f.pendingAxRev
	f.pendingImg = nil
	f.settleTimer = nil
	f.mu.Unlock()
	if img != nil {
		_, _ = f.Submit(img, axRev, protocol.TriggerSettle)
	}
}

func (f *CaptureFSM) encodeFrameLocked(
	img *image.RGBA,
	dirtyRects []image.Rectangle,
	dirtyRatio float64,
	axRevHint uint16,
	trigger uint8,
	mustKey bool,
) (EncodedScreenFrame, error) {
	f.frameID++
	fid := f.frameID
	b := img.Bounds()
	w, h := uint16(b.Dx()), uint16(b.Dy())

	useKey := mustKey ||
		f.prevSent == nil ||
		len(dirtyRects) == 0 ||
		dirtyRatio >= f.policy.KeyframeAreaThreshold ||
		len(dirtyRects) > f.policy.MaxDeltaRects ||
		f.deltaChain >= f.policy.MaxDeltaChain

	var hdr protocol.ScreenHeader
	var wire []byte
	var err error

	if useKey {
		imgBytes, encErr := encodeImage(f.policy.Codec, img, f.policy.JPEGQuality)
		if encErr != nil {
			return EncodedScreenFrame{}, encErr
		}
		hdr = protocol.ScreenHeader{
			FrameType:  protocol.FrameTypeKeyframe,
			Codec:      f.policy.Codec,
			Trigger:    trigger,
			FrameID:    fid,
			KeyframeID: fid,
			CaptureMs:  f.clockFn(),
			FullW:      w,
			FullH:      h,
			AxRevHint:  axRevHint,
		}
		wire, err = protocol.EncodeKeyframePacket(hdr, imgBytes)
		if err != nil {
			return EncodedScreenFrame{}, err
		}
		f.keyframeID = fid
		f.keyframeImg = cloneRGBA(img)
		f.deltaChain = 0
		f.forceKeyNext = false
		f.forceTrigger = 0
	} else {
		baseID := fid - 1
		if f.policy.AnchorToKeyframe {
			baseID = f.keyframeID
		}
		deltaRects := make([]protocol.DeltaRect, 0, len(dirtyRects))
		for _, r := range dirtyRects {
			sub := img.SubImage(r)
			subBytes, encErr := encodeImage(f.policy.Codec, sub, f.policy.JPEGQuality)
			if encErr != nil {
				return EncodedScreenFrame{}, encErr
			}
			deltaRects = append(deltaRects, protocol.DeltaRect{
				X:    uint16(r.Min.X),
				Y:    uint16(r.Min.Y),
				W:    uint16(r.Dx()),
				H:    uint16(r.Dy()),
				Data: subBytes,
			})
		}
		hdr = protocol.ScreenHeader{
			FrameType:   protocol.FrameTypeDeltaframe,
			Codec:       f.policy.Codec,
			Trigger:     trigger,
			RectCount:   uint8(len(deltaRects)),
			FrameID:     fid,
			BaseFrameID: baseID,
			KeyframeID:  f.keyframeID,
			CaptureMs:   f.clockFn(),
			FullW:       w,
			FullH:       h,
			AxRevHint:   axRevHint,
		}
		wire, err = protocol.EncodeDeltaframePacket(hdr, deltaRects)
		if err != nil {
			return EncodedScreenFrame{}, err
		}
		f.deltaChain++
	}

	f.prevSent = cloneRGBA(img)
	return EncodedScreenFrame{Header: hdr, Wire: wire}, nil
}

// detectDirtyRects scans a tile grid (e.g. 32x32) and merges adjacent changed tiles into compact bounding rects.
func detectDirtyRects(prev, curr *image.RGBA, tileSize int, threshold uint8) ([]image.Rectangle, float64) {
	b := curr.Bounds()
	w, h := b.Dx(), b.Dy()
	if w == 0 || h == 0 {
		return nil, 0
	}
	cols := (w + tileSize - 1) / tileSize
	rows := (h + tileSize - 1) / tileSize
	dirty := make([]bool, cols*rows)
	dirtyCount := 0

	for ty := 0; ty < rows; ty++ {
		y0 := ty * tileSize
		y1 := min(h, y0+tileSize)
		for tx := 0; tx < cols; tx++ {
			x0 := tx * tileSize
			x1 := min(w, x0+tileSize)
			if tileChanged(prev, curr, x0, y0, x1, y1, threshold) {
				dirty[ty*cols+tx] = true
				dirtyCount++
			}
		}
	}

	if dirtyCount == 0 {
		return nil, 0
	}

	// Connected-component flood fill on tile grid to merge adjacent dirty tiles into separate bounding boxes.
	visited := make([]bool, cols*rows)
	var rects []image.Rectangle
	queue := make([]int, 0, dirtyCount)

	for idx := 0; idx < cols*rows; idx++ {
		if !dirty[idx] || visited[idx] {
			continue
		}
		visited[idx] = true
		queue = queue[:0]
		queue = append(queue, idx)
		minTX, maxTX := idx%cols, idx%cols
		minTY, maxTY := idx/cols, idx/cols

		for len(queue) > 0 {
			cur := queue[0]
			queue = queue[1:]
			cx, cy := cur%cols, cur/cols
			if cx < minTX {
				minTX = cx
			}
			if cx > maxTX {
				maxTX = cx
			}
			if cy < minTY {
				minTY = cy
			}
			if cy > maxTY {
				maxTY = cy
			}
			neighbors := [4][2]int{{cx - 1, cy}, {cx + 1, cy}, {cx, cy - 1}, {cx, cy + 1}}
			for _, nb := range neighbors {
				nx, ny := nb[0], nb[1]
				if nx >= 0 && nx < cols && ny >= 0 && ny < rows {
					nidx := ny*cols + nx
					if dirty[nidx] && !visited[nidx] {
						visited[nidx] = true
						queue = append(queue, nidx)
					}
				}
			}
		}

		r := image.Rect(
			minTX*tileSize,
			minTY*tileSize,
			min(w, (maxTX+1)*tileSize),
			min(h, (maxTY+1)*tileSize),
		)
		rects = append(rects, r)
	}

	totalArea := float64(w * h)
	dirtyArea := 0.0
	for _, r := range rects {
		dirtyArea += float64(r.Dx() * r.Dy())
	}
	return rects, dirtyArea / totalArea
}

func tileChanged(prev, curr *image.RGBA, x0, y0, x1, y1 int, threshold uint8) bool {
	// Stride by 2 pixels for fast scanning while catching fine UI text/cursor changes.
	th := int(threshold)
	for y := y0; y < y1; y += 2 {
		pRow := y * prev.Stride
		cRow := y * curr.Stride
		for x := x0; x < x1; x += 2 {
			po := pRow + x*4
			co := cRow + x*4
			dr := int(prev.Pix[po]) - int(curr.Pix[co])
			if dr < 0 {
				dr = -dr
			}
			dg := int(prev.Pix[po+1]) - int(curr.Pix[co+1])
			if dg < 0 {
				dg = -dg
			}
			db := int(prev.Pix[po+2]) - int(curr.Pix[co+2])
			if db < 0 {
				db = -db
			}
			if dr > th || dg > th || db > th {
				return true
			}
		}
	}
	return false
}

func encodeImage(codec uint8, img image.Image, quality int) ([]byte, error) {
	var buf bytes.Buffer
	if codec == protocol.ScreenCodecPNG {
		if err := png.Encode(&buf, img); err != nil {
			return nil, err
		}
		return buf.Bytes(), nil
	}
	if quality <= 0 || quality > 100 {
		quality = 65
	}
	if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: quality}); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func cloneRGBA(src *image.RGBA) *image.RGBA {
	cp := image.NewRGBA(src.Bounds())
	copy(cp.Pix, src.Pix)
	return cp
}
