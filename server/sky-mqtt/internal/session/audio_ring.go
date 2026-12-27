package session

import (
	"sync"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
)

// AudioPacket is a decoded 20ms audio frame with server arrival timestamp.
type AudioPacket struct {
	Header     protocol.AudioHeader
	Payload    []byte
	ReceivedAt time.Time
}

// AudioStats exposes audio quality metrics for observability and adaptive rate control.
type AudioStats struct {
	Received       uint64  `json:"received"`
	Emitted        uint64  `json:"emitted"`
	DroppedLate    uint64  `json:"dropped_late"`
	DroppedOverflow uint64 `json:"dropped_overflow"`
	SeqGaps        uint64  `json:"seq_gaps"`
	LossRate       float32 `json:"loss_rate"`
	JitterMs       float64 `json:"jitter_ms"`
	LastPtsMs      uint64  `json:"last_pts_ms"`
}

// AudioJitterRing implements a lightweight 20ms jitter buffer ordered by Header.Seq.
// It buffers up to targetDepth packets (e.g. 2-3 frames = 40-60ms) before emitting,
// reorders minor out-of-order arrivals, and reports missing sequence gaps for PLC/silence fill.
type AudioJitterRing struct {
	mu          sync.Mutex
	targetDepth int
	maxDepth    int
	started     bool
	nextSeq     uint32
	slots       map[uint32]AudioPacket
	outCh       chan AudioPacket

	lastArrival time.Time
	lastPtsMs   uint64
	jitterMs    float64
	stats       AudioStats
}

func NewAudioJitterRing(targetDepth, maxDepth int) *AudioJitterRing {
	if targetDepth < 1 {
		targetDepth = 2 // 40ms at 20ms/frame
	}
	if maxDepth < targetDepth+4 {
		maxDepth = targetDepth + 8
	}
	return &AudioJitterRing{
		targetDepth: targetDepth,
		maxDepth:    maxDepth,
		slots:       make(map[uint32]AudioPacket, maxDepth),
		outCh:       make(chan AudioPacket, maxDepth*2),
	}
}

// Output returns the ordered channel of 20ms audio packets ready for ASR/Jev consumption.
func (r *AudioJitterRing) Output() <-chan AudioPacket {
	return r.outCh
}

// Push inserts a decoded 20ms packet without blocking the MQTT ingress goroutine.
func (r *AudioJitterRing) Push(pkt AudioPacket) {
	r.mu.Lock()
	defer r.mu.Unlock()

	r.stats.Received++
	r.stats.LastPtsMs = pkt.Header.PtsMs

	// RFC 3550-style interarrival jitter estimate (EWMA).
	if !r.lastArrival.IsZero() && pkt.Header.PtsMs >= r.lastPtsMs {
		arrivalDelta := float64(pkt.ReceivedAt.Sub(r.lastArrival).Microseconds()) / 1000.0
		ptsDelta := float64(pkt.Header.PtsMs - r.lastPtsMs)
		d := arrivalDelta - ptsDelta
		if d < 0 {
			d = -d
		}
		r.jitterMs += (d - r.jitterMs) / 16.0
		r.stats.JitterMs = r.jitterMs
	}
	r.lastArrival = pkt.ReceivedAt
	r.lastPtsMs = pkt.Header.PtsMs

	if !r.started {
		r.started = true
		r.nextSeq = pkt.Header.Seq
	}

	// Reject packets older than playout cursor.
	if seqLess(pkt.Header.Seq, r.nextSeq) {
		r.stats.DroppedLate++
		return
	}

	r.slots[pkt.Header.Seq] = pkt
	r.drainLocked()
}

func (r *AudioJitterRing) drainLocked() {
	// Emit consecutive packets once buffer reached target depth, or immediately if caught up.
	for {
		if pkt, ok := r.slots[r.nextSeq]; ok {
			if len(r.slots) < r.targetDepth && r.stats.Emitted == 0 {
				// Wait for initial jitter prefill before releasing very first frame.
				break
			}
			delete(r.slots, r.nextSeq)
			r.nextSeq++
			r.emitNonBlockingLocked(pkt)
			continue
		}

		// If buffer grew past maxDepth while waiting on a missing seq, skip gap (PLC trigger).
		if len(r.slots) >= r.maxDepth {
			r.stats.SeqGaps++
			r.nextSeq++
			continue
		}
		break
	}
	r.updateLossRateLocked()
}

// Flush releases any buffered frames in sequence order (useful at utterance end or shutdown).
func (r *AudioJitterRing) Flush() {
	r.mu.Lock()
	defer r.mu.Unlock()
	for len(r.slots) > 0 {
		if pkt, ok := r.slots[r.nextSeq]; ok {
			delete(r.slots, r.nextSeq)
			r.nextSeq++
			r.emitNonBlockingLocked(pkt)
		} else {
			r.stats.SeqGaps++
			r.nextSeq++
		}
	}
	r.updateLossRateLocked()
}

func (r *AudioJitterRing) emitNonBlockingLocked(pkt AudioPacket) {
	select {
	case r.outCh <- pkt:
		r.stats.Emitted++
	default:
		// Drop oldest to preserve real-time latency.
		select {
		case <-r.outCh:
			r.stats.DroppedOverflow++
		default:
		}
		select {
		case r.outCh <- pkt:
			r.stats.Emitted++
		default:
			r.stats.DroppedOverflow++
		}
	}
}

func (r *AudioJitterRing) updateLossRateLocked() {
	total := r.stats.Emitted + r.stats.SeqGaps
	if total > 0 {
		r.stats.LossRate = float32(r.stats.SeqGaps) / float32(total)
	}
}

func (r *AudioJitterRing) Stats() AudioStats {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.stats
}

// seqLess handles uint32 sequence wraparound cleanly.
func seqLess(a, b uint32) bool {
	return int32(a-b) < 0
}
