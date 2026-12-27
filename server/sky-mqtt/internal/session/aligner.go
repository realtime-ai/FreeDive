package session

import (
	"sync"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
)

// ClockStats tracks NTP-style 3-timestamp synchronization between client monotonic clock and server clock.
type ClockStats struct {
	Synced        bool    `json:"synced"`
	RTTMs         float64 `json:"rtt_ms"`
	OffsetMs      float64 `json:"offset_ms"` // server_ms - client_mono_ms
	LastSyncAt    time.Time `json:"last_sync_at"`
	SyncSamples   uint64  `json:"sync_samples"`
}

// AlignedContext is the multimodal snapshot assembled for an AI/Agent turn.
type AlignedContext struct {
	SessionID   string                  `json:"session_id"`
	FrameMeta   *ReconstructedFrameMeta `json:"frame_meta,omitempty"`
	AxSnapshot  *protocol.AxSnapshot    `json:"ax_snapshot,omitempty"`
	StateMeta   *protocol.StateMeta     `json:"state_meta,omitempty"`
	AudioStats  AudioStats              `json:"audio_stats"`
	Clock       ClockStats              `json:"clock"`
	AxMatched   bool                    `json:"ax_matched"`
}

type TimelineAligner struct {
	mu    sync.Mutex
	clock ClockStats
}

func NewTimelineAligner() *TimelineAligner {
	return &TimelineAligner{}
}

// ObserveClockSync records RTT and clock offset using NTP 3-timestamp math.
func (a *TimelineAligner) ObserveClockSync(t1ClientMs, t2ServerMs, t3ServerMs, t4ClientMs uint64) ClockStats {
	a.mu.Lock()
	defer a.mu.Unlock()

	rtt := float64(int64(t4ClientMs-t1ClientMs) - int64(t3ServerMs-t2ServerMs))
	if rtt < 0 {
		rtt = 0
	}
	offset := (float64(int64(t2ServerMs)-int64(t1ClientMs)) + float64(int64(t3ServerMs)-int64(t4ClientMs))) / 2.0

	if !a.clock.Synced {
		a.clock.RTTMs = rtt
		a.clock.OffsetMs = offset
		a.clock.Synced = true
	} else {
		a.clock.RTTMs = 0.8*a.clock.RTTMs + 0.2*rtt
		a.clock.OffsetMs = 0.8*a.clock.OffsetMs + 0.2*offset
	}
	a.clock.SyncSamples++
	a.clock.LastSyncAt = time.Now()
	return a.clock
}

// ObserveServerSample updates clock offset directly when server handles a client clock_sync request.
func (a *TimelineAligner) ObserveServerSample(clientMonoMs, serverMonoMs uint64) ClockStats {
	a.mu.Lock()
	defer a.mu.Unlock()
	offset := float64(int64(serverMonoMs) - int64(clientMonoMs))
	if !a.clock.Synced {
		a.clock.OffsetMs = offset
		a.clock.Synced = true
	} else {
		a.clock.OffsetMs = 0.85*a.clock.OffsetMs + 0.15*offset
	}
	a.clock.SyncSamples++
	a.clock.LastSyncAt = time.Now()
	return a.clock
}

func (a *TimelineAligner) Clock() ClockStats {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.clock
}

// Align pairs the latest reconstructed screen frame with its matching AX snapshot.
func (a *TimelineAligner) Align(
	sessionID string,
	frame *ReconstructedFrameMeta,
	ax *protocol.AxSnapshot,
	state *protocol.StateMeta,
	audioStats AudioStats,
) AlignedContext {
	matched := false
	if frame != nil && ax != nil {
		if frame.AxRevHint != 0 && uint32(frame.AxRevHint) == ax.AxRev {
			matched = true
		} else if ax.RefFrameID != 0 && ax.RefFrameID == frame.FrameID {
			matched = true
		} else {
			diff := int64(frame.CaptureMs) - int64(ax.ClientMonoMs)
			if diff < 0 {
				diff = -diff
			}
			if diff <= 250 {
				matched = true
			}
		}
	}
	return AlignedContext{
		SessionID:  sessionID,
		FrameMeta:  frame,
		AxSnapshot: ax,
		StateMeta:  state,
		AudioStats: audioStats,
		Clock:      a.Clock(),
		AxMatched:  matched,
	}
}
