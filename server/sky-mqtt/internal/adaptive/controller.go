package adaptive

import (
	"sync"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
)

// Config controls thresholds for adaptive video rate/quality feedback.
type Config struct {
	MinFPS          uint32
	MaxFPS          uint32
	MinQuality      uint32
	MaxQuality      uint32
	MinWidth        uint32
	MaxWidth        uint32
	EmitCooldown    time.Duration
}

func DefaultConfig() Config {
	return Config{
		MinFPS:       2,
		MaxFPS:       5,
		MinQuality:   45,
		MaxQuality:   70,
		MinWidth:     800,
		MaxWidth:     1280,
		EmitCooldown: 2 * time.Second,
	}
}

// Controller monitors per-session network health (RTT, audio loss, delta gaps)
// and computes RateHint adjustments to protect 20ms audio & control latency.
type Controller struct {
	mu           sync.Mutex
	cfg          Config
	currentFPS   uint32
	currentQual  uint32
	currentWidth uint32
	lastEmitAt   time.Time
}

func NewController(cfg Config) *Controller {
	if cfg.MaxFPS == 0 {
		cfg = DefaultConfig()
	}
	return &Controller{
		cfg:          cfg,
		currentFPS:   cfg.MaxFPS,
		currentQual:  cfg.MaxQuality,
		currentWidth: cfg.MaxWidth,
	}
}

// Evaluate checks current network metrics and returns a RateHint if an adjustment is warranted.
func (c *Controller) Evaluate(rttMs float64, audioLoss float32, deltaGapsDelta uint64) (protocol.RateHint, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()

	if time.Since(c.lastEmitAt) < c.cfg.EmitCooldown {
		return protocol.RateHint{}, false
	}

	congested := rttMs > 250 || audioLoss > 0.02 || deltaGapsDelta >= 2
	healthy := rttMs > 0 && rttMs < 80 && audioLoss < 0.005 && deltaGapsDelta == 0

	nextFPS := c.currentFPS
	nextQual := c.currentQual
	nextWidth := c.currentWidth

	if congested {
		if nextFPS > c.cfg.MinFPS {
			nextFPS--
		}
		if nextQual > c.cfg.MinQuality {
			if nextQual >= c.cfg.MinQuality+10 {
				nextQual -= 10
			} else {
				nextQual = c.cfg.MinQuality
			}
		}
		if rttMs > 400 && nextWidth > c.cfg.MinWidth {
			nextWidth = c.cfg.MinWidth
		}
	} else if healthy {
		if nextFPS < c.cfg.MaxFPS {
			nextFPS++
		}
		if nextQual < c.cfg.MaxQuality {
			nextQual += 5
			if nextQual > c.cfg.MaxQuality {
				nextQual = c.cfg.MaxQuality
			}
		}
		if nextWidth < c.cfg.MaxWidth {
			nextWidth = c.cfg.MaxWidth
		}
	}

	if nextFPS == c.currentFPS && nextQual == c.currentQual && nextWidth == c.currentWidth {
		return protocol.RateHint{}, false
	}

	c.currentFPS = nextFPS
	c.currentQual = nextQual
	c.currentWidth = nextWidth
	c.lastEmitAt = time.Now()

	return protocol.RateHint{
		TargetMaxFPS:   nextFPS,
		TargetQuality:  nextQual,
		TargetMaxWidth: nextWidth,
		ObservedRTTMs:  uint32(rttMs),
		AudioLossRate:  audioLoss,
	}, true
}
