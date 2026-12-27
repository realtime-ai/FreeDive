package session

import (
	"bytes"
	"errors"
	"fmt"
	"image"
	"image/draw"
	"image/jpeg"
	"image/png"
	"sync"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
)

var ErrDeltaGap = errors.New("screen: deltaframe base_frame_id mismatch; keyframe requested")

// ReconstructedFrameMeta captures lightweight metadata of a reconstructed canvas state.
type ReconstructedFrameMeta struct {
	FrameID     uint32    `json:"frame_id"`
	KeyframeID  uint32    `json:"keyframe_id"`
	FrameType   uint8     `json:"frame_type"`
	Trigger     uint8     `json:"trigger"`
	RectCount   uint8     `json:"rect_count"`
	CaptureMs   uint64    `json:"capture_ms"`
	AxRevHint   uint16    `json:"ax_rev_hint"`
	Width       int       `json:"width"`
	Height      int       `json:"height"`
	WireBytes   int       `json:"wire_bytes"`
	AppliedAt   time.Time `json:"applied_at"`
}

type ScreenStats struct {
	KeyframesApplied   uint64 `json:"keyframes_applied"`
	DeltaframesApplied uint64 `json:"deltaframes_applied"`
	DeltaRectsApplied  uint64 `json:"delta_rects_applied"`
	DeltaGaps          uint64 `json:"delta_gaps"`
	PLIRequestsSent    uint64 `json:"pli_requests_sent"`
	DecodeErrors       uint64 `json:"decode_errors"`
	CurrentFrameID     uint32 `json:"current_frame_id"`
	CurrentKeyframeID  uint32 `json:"current_keyframe_id"`
	TotalWireBytes     uint64 `json:"total_wire_bytes"`
}

// FrameReconstructor maintains a per-session in-memory *image.RGBA canvas,
// applying Keyframes and multi-rect Deltaframes with sub-millisecond draw.Draw compositing
// and throttled PLI (RequestKeyframe) recovery on QoS 0 delta loss.
type FrameReconstructor struct {
	mu           sync.Mutex
	canvas       *image.RGBA
	currentMeta  ReconstructedFrameMeta
	keyframeID   uint32
	pliCooldown  time.Duration
	lastPLIAt    time.Time
	requestKeyFn func(reason string, lastOKFrameID uint32)
	stats        ScreenStats

	// Bounded ring of recent frame metadata for precondition/timeline lookup.
	recent []ReconstructedFrameMeta
}

func NewFrameReconstructor(pliCooldown time.Duration, requestKeyFn func(reason string, lastOKFrameID uint32)) *FrameReconstructor {
	if pliCooldown <= 0 {
		pliCooldown = 200 * time.Millisecond
	}
	return &FrameReconstructor{
		pliCooldown:  pliCooldown,
		requestKeyFn: requestKeyFn,
		recent:       make([]ReconstructedFrameMeta, 0, 32),
	}
}

// Apply decodes a Keyframe or Deltaframe packet and composites it onto the session canvas.
func (r *FrameReconstructor) Apply(h protocol.ScreenHeader, payload []byte) (ReconstructedFrameMeta, error) {
	r.mu.Lock()
	defer r.mu.Unlock()

	r.stats.TotalWireBytes += uint64(protocol.ScreenHeaderLen + len(payload))

	if h.FrameType == protocol.FrameTypeKeyframe {
		img, err := decodeImage(h.Codec, payload)
		if err != nil {
			r.stats.DecodeErrors++
			return ReconstructedFrameMeta{}, fmt.Errorf("decode keyframe %d: %w", h.FrameID, err)
		}
		b := img.Bounds()
		w, hpx := b.Dx(), b.Dy()
		if r.canvas == nil || r.canvas.Bounds().Dx() != w || r.canvas.Bounds().Dy() != hpx {
			r.canvas = image.NewRGBA(image.Rect(0, 0, w, hpx))
		}
		draw.Draw(r.canvas, r.canvas.Bounds(), img, b.Min, draw.Src)

		r.keyframeID = h.FrameID
		r.stats.KeyframesApplied++
		r.stats.CurrentFrameID = h.FrameID
		r.stats.CurrentKeyframeID = h.FrameID

		meta := ReconstructedFrameMeta{
			FrameID:    h.FrameID,
			KeyframeID: h.FrameID,
			FrameType:  h.FrameType,
			Trigger:    h.Trigger,
			RectCount:  0,
			CaptureMs:  h.CaptureMs,
			AxRevHint:  h.AxRevHint,
			Width:      w,
			Height:     hpx,
			WireBytes:  protocol.ScreenHeaderLen + len(payload),
			AppliedAt:  time.Now(),
		}
		r.recordMetaLocked(meta)
		return meta, nil
	}

	// Deltaframe path: verify reference dependency (chain base or keyframe-anchored base).
	if r.canvas == nil || (h.BaseFrameID != r.currentMeta.FrameID && h.BaseFrameID != r.keyframeID) {
		r.stats.DeltaGaps++
		r.triggerPLILocked("delta_gap")
		return ReconstructedFrameMeta{}, fmt.Errorf("%w: got base=%d current=%d key=%d",
			ErrDeltaGap, h.BaseFrameID, r.currentMeta.FrameID, r.keyframeID)
	}

	// Verify canvas dimensions still match header.
	if int(h.FullW) > 0 && int(h.FullH) > 0 &&
		(r.canvas.Bounds().Dx() != int(h.FullW) || r.canvas.Bounds().Dy() != int(h.FullH)) {
		r.stats.DeltaGaps++
		r.triggerPLILocked("resolution_mismatch")
		return ReconstructedFrameMeta{}, fmt.Errorf("%w: resolution mismatch canvas=%dx%d header=%dx%d",
			ErrDeltaGap, r.canvas.Bounds().Dx(), r.canvas.Bounds().Dy(), h.FullW, h.FullH)
	}

	rects, err := protocol.ParseDeltaRects(payload, h.RectCount)
	if err != nil {
		r.stats.DecodeErrors++
		return ReconstructedFrameMeta{}, err
	}

	for _, rc := range rects {
		patch, err := decodeImage(h.Codec, rc.Data)
		if err != nil {
			r.stats.DecodeErrors++
			return ReconstructedFrameMeta{}, fmt.Errorf("decode delta rect (%d,%d,%d,%d): %w",
				rc.X, rc.Y, rc.W, rc.H, err)
		}
		dst := image.Rect(int(rc.X), int(rc.Y), int(rc.X)+int(rc.W), int(rc.Y)+int(rc.H)).Intersect(r.canvas.Bounds())
		draw.Draw(r.canvas, dst, patch, patch.Bounds().Min, draw.Src)
	}

	r.stats.DeltaframesApplied++
	r.stats.DeltaRectsApplied += uint64(len(rects))
	r.stats.CurrentFrameID = h.FrameID

	meta := ReconstructedFrameMeta{
		FrameID:    h.FrameID,
		KeyframeID: r.keyframeID,
		FrameType:  h.FrameType,
		Trigger:    h.Trigger,
		RectCount:  h.RectCount,
		CaptureMs:  h.CaptureMs,
		AxRevHint:  h.AxRevHint,
		Width:      r.canvas.Bounds().Dx(),
		Height:     r.canvas.Bounds().Dy(),
		WireBytes:  protocol.ScreenHeaderLen + len(payload),
		AppliedAt:  time.Now(),
	}
	r.recordMetaLocked(meta)
	return meta, nil
}

func (r *FrameReconstructor) triggerPLILocked(reason string) {
	if r.requestKeyFn == nil {
		return
	}
	if time.Since(r.lastPLIAt) < r.pliCooldown {
		return
	}
	r.lastPLIAt = time.Now()
	r.stats.PLIRequestsSent++
	lastOK := r.currentMeta.FrameID
	fn := r.requestKeyFn
	go fn(reason, lastOK)
}

func (r *FrameReconstructor) recordMetaLocked(meta ReconstructedFrameMeta) {
	r.currentMeta = meta
	if len(r.recent) >= 32 {
		copy(r.recent, r.recent[1:])
		r.recent[len(r.recent)-1] = meta
	} else {
		r.recent = append(r.recent, meta)
	}
}

// SnapshotCopy returns a deep copy of the current reconstructed RGBA canvas + metadata.
func (r *FrameReconstructor) SnapshotCopy() (*image.RGBA, ReconstructedFrameMeta, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.canvas == nil {
		return nil, ReconstructedFrameMeta{}, false
	}
	cp := image.NewRGBA(r.canvas.Bounds())
	copy(cp.Pix, r.canvas.Pix)
	return cp, r.currentMeta, true
}

// SnapshotJPEG encodes the current composite canvas on demand (avoids re-encoding every 5fps delta).
func (r *FrameReconstructor) SnapshotJPEG(quality int) ([]byte, ReconstructedFrameMeta, error) {
	img, meta, ok := r.SnapshotCopy()
	if !ok {
		return nil, ReconstructedFrameMeta{}, errors.New("no screen frame reconstructed yet")
	}
	if quality <= 0 || quality > 100 {
		quality = 75
	}
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: quality}); err != nil {
		return nil, ReconstructedFrameMeta{}, err
	}
	return buf.Bytes(), meta, nil
}

func (r *FrameReconstructor) CurrentMeta() (ReconstructedFrameMeta, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.canvas == nil {
		return ReconstructedFrameMeta{}, false
	}
	return r.currentMeta, true
}

func (r *FrameReconstructor) Stats() ScreenStats {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.stats
}

func decodeImage(codec uint8, data []byte) (image.Image, error) {
	switch codec {
	case protocol.ScreenCodecJPEG:
		return jpeg.Decode(bytes.NewReader(data))
	case protocol.ScreenCodecPNG:
		return png.Decode(bytes.NewReader(data))
	default:
		// Auto-detect standard image formats as fallback.
		img, _, err := image.Decode(bytes.NewReader(data))
		return img, err
	}
}
