package protocol

import (
	"bytes"
	"testing"
)

func TestAudioPacketRoundTrip(t *testing.T) {
	inHdr := AudioHeader{
		Codec:      AudioCodecOpus,
		Flags:      AudioFlagVADSpeech | AudioFlagSOU,
		Seq:        42,
		PtsMs:      123456789,
		SampleRate: 16000,
		Channels:   1,
		FrameMs:    20,
		TurnID:     7,
	}
	inPayload := []byte{1, 2, 3, 4, 5, 6, 7, 8}

	raw, err := EncodeAudioPacket(inHdr, inPayload)
	if err != nil {
		t.Fatalf("EncodeAudioPacket failed: %v", err)
	}
	if len(raw) != AudioHeaderLen+len(inPayload) {
		t.Fatalf("unexpected encoded length: got %d want %d", len(raw), AudioHeaderLen+len(inPayload))
	}

	outHdr, outPayload, err := DecodeAudioPacket(raw)
	if err != nil {
		t.Fatalf("DecodeAudioPacket failed: %v", err)
	}
	if outHdr.Codec != inHdr.Codec || outHdr.Flags != inHdr.Flags || outHdr.Seq != inHdr.Seq ||
		outHdr.PtsMs != inHdr.PtsMs || outHdr.SampleRate != inHdr.SampleRate ||
		outHdr.Channels != inHdr.Channels || outHdr.FrameMs != inHdr.FrameMs ||
		outHdr.TurnID != inHdr.TurnID || outHdr.PayloadLen != uint16(len(inPayload)) {
		t.Fatalf("header mismatch: got %+v want %+v", outHdr, inHdr)
	}
	if !bytes.Equal(outPayload, inPayload) {
		t.Fatalf("payload mismatch")
	}
}

func TestScreenKeyframeAndDeltaframeRoundTrip(t *testing.T) {
	// Keyframe
	keyImg := bytes.Repeat([]byte{0xAB}, 128)
	keyRaw, err := EncodeKeyframePacket(ScreenHeader{
		Codec:     ScreenCodecJPEG,
		Trigger:   TriggerInit,
		FrameID:   10,
		CaptureMs: 9999,
		FullW:     1280,
		FullH:     800,
		AxRevHint: 3,
	}, keyImg)
	if err != nil {
		t.Fatalf("EncodeKeyframePacket failed: %v", err)
	}
	kh, kp, err := DecodeScreenPacket(keyRaw)
	if err != nil {
		t.Fatalf("DecodeScreenPacket key failed: %v", err)
	}
	if kh.FrameType != FrameTypeKeyframe || kh.FrameID != 10 || kh.KeyframeID != 10 || kh.FullW != 1280 || kh.AxRevHint != 3 {
		t.Fatalf("unexpected keyframe header: %+v", kh)
	}
	if !bytes.Equal(kp, keyImg) {
		t.Fatalf("keyframe payload mismatch")
	}

	// Multi-rect Deltaframe
	rects := []DeltaRect{
		{X: 10, Y: 20, W: 100, H: 50, Data: []byte("patch-1")},
		{X: 400, Y: 300, W: 80, H: 40, Data: []byte("patch-2-longer")},
	}
	deltaRaw, err := EncodeDeltaframePacket(ScreenHeader{
		Codec:       ScreenCodecJPEG,
		Trigger:     TriggerDirty,
		FrameID:     11,
		BaseFrameID: 10,
		KeyframeID:  10,
		CaptureMs:   10200,
		FullW:       1280,
		FullH:       800,
		AxRevHint:   3,
	}, rects)
	if err != nil {
		t.Fatalf("EncodeDeltaframePacket failed: %v", err)
	}
	dh, dp, err := DecodeScreenPacket(deltaRaw)
	if err != nil {
		t.Fatalf("DecodeScreenPacket delta failed: %v", err)
	}
	if dh.FrameType != FrameTypeDeltaframe || dh.RectCount != 2 || dh.BaseFrameID != 10 || dh.KeyframeID != 10 {
		t.Fatalf("unexpected delta header: %+v", dh)
	}
	parsed, err := ParseDeltaRects(dp, dh.RectCount)
	if err != nil {
		t.Fatalf("ParseDeltaRects failed: %v", err)
	}
	if len(parsed) != 2 || parsed[0].X != 10 || !bytes.Equal(parsed[0].Data, []byte("patch-1")) ||
		parsed[1].X != 400 || !bytes.Equal(parsed[1].Data, []byte("patch-2-longer")) {
		t.Fatalf("parsed rects mismatch: %+v", parsed)
	}
}

func TestZstdRoundTrip(t *testing.T) {
	orig := bytes.Repeat([]byte(`{"role":"AXButton","title":"Submit","rect":[10,20,80,32]}`), 50)
	comp := CompressZstd(orig)
	if len(comp) >= len(orig)/2 {
		t.Fatalf("expected strong zstd compression: orig=%d comp=%d", len(orig), len(comp))
	}
	out, err := DecompressZstd(comp)
	if err != nil {
		t.Fatalf("DecompressZstd failed: %v", err)
	}
	if !bytes.Equal(out, orig) {
		t.Fatalf("zstd roundtrip mismatch")
	}
}
