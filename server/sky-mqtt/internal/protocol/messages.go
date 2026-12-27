package protocol

import (
	"encoding/json"
	"errors"
	"hash/fnv"
	"sync"

	"github.com/klauspost/compress/zstd"
)

const (
	ContentTypeJSON     = "application/json"
	ContentTypeJSONZstd = "application/json+zstd"
)

type Point struct {
	X float32 `json:"x"`
	Y float32 `json:"y"`
}

type Rect struct {
	X float32 `json:"x"`
	Y float32 `json:"y"`
	W float32 `json:"w"`
	H float32 `json:"h"`
}

// StateMeta is published to v1/s/{sid}/up/meta/state (lightweight, < 1KB).
type StateMeta struct {
	Seq            uint64  `json:"seq"`
	ClientMonoMs   uint64  `json:"client_mono_ms"`
	RefFrameID     uint32  `json:"ref_frame_id"`
	CurrentAxRev   uint32  `json:"current_ax_rev"`
	DisplayID      uint32  `json:"display_id,omitempty"`
	DisplayBounds  Rect    `json:"display_bounds,omitempty"`
	DisplayScale   float32 `json:"display_scale,omitempty"`
	ActiveWindowID uint32  `json:"active_window_id,omitempty"`
	ActivePID      int32   `json:"active_pid,omitempty"`
	AppName        string  `json:"app_name,omitempty"`
	WindowTitle    string  `json:"window_title,omitempty"`
	WindowBounds   Rect    `json:"window_bounds,omitempty"`
	ActiveURL      string  `json:"active_url,omitempty"`
	Cursor         Point   `json:"cursor,omitempty"`
	FocusedRole    string  `json:"focused_role,omitempty"`
	FocusedTitle   string  `json:"focused_title,omitempty"`
}

type AxMode string

const (
	AxModeFull  AxMode = "full"
	AxModePatch AxMode = "patch"
)

type AxNode struct {
	ID          string `json:"id"`
	ParentID    string `json:"parent_id,omitempty"`
	Role        string `json:"role"`
	Subrole     string `json:"subrole,omitempty"`
	Title       string `json:"title,omitempty"`
	Value       string `json:"value,omitempty"`
	Description string `json:"description,omitempty"`
	ScreenRect  Rect   `json:"screen_rect"`
	Flags       uint32 `json:"flags,omitempty"`
}

// AxSnapshot is published to v1/s/{sid}/up/meta/ax (usually Zstd-compressed).
type AxSnapshot struct {
	AxRev          uint32   `json:"ax_rev"`
	BaseAxRev      uint32   `json:"base_ax_rev,omitempty"`
	Mode           AxMode   `json:"mode"`
	ClientMonoMs   uint64   `json:"client_mono_ms"`
	RefFrameID     uint32   `json:"ref_frame_id"`
	ContentHash    uint64   `json:"content_hash"`
	WindowID       uint32   `json:"window_id,omitempty"`
	WindowRect     Rect     `json:"window_rect,omitempty"`
	FocusedNodeID  string   `json:"focused_node_id,omitempty"`
	ActiveURL      string   `json:"active_url,omitempty"`
	Nodes          []AxNode `json:"nodes,omitempty"`
	DeletedNodeIDs []string `json:"deleted_node_ids,omitempty"`
	Truncated      bool     `json:"truncated,omitempty"`
}

// HashAxNodes computes a fast deterministic 64-bit hash for AX deduplication.
func HashAxNodes(nodes []AxNode, focusedID, activeURL string) uint64 {
	h := fnv.New64a()
	_, _ = h.Write([]byte(focusedID))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write([]byte(activeURL))
	_, _ = h.Write([]byte{0})
	b, _ := json.Marshal(nodes)
	_, _ = h.Write(b)
	return h.Sum64()
}

// AckMode distinguishes 3 classes of control reliability.
type AckMode string

const (
	AckModeNone AckMode = "none" // Class 0: fire-and-forget (MQTT QoS 0)
	AckModeRecv AckMode = "recv" // Class 1: fast receipt/accept (MQTT QoS 1)
	AckModeExec AckMode = "exec" // Class 2: execution-completed idempotent business ACK
)

type Precondition struct {
	ExpectedFrameID  uint32 `json:"expected_frame_id,omitempty"`
	MaxFrameDrift    uint32 `json:"max_frame_drift,omitempty"`
	ExpectedWindowID uint32 `json:"expected_window_id,omitempty"`
}

type ControlType string

const (
	CtrlSessionHello    ControlType = "session_hello"
	CtrlClockSync       ControlType = "clock_sync"
	CtrlCapturePolicy   ControlType = "capture_policy"
	CtrlRequestKeyframe ControlType = "request_keyframe"
	CtrlRequestAxFull   ControlType = "request_ax_full"
	CtrlBargeIn         ControlType = "barge_in"
	CtrlGuiAction       ControlType = "gui_action"
	CtrlRateHint        ControlType = "rate_hint"
)

type ControlCommand struct {
	CmdID        string          `json:"cmd_id"`
	Seq          uint64          `json:"seq"`
	SentMonoMs   uint64          `json:"sent_mono_ms"`
	DeadlineMs   uint64          `json:"deadline_ms,omitempty"` // Relative TTL ms (default 5000)
	AckMode      AckMode         `json:"ack_mode"`
	Precondition *Precondition   `json:"precondition,omitempty"`
	Type         ControlType     `json:"type"`
	Payload      json.RawMessage `json:"payload,omitempty"`
}

type SessionHello struct {
	ClientVersion   string `json:"client_version"`
	OS              string `json:"os"`
	Lane            string `json:"lane"` // "rt" | "media" | "single"
	AudioCodec      string `json:"audio_codec"`
	AudioSampleRate uint32 `json:"audio_sample_rate"`
	AudioFrameMs    uint32 `json:"audio_frame_ms"`
	ScreenCodec     string `json:"screen_codec"`
	MaxScreenWidth  uint32 `json:"max_screen_width"`
}

type ClockSync struct {
	ClientT1Ms uint64 `json:"client_t1_ms"`
	ServerT2Ms uint64 `json:"server_t2_ms,omitempty"`
	ServerT3Ms uint64 `json:"server_t3_ms,omitempty"`
}

type CapturePolicyUpdate struct {
	MinIntervalMs         uint32  `json:"min_interval_ms"`
	SettleDelayMs         uint32  `json:"settle_delay_ms"`
	MaxWidth              uint32  `json:"max_width"`
	Quality               uint32  `json:"quality"`
	ChangeRatioThreshold  float32 `json:"change_ratio_threshold"`
	EnableDeltaframe      bool    `json:"enable_deltaframe"`
	KeyframeAreaThreshold float32 `json:"keyframe_area_threshold"`
	MaxDeltaChain         uint32  `json:"max_delta_chain"`
	MaxDeltaRects         uint32  `json:"max_delta_rects"`
}

type RequestKeyframe struct {
	Reason        string `json:"reason"` // "init" | "delta_gap" | "resolution_mismatch" | "action_verify"
	LastOKFrameID uint32 `json:"last_ok_frame_id,omitempty"`
	IncludeAx     bool   `json:"include_ax,omitempty"`
}

type RequestAxFull struct {
	Reason string `json:"reason"`
}

type BargeIn struct {
	TurnID string `json:"turn_id"`
	Reason string `json:"reason"`
}

type RateHint struct {
	TargetMaxFPS   uint32  `json:"target_max_fps"`
	TargetQuality  uint32  `json:"target_quality"`
	TargetMaxWidth uint32  `json:"target_max_width"`
	ObservedRTTMs  uint32  `json:"observed_rtt_ms"`
	AudioLossRate  float32 `json:"audio_loss_rate"`
}

type GuiAction struct {
	ActionType    string   `json:"action_type"` // "click" | "double_click" | "type" | "hotkey" | "scroll" | "drag"
	Target        *Point   `json:"target,omitempty"`
	EndTarget     *Point   `json:"end_target,omitempty"`
	Text          string   `json:"text,omitempty"`
	Keys          []string `json:"keys,omitempty"`
	ScrollDX      int32    `json:"scroll_dx,omitempty"`
	ScrollDY      int32    `json:"scroll_dy,omitempty"`
	AxNodeID      string   `json:"ax_node_id,omitempty"`
	EmitPostFrame bool     `json:"emit_post_frame,omitempty"`
}

type AckPhase string

const (
	AckPhaseAccepted          AckPhase = "accepted"
	AckPhaseDone              AckPhase = "done"
	AckPhaseFailed            AckPhase = "failed"
	AckPhaseExpired           AckPhase = "expired"
	AckPhaseStalePrecondition AckPhase = "stale_precondition"
	AckPhaseDuplicate         AckPhase = "duplicate"
)

type ControlAck struct {
	CmdID           string     `json:"cmd_id"`
	Phase           AckPhase   `json:"phase"`
	ReceivedMonoMs  uint64     `json:"received_mono_ms,omitempty"`
	CompletedMonoMs uint64     `json:"completed_mono_ms,omitempty"`
	ExecLatencyMs   uint32     `json:"exec_latency_ms,omitempty"`
	ResultFrameID   uint32     `json:"result_frame_id,omitempty"`
	ResultAxRev     uint32     `json:"result_ax_rev,omitempty"`
	ErrorCode       string     `json:"error_code,omitempty"`
	ErrorMessage    string     `json:"error_message,omitempty"`
	ClockSyncReply  *ClockSync `json:"clock_sync_reply,omitempty"`
}

type PresenceEvent struct {
	State  string `json:"state"` // "online" | "offline"
	Lane   string `json:"lane"`
	Reason string `json:"reason,omitempty"`
}

// Pooled Zstd encoder/decoder to keep Go GC pauses minimal on high-frequency AX traffic.
var (
	zstdEncPool = sync.Pool{
		New: func() any {
			enc, _ := zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedFastest))
			return enc
		},
	}
	zstdDecPool = sync.Pool{
		New: func() any {
			// Guard against decompression bombs (max 8 MiB decoded AX payload).
			dec, _ := zstd.NewReader(nil, zstd.WithDecoderMaxMemory(8<<20))
			return dec
		},
	}
)

func CompressZstd(raw []byte) []byte {
	enc := zstdEncPool.Get().(*zstd.Encoder)
	defer zstdEncPool.Put(enc)
	return enc.EncodeAll(raw, make([]byte, 0, len(raw)/4))
}

func DecompressZstd(comp []byte) ([]byte, error) {
	if len(comp) == 0 {
		return nil, errors.New("empty zstd payload")
	}
	dec := zstdDecPool.Get().(*zstd.Decoder)
	defer zstdDecPool.Put(dec)
	return dec.DecodeAll(comp, nil)
}
