package protocol

import (
	"encoding/binary"
	"errors"
	"fmt"
)

const (
	AudioMagic      uint16 = 0xA501
	ScreenMagic     uint16 = 0x5301
	AudioHeaderLen         = 24
	ScreenHeaderLen        = 36
	DeltaRectHdrLen        = 12
)

// Audio codecs.
const (
	AudioCodecPCM16 uint8 = 1
	AudioCodecOpus  uint8 = 2
)

// Audio flags bitmask.
const (
	AudioFlagVADSpeech uint8 = 1 << 0
	AudioFlagDTXSilent uint8 = 1 << 1
	AudioFlagSOU       uint8 = 1 << 2
	AudioFlagEOU       uint8 = 1 << 3
)

// Screen frame types.
const (
	FrameTypeKeyframe   uint8 = 1
	FrameTypeDeltaframe uint8 = 2
)

// Screen image codecs.
const (
	ScreenCodecJPEG uint8 = 1
	ScreenCodecWebP uint8 = 2
	ScreenCodecPNG  uint8 = 3
)

// Screen capture triggers.
const (
	TriggerDirty      uint8 = 1
	TriggerSettle     uint8 = 2
	TriggerActionPost uint8 = 3
	TriggerDemand     uint8 = 4
	TriggerInit       uint8 = 5
	TriggerKeepalive  uint8 = 6
)

var (
	ErrInvalidPacket = errors.New("protocol: invalid binary packet")
	ErrPayloadTooBig = errors.New("protocol: payload exceeds header capacity")
)

// AudioHeader is a 24-byte Big-Endian fixed header preceding raw 20ms audio bytes.
type AudioHeader struct {
	Codec      uint8
	Flags      uint8
	Seq        uint32
	PtsMs      uint64 // Client monotonic timestamp in milliseconds
	SampleRate uint16 // e.g. 16000, 24000, 48000
	Channels   uint8  // 1 = mono
	FrameMs    uint8  // 20
	TurnID     uint16
	PayloadLen uint16
}

// EncodeAudioPacket serializes header + raw payload into a newly allocated packet.
func EncodeAudioPacket(h AudioHeader, payload []byte) ([]byte, error) {
	if len(payload) > 0xFFFF {
		return nil, ErrPayloadTooBig
	}
	h.PayloadLen = uint16(len(payload))
	buf := make([]byte, AudioHeaderLen+len(payload))
	binary.BigEndian.PutUint16(buf[0:2], AudioMagic)
	buf[2] = h.Codec
	buf[3] = h.Flags
	binary.BigEndian.PutUint32(buf[4:8], h.Seq)
	binary.BigEndian.PutUint64(buf[8:16], h.PtsMs)
	binary.BigEndian.PutUint16(buf[16:18], h.SampleRate)
	buf[18] = h.Channels
	buf[19] = h.FrameMs
	binary.BigEndian.PutUint16(buf[20:22], h.TurnID)
	binary.BigEndian.PutUint16(buf[22:24], h.PayloadLen)
	copy(buf[AudioHeaderLen:], payload)
	return buf, nil
}

// DecodeAudioPacket parses the 24B audio header and returns a zero-copy slice of the payload.
func DecodeAudioPacket(raw []byte) (AudioHeader, []byte, error) {
	if len(raw) < AudioHeaderLen || binary.BigEndian.Uint16(raw[0:2]) != AudioMagic {
		return AudioHeader{}, nil, ErrInvalidPacket
	}
	h := AudioHeader{
		Codec:      raw[2],
		Flags:      raw[3],
		Seq:        binary.BigEndian.Uint32(raw[4:8]),
		PtsMs:      binary.BigEndian.Uint64(raw[8:16]),
		SampleRate: binary.BigEndian.Uint16(raw[16:18]),
		Channels:   raw[18],
		FrameMs:    raw[19],
		TurnID:     binary.BigEndian.Uint16(raw[20:22]),
		PayloadLen: binary.BigEndian.Uint16(raw[22:24]),
	}
	if int(h.PayloadLen) != len(raw)-AudioHeaderLen {
		return AudioHeader{}, nil, fmt.Errorf("%w: audio len mismatch header=%d actual=%d",
			ErrInvalidPacket, h.PayloadLen, len(raw)-AudioHeaderLen)
	}
	return h, raw[AudioHeaderLen:], nil
}

// ScreenHeader is a 36-byte Big-Endian fixed header for Keyframe or multi-rect Deltaframe packets.
type ScreenHeader struct {
	FrameType   uint8  // FrameTypeKeyframe (1) or FrameTypeDeltaframe (2)
	Codec       uint8  // ScreenCodecJPEG (1), ScreenCodecWebP (2), ScreenCodecPNG (3)
	Trigger     uint8  // TriggerDirty .. TriggerKeepalive
	RectCount   uint8  // 0 for Keyframe; 1..N dirty rects for Deltaframe
	FrameID     uint32 // Monotonically increasing per session
	BaseFrameID uint32 // 0 for Keyframe; required dependency for Deltaframe
	CaptureMs   uint64 // Client monotonic timestamp (ms)
	KeyframeID  uint32 // Anchor keyframe_id of current GOP
	FullW       uint16 // Full logical/encoded canvas width
	FullH       uint16 // Full logical/encoded canvas height
	AxRevHint   uint16 // Optional associated AX tree revision
	PayloadLen  uint32 // Length of payload following this 36B header
}

// DeltaRect represents a single dirty sub-rectangle inside a Deltaframe payload.
type DeltaRect struct {
	X, Y, W, H uint16
	Data       []byte // Encoded sub-rect JPEG/WebP/PNG bytes
}

// EncodeKeyframePacket encodes a full Keyframe packet.
func EncodeKeyframePacket(h ScreenHeader, imgBytes []byte) ([]byte, error) {
	h.FrameType = FrameTypeKeyframe
	h.RectCount = 0
	h.BaseFrameID = 0
	if h.KeyframeID == 0 {
		h.KeyframeID = h.FrameID
	}
	h.PayloadLen = uint32(len(imgBytes))
	buf := make([]byte, ScreenHeaderLen+len(imgBytes))
	putScreenHeader(buf, h)
	copy(buf[ScreenHeaderLen:], imgBytes)
	return buf, nil
}

// EncodeDeltaframePacket encodes a multi-rect Deltaframe packet.
func EncodeDeltaframePacket(h ScreenHeader, rects []DeltaRect) ([]byte, error) {
	if len(rects) == 0 || len(rects) > 255 {
		return nil, fmt.Errorf("%w: invalid delta rect count=%d", ErrInvalidPacket, len(rects))
	}
	payloadLen := 0
	for _, r := range rects {
		payloadLen += DeltaRectHdrLen + len(r.Data)
	}
	h.FrameType = FrameTypeDeltaframe
	h.RectCount = uint8(len(rects))
	h.PayloadLen = uint32(payloadLen)

	buf := make([]byte, ScreenHeaderLen+payloadLen)
	putScreenHeader(buf, h)
	off := ScreenHeaderLen
	for _, r := range rects {
		binary.BigEndian.PutUint16(buf[off:off+2], r.X)
		binary.BigEndian.PutUint16(buf[off+2:off+4], r.Y)
		binary.BigEndian.PutUint16(buf[off+4:off+6], r.W)
		binary.BigEndian.PutUint16(buf[off+6:off+8], r.H)
		binary.BigEndian.PutUint32(buf[off+8:off+12], uint32(len(r.Data)))
		off += DeltaRectHdrLen
		copy(buf[off:off+len(r.Data)], r.Data)
		off += len(r.Data)
	}
	return buf, nil
}

func putScreenHeader(buf []byte, h ScreenHeader) {
	binary.BigEndian.PutUint16(buf[0:2], ScreenMagic)
	buf[2] = h.FrameType
	buf[3] = h.Codec
	buf[4] = h.Trigger
	buf[5] = h.RectCount
	binary.BigEndian.PutUint32(buf[6:10], h.FrameID)
	binary.BigEndian.PutUint32(buf[10:14], h.BaseFrameID)
	binary.BigEndian.PutUint64(buf[14:22], h.CaptureMs)
	binary.BigEndian.PutUint32(buf[22:26], h.KeyframeID)
	binary.BigEndian.PutUint16(buf[26:28], h.FullW)
	binary.BigEndian.PutUint16(buf[28:30], h.FullH)
	binary.BigEndian.PutUint16(buf[30:32], h.AxRevHint)
	binary.BigEndian.PutUint32(buf[32:36], h.PayloadLen)
}

// DecodeScreenPacket parses the 36B screen header and returns a zero-copy slice of the payload.
func DecodeScreenPacket(raw []byte) (ScreenHeader, []byte, error) {
	if len(raw) < ScreenHeaderLen || binary.BigEndian.Uint16(raw[0:2]) != ScreenMagic {
		return ScreenHeader{}, nil, ErrInvalidPacket
	}
	h := ScreenHeader{
		FrameType:   raw[2],
		Codec:       raw[3],
		Trigger:     raw[4],
		RectCount:   raw[5],
		FrameID:     binary.BigEndian.Uint32(raw[6:10]),
		BaseFrameID: binary.BigEndian.Uint32(raw[10:14]),
		CaptureMs:   binary.BigEndian.Uint64(raw[14:22]),
		KeyframeID:  binary.BigEndian.Uint32(raw[22:26]),
		FullW:       binary.BigEndian.Uint16(raw[26:28]),
		FullH:       binary.BigEndian.Uint16(raw[28:30]),
		AxRevHint:   binary.BigEndian.Uint16(raw[30:32]),
		PayloadLen:  binary.BigEndian.Uint32(raw[32:36]),
	}
	if int(h.PayloadLen) != len(raw)-ScreenHeaderLen {
		return ScreenHeader{}, nil, fmt.Errorf("%w: screen len mismatch header=%d actual=%d",
			ErrInvalidPacket, h.PayloadLen, len(raw)-ScreenHeaderLen)
	}
	if h.FrameType != FrameTypeKeyframe && h.FrameType != FrameTypeDeltaframe {
		return ScreenHeader{}, nil, fmt.Errorf("%w: unknown frame_type=%d", ErrInvalidPacket, h.FrameType)
	}
	return h, raw[ScreenHeaderLen:], nil
}

// ParseDeltaRects parses K dirty sub-rectangles from a Deltaframe payload without copying image bytes.
func ParseDeltaRects(payload []byte, count uint8) ([]DeltaRect, error) {
	if count == 0 {
		return nil, fmt.Errorf("%w: deltaframe rect_count=0", ErrInvalidPacket)
	}
	rects := make([]DeltaRect, 0, count)
	off := 0
	for i := 0; i < int(count); i++ {
		if off+DeltaRectHdrLen > len(payload) {
			return nil, fmt.Errorf("%w: truncated delta rect header at idx=%d", ErrInvalidPacket, i)
		}
		x := binary.BigEndian.Uint16(payload[off : off+2])
		y := binary.BigEndian.Uint16(payload[off+2 : off+4])
		w := binary.BigEndian.Uint16(payload[off+4 : off+6])
		h := binary.BigEndian.Uint16(payload[off+6 : off+8])
		n := int(binary.BigEndian.Uint32(payload[off+8 : off+12]))
		off += DeltaRectHdrLen
		if n < 0 || off+n > len(payload) {
			return nil, fmt.Errorf("%w: truncated delta rect data at idx=%d", ErrInvalidPacket, i)
		}
		rects = append(rects, DeltaRect{
			X:    x,
			Y:    y,
			W:    w,
			H:    h,
			Data: payload[off : off+n],
		})
		off += n
	}
	if off != len(payload) {
		return nil, fmt.Errorf("%w: trailing bytes in delta payload (%d left)", ErrInvalidPacket, len(payload)-off)
	}
	return rects, nil
}
