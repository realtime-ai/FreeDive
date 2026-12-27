package session

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
)

var ErrAxBaseMismatch = errors.New("ax: patch base_ax_rev mismatch; full ax requested")

type AxStats struct {
	FullApplied     uint64 `json:"full_applied"`
	PatchApplied    uint64 `json:"patch_applied"`
	PatchMisses     uint64 `json:"patch_misses"`
	DedupSkipped    uint64 `json:"dedup_skipped"`
	CurrentAxRev    uint32 `json:"current_ax_rev"`
	NodeCount       int    `json:"node_count"`
	CompressedBytes uint64 `json:"compressed_bytes"`
	RawBytes        uint64 `json:"raw_bytes"`
}

// AxStore maintains the latest accessibility tree for a session, supporting
// Zstd decompression, content-hash deduplication, and incremental PATCH merging.
type AxStore struct {
	mu            sync.Mutex
	current       protocol.AxSnapshot
	nodesByID     map[string]protocol.AxNode
	hasSnapshot   bool
	lastReqFullAt time.Time
	reqFullFn     func(reason string)
	stats         AxStats
}

func NewAxStore(reqFullFn func(reason string)) *AxStore {
	return &AxStore{
		nodesByID: make(map[string]protocol.AxNode),
		reqFullFn: reqFullFn,
	}
}

// ApplyRaw decodes (optionally Zstd-compressed) AX bytes and updates the session store.
func (s *AxStore) ApplyRaw(payload []byte, contentType string) (protocol.AxSnapshot, error) {
	raw := payload
	compressed := strings.Contains(contentType, "zstd") || isZstdMagic(payload)
	if compressed {
		var err error
		raw, err = protocol.DecompressZstd(payload)
		if err != nil {
			return protocol.AxSnapshot{}, fmt.Errorf("ax zstd decompress: %w", err)
		}
	}

	var snap protocol.AxSnapshot
	if err := json.Unmarshal(raw, &snap); err != nil {
		return protocol.AxSnapshot{}, fmt.Errorf("ax json unmarshal: %w", err)
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if compressed {
		s.stats.CompressedBytes += uint64(len(payload))
	}
	s.stats.RawBytes += uint64(len(raw))

	if snap.Mode == "" || snap.Mode == protocol.AxModeFull {
		if s.hasSnapshot && snap.ContentHash != 0 && snap.ContentHash == s.current.ContentHash && snap.AxRev <= s.current.AxRev {
			s.stats.DedupSkipped++
			return s.current, nil
		}
		s.nodesByID = make(map[string]protocol.AxNode, len(snap.Nodes))
		for _, n := range snap.Nodes {
			s.nodesByID[n.ID] = n
		}
		s.current = snap
		s.hasSnapshot = true
		s.stats.FullApplied++
		s.stats.CurrentAxRev = snap.AxRev
		s.stats.NodeCount = len(s.nodesByID)
		return s.current, nil
	}

	// Patch mode: verify base_ax_rev matches current state.
	if !s.hasSnapshot || snap.BaseAxRev != s.current.AxRev {
		s.stats.PatchMisses++
		if s.reqFullFn != nil && time.Since(s.lastReqFullAt) > 300*time.Millisecond {
			s.lastReqFullAt = time.Now()
			go s.reqFullFn("patch_miss")
		}
		return protocol.AxSnapshot{}, fmt.Errorf("%w: got base=%d current=%d",
			ErrAxBaseMismatch, snap.BaseAxRev, s.current.AxRev)
	}

	for _, delID := range snap.DeletedNodeIDs {
		delete(s.nodesByID, delID)
	}
	for _, n := range snap.Nodes {
		s.nodesByID[n.ID] = n
	}

	mergedNodes := make([]protocol.AxNode, 0, len(s.nodesByID))
	for _, n := range s.nodesByID {
		mergedNodes = append(mergedNodes, n)
	}

	s.current.AxRev = snap.AxRev
	s.current.BaseAxRev = 0
	s.current.Mode = protocol.AxModeFull
	s.current.ClientMonoMs = snap.ClientMonoMs
	s.current.RefFrameID = snap.RefFrameID
	s.current.ContentHash = snap.ContentHash
	if snap.WindowID != 0 {
		s.current.WindowID = snap.WindowID
		s.current.WindowRect = snap.WindowRect
	}
	if snap.FocusedNodeID != "" {
		s.current.FocusedNodeID = snap.FocusedNodeID
	}
	if snap.ActiveURL != "" {
		s.current.ActiveURL = snap.ActiveURL
	}
	s.current.Nodes = mergedNodes
	s.current.DeletedNodeIDs = nil

	s.stats.PatchApplied++
	s.stats.CurrentAxRev = snap.AxRev
	s.stats.NodeCount = len(s.nodesByID)
	return s.current, nil
}

func (s *AxStore) Latest() (protocol.AxSnapshot, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.hasSnapshot {
		return protocol.AxSnapshot{}, false
	}
	return s.current, true
}

func (s *AxStore) Stats() AxStats {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.stats
}

// Zstd frame magic number: 0xFD2FB528 (little-endian: 28 B5 2F FD).
func isZstdMagic(b []byte) bool {
	return len(b) >= 4 && b[0] == 0x28 && b[1] == 0xB5 && b[2] == 0x2F && b[3] == 0xFD
}
