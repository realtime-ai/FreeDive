"""Unit and local integration tests for Qwen-Audio-3.1-Jev-Tiny ONNX INT8."""

import base64
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch
import wave

import numpy as np
from scipy.signal import resample_poly

import jev_onnx
from worker import load


def _touch_fake_onnx_dir(root: Path) -> Path:
    for rel in jev_onnx.ONNX_ASSETS:
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(b"stub")
    return root


class JevBackendSelectionTest(unittest.TestCase):
    def test_has_onnx_assets_and_resolution(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            self.assertFalse(jev_onnx.has_onnx_assets(root))
            _touch_fake_onnx_dir(root)
            self.assertTrue(jev_onnx.has_onnx_assets(root))
            with patch.dict(os.environ, {"VOICE_JEV": str(root)}):
                self.assertEqual(jev_onnx.resolve_jev_model_dir(), root)

    def test_load_prefers_onnx_when_assets_present(self):
        fake_runner = Mock()
        fake_runner.predict.return_value = {"done_p": 0.94, "interrupt_p": 0.82}
        with (
            tempfile.TemporaryDirectory() as d,
            patch.dict(os.environ, {"VOICE_JEV": d, "VOICE_JEV_BACKEND": "auto"}),
            patch.object(jev_onnx, "JevOnnxRunner", return_value=fake_runner) as ctor,
        ):
            _touch_fake_onnx_dir(Path(d))
            run = load("jev")
            self.assertEqual(run.backend, "jev")
            self.assertEqual(run.engine, "onnx_int8")
            ctor.assert_called_once()
            result = next(
                run({"pcm": base64.b64encode(bytes(1024)).decode(), "overlap": True})
            )
            self.assertEqual(result, {"done_p": 0.94, "interrupt_p": 0.82})
            self.assertTrue(fake_runner.predict.call_args.kwargs["overlap"])

    def test_forced_acoustic_and_forced_onnx_missing(self):
        with patch.dict(os.environ, {"VOICE_JEV_BACKEND": "acoustic"}):
            run = load("jev")
            self.assertEqual(run.backend, "acoustic")
            self.assertEqual(run.engine, "acoustic")
        with (
            tempfile.TemporaryDirectory() as d,
            patch.dict(
                os.environ, {"VOICE_JEV": d + "/missing", "VOICE_JEV_BACKEND": "onnx"}
            ),
        ):
            with self.assertRaises(FileNotFoundError):
                load("jev")
        with patch.dict(os.environ, {"VOICE_JEV_BACKEND": "bogus"}):
            with self.assertRaises(ValueError):
                load("jev")

    def test_short_and_empty_audio_padding(self):
        runner = object.__new__(jev_onnx.JevOnnxRunner)
        runner.frontend = Mock()
        runner.frontend.run.return_value = [np.zeros((1, 4, 128), dtype=np.float32)]
        runner.audio = Mock()
        runner.audio.run.return_value = [np.ones((1, 2, 16), dtype=np.float32)]
        self.assertEqual(
            runner.predict(np.zeros(0, dtype=np.float32)),
            {"done_p": 0.0, "interrupt_p": None},
        )
        encoded = runner.encode_audio(np.ones(50, dtype=np.float32))
        self.assertEqual(encoded.shape, (2, 16))
        fed = runner.frontend.run.call_args.args[1]["waveform"]
        self.assertEqual(fed.size, jev_onnx.MIN_FRONTEND_SAMPLES)


class JevOnnxLiveModelTest(unittest.TestCase):
    """Runs against the locally provisioned Qwen-Audio-3.1-Jev-Tiny ONNX INT8 model."""

    @unittest.skipUnless(
        jev_onnx.has_onnx_assets(jev_onnx.DEFAULT_ONNX_MODEL_DIR),
        "Local Qwen-Audio-3.1-Jev-Tiny ONNX INT8 model not provisioned",
    )
    def test_complete_vs_incomplete_turn_and_overlap(self):
        fixtures = Path(__file__).resolve().parents[2] / "fixtures/voice"
        sample_wav = fixtures / "calculator.wav"
        if not sample_wav.is_file():
            self.skipTest("Local voice fixture wav not present in public checkout")
        with wave.open(str(sample_wav)) as f:
            pcm_24k = np.frombuffer(f.readframes(f.getnframes()), "<i2").astype(
                np.float32
            )
        pcm_16k = resample_poly(pcm_24k, 2, 3).astype("<i2")
        half_16k = pcm_16k[:12000]

        env = {k: v for k, v in os.environ.items() if k not in ("VOICE_JEV", "VOICE_JEV_BACKEND")}
        with patch.dict(os.environ, env, clear=True):
            run = load("jev")
            self.assertEqual(run.backend, "jev")
            self.assertEqual(run.engine, "onnx_int8")

            complete = next(
                run({"pcm": base64.b64encode(pcm_16k.tobytes()).decode(), "overlap": False})
            )
            incomplete = next(
                run({"pcm": base64.b64encode(half_16k.tobytes()).decode(), "overlap": False})
            )
            overlap = next(
                run({"pcm": base64.b64encode(pcm_16k.tobytes()).decode(), "overlap": True})
            )

        self.assertGreaterEqual(complete["done_p"], 0.90)
        self.assertIsNone(complete["interrupt_p"])
        self.assertLessEqual(incomplete["done_p"], 0.20)
        self.assertIsNotNone(overlap["interrupt_p"])
        self.assertGreaterEqual(overlap["interrupt_p"], 0.0)
        self.assertLessEqual(overlap["interrupt_p"], 1.0)
