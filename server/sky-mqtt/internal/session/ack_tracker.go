package session

import (
	"context"
	"errors"
	"sync"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
)

var ErrAckTimeout = errors.New("control: ack timeout after retries")

type AckTrackerStats struct {
	Sent           uint64 `json:"sent"`
	Retries        uint64 `json:"retries"`
	Accepted       uint64 `json:"accepted"`
	Completed      uint64 `json:"completed"`
	Failed         uint64 `json:"failed"`
	TimedOut       uint64 `json:"timed_out"`
	DedupHits      uint64 `json:"dedup_hits"`
	PendingCurrent int    `json:"pending_current"`
}

// AckTracker manages outbound Class 1/2 control commands that require an application-level ACK.
type AckTracker struct {
	mu      sync.Mutex
	pending map[string]chan protocol.ControlAck
	stats   AckTrackerStats
}

func NewAckTracker() *AckTracker {
	return &AckTracker{
		pending: make(map[string]chan protocol.ControlAck),
	}
}

// SendAndWait publishes a control command and awaits a terminal business ACK (or retries until ctx/maxAttempts).
// If an intermediate AckPhaseAccepted arrives, retries stop and we wait for the terminal ACK until ctx.Done().
func (t *AckTracker) SendAndWait(
	ctx context.Context,
	cmdID string,
	retryInterval time.Duration,
	maxAttempts int,
	publishFn func() error,
) (protocol.ControlAck, error) {
	if maxAttempts < 1 {
		maxAttempts = 1
	}
	if retryInterval <= 0 {
		retryInterval = 400 * time.Millisecond
	}

	ch := make(chan protocol.ControlAck, 4)
	t.mu.Lock()
	t.pending[cmdID] = ch
	t.stats.Sent++
	t.stats.PendingCurrent = len(t.pending)
	t.mu.Unlock()

	defer func() {
		t.mu.Lock()
		delete(t.pending, cmdID)
		t.stats.PendingCurrent = len(t.pending)
		t.mu.Unlock()
	}()

	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if attempt > 1 {
			t.mu.Lock()
			t.stats.Retries++
			t.mu.Unlock()
		}
		if err := publishFn(); err != nil {
			return protocol.ControlAck{}, err
		}

		timer := time.NewTimer(retryInterval)
		select {
		case ack := <-ch:
			timer.Stop()
			if ack.Phase == protocol.AckPhaseAccepted {
				t.mu.Lock()
				t.stats.Accepted++
				t.mu.Unlock()
				// Command accepted by receiver; stop retrying and wait for terminal phase.
				for {
					select {
					case finalAck := <-ch:
						if finalAck.Phase == protocol.AckPhaseAccepted {
							continue
						}
						t.recordTerminal(finalAck.Phase)
						return finalAck, nil
					case <-ctx.Done():
						t.mu.Lock()
						t.stats.TimedOut++
						t.mu.Unlock()
						return protocol.ControlAck{}, ctx.Err()
					}
				}
			}
			t.recordTerminal(ack.Phase)
			return ack, nil
		case <-timer.C:
			continue
		case <-ctx.Done():
			timer.Stop()
			t.mu.Lock()
			t.stats.TimedOut++
			t.mu.Unlock()
			return protocol.ControlAck{}, ctx.Err()
		}
	}

	t.mu.Lock()
	t.stats.TimedOut++
	t.mu.Unlock()
	return protocol.ControlAck{}, ErrAckTimeout
}

func (t *AckTracker) recordTerminal(phase protocol.AckPhase) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if phase == protocol.AckPhaseDone || phase == protocol.AckPhaseDuplicate {
		t.stats.Completed++
	} else {
		t.stats.Failed++
	}
}

// Resolve delivers an inbound ControlAck to the waiting SendAndWait goroutine.
func (t *AckTracker) Resolve(ack protocol.ControlAck) bool {
	t.mu.Lock()
	ch, ok := t.pending[ack.CmdID]
	t.mu.Unlock()
	if !ok {
		return false
	}
	select {
	case ch <- ack:
		return true
	default:
		return false
	}
}

func (t *AckTracker) Stats() AckTrackerStats {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.stats
}

// CmdDedupCache prevents duplicate execution when MQTT QoS 1 redelivers a control command.
type CmdDedupCache struct {
	mu      sync.Mutex
	ttl     time.Duration
	entries map[string]dedupEntry
}

type dedupEntry struct {
	ack       protocol.ControlAck
	expiresAt time.Time
}

func NewCmdDedupCache(ttl time.Duration) *CmdDedupCache {
	if ttl <= 0 {
		ttl = 60 * time.Second
	}
	return &CmdDedupCache{
		ttl:     ttl,
		entries: make(map[string]dedupEntry, 64),
	}
}

func (c *CmdDedupCache) Lookup(cmdID string) (protocol.ControlAck, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := time.Now()
	ent, ok := c.entries[cmdID]
	if !ok {
		return protocol.ControlAck{}, false
	}
	if now.After(ent.expiresAt) {
		delete(c.entries, cmdID)
		return protocol.ControlAck{}, false
	}
	return ent.ack, true
}

func (c *CmdDedupCache) Record(cmdID string, ack protocol.ControlAck) {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := time.Now()
	// Lazy sweep when table grows.
	if len(c.entries) > 512 {
		for k, v := range c.entries {
			if now.After(v.expiresAt) {
				delete(c.entries, k)
			}
		}
	}
	c.entries[cmdID] = dedupEntry{
		ack:       ack,
		expiresAt: now.Add(c.ttl),
	}
}
