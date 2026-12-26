"""Acoustic endpoint fallback used when local Jev weights are unavailable."""

import os
import unittest
from pathlib import Path

import numpy as np

os.environ.setdefault("VOICE_ROOT", str(Path.home() / "Code/Qwen-Audio-Jev"))

from worker import acoustic_turn  # noqa: E402


class AcousticTurn(unittest.TestCase):
    def tone(self, seconds):
        t = np.arange(int(16000 * seconds)) / 16000
        return (0.2 * np.sin(2 * np.pi * 440 * t)).astype("f")

    def test_empty_audio_is_not_done(self):
        self.assertEqual(acoustic_turn(np.array([], "f"))["done_p"], 0.0)

    def test_silence_is_done(self):
        self.assertGreaterEqual(acoustic_turn(np.zeros(16000, "f"))["done_p"], 0.9)

    def test_long_tail_is_confident(self):
        pcm = np.concatenate([self.tone(0.5), np.zeros(int(16000 * 0.5), "f")])
        self.assertGreaterEqual(acoustic_turn(pcm)["done_p"], 0.9)

    def test_short_tail_is_uncertain(self):
        pcm = np.concatenate([self.tone(0.5), np.zeros(int(16000 * 0.25), "f")])
        self.assertTrue(0.6 <= acoustic_turn(pcm)["done_p"] < 0.9)

    def test_no_silence_is_continue(self):
        pcm = self.tone(0.5)
        self.assertLessEqual(acoustic_turn(pcm)["done_p"], 0.2)
        self.assertIsNone(acoustic_turn(pcm)["interrupt_p"])


if __name__ == "__main__":
    unittest.main()
