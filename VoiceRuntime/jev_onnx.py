"""Self-contained ONNX Runtime INT8 inference for Qwen-Audio-3.1-Jev-Tiny.

Runs entirely on CPU with ``onnxruntime``, ``tokenizers``, and ``numpy`` (no
``mlx-vlm``, ``torch``, or ``transformers`` dependency) so turn-completion and
floor-taking decisions execute in parallel with MLX GPU ASR.
"""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path

import numpy as np
import onnxruntime as ort
from tokenizers import Tokenizer

SYSTEM_PROMPT = (
    "You are an audio decision model. Base each answer on the supplied audio."
)
MODEL_NAME = "qwen-audio-jev"
AUDIO_START = "<|audio_start|>"
AUDIO_END = "<|audio_end|>"
DECISION_TOKEN = "<decide>"

SAMPLE_RATE = 16000
MIN_FRONTEND_SAMPLES = 256
WINDOW_FRAMES = 6000
MAX_TOKENS = 2048
MAX_BLOCK = 16
STATE_NAMES = ("conv_states", "recurrent_states", "past_keys", "past_values")

DEFAULT_ONNX_MODEL_DIR = (
    Path.home()
    / "Library/Application Support/OhMyDive/models/qwen-audio-3.1-jev-tiny-onnx-int8"
)
LEGACY_MLX_MODEL_DIR = Path.home() / "jev-bench/tiny-mlx-4bit"

# Pinned SHA-256 digests for ahmadw/Qwen-Audio-3.1-Jev-Tiny-ONNX-INT8@cd8c9050.
ONNX_ASSETS = {
    "decoder/decoder.onnx": "a6da4e0f5debe8bf90540807987268d4414ab3c836da8f30141aa90af8ef7145",
    "frontend/frontend.onnx": "92fb8bb11a9f2b439c30f2ab726f5e2c45743e007aab6ce7af1a94103222ffb2",
    "frontend/frontend.onnx.data": "25bb3666fa5cf9c8ecfa3817e093d1768719d8be0ff06743115acaffebe61f4d",
    "audio/audio.onnx": "8f4b04d49217827f75be3281fe05f6ea0bf1cd714e452aadba85da1f1881331f",
    "tokenizer.json": "9be6569ee3ccf50bee3b0eec9efa1dda36067cd03e49ab0cf07aad35e28f5574",
}


def has_onnx_assets(model_dir: Path) -> bool:
    """Return True when all required Jev-Tiny ONNX files exist in model_dir."""
    return model_dir.is_dir() and all(
        (model_dir / rel).is_file() for rel in ONNX_ASSETS
    )


def verify_onnx_assets(model_dir: Path) -> bool:
    """Return True when all pinned ONNX files exist and match SHA-256."""
    if not has_onnx_assets(model_dir):
        return False
    for rel, expected in ONNX_ASSETS.items():
        with (model_dir / rel).open("rb") as f:
            if hashlib.file_digest(f, "sha256").hexdigest() != expected:
                return False
    return True


def resolve_jev_model_dir() -> Path:
    """Resolve Jev model directory from VOICE_JEV or default OhMyDive paths."""
    override = os.environ.get("VOICE_JEV", "").strip()
    if override:
        return Path(override).expanduser()
    if has_onnx_assets(DEFAULT_ONNX_MODEL_DIR):
        return DEFAULT_ONNX_MODEL_DIR
    return LEGACY_MLX_MODEL_DIR


def default_threads() -> int:
    raw = os.environ.get("VOICE_JEV_THREADS", "").strip()
    if raw:
        val = int(raw)
        if val > 0:
            return val
    return 4


def _compact_json(value: dict) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def _create_session(path: Path, threads: int) -> ort.InferenceSession:
    options = ort.SessionOptions()
    options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    if threads > 0:
        options.intra_op_num_threads = threads
    options.inter_op_num_threads = 1
    return ort.InferenceSession(str(path), options, providers=["CPUExecutionProvider"])


def _probabilities(
    task: str, label_count: int, choice: np.ndarray, noul: np.ndarray, score: np.ndarray
):
    if task == "noul":
        x = float(np.clip(noul, -60.0, 60.0))
        return float(1.0 / (1.0 + np.exp(-x)))
    logits = (choice if task == "choice" else score)[:label_count].astype(np.float64)
    weights = np.exp(logits - logits.max())
    return (weights / weights.sum()).tolist()


@dataclass(frozen=True)
class PreparedQuestion:
    task: str
    question_id: str
    labels: tuple[str, ...]
    prefix_ids: tuple[int, ...]
    suffix_ids: tuple[int, ...]
    prefix_state: tuple[np.ndarray, ...]


class JevOnnxRunner:
    """Stateful ONNX INT8 runner for Qwen-Audio-3.1-Jev-Tiny with prefix caching."""

    def __init__(
        self,
        model_dir: Path,
        *,
        turn_question: dict,
        floor_question: dict,
        threads: int | None = None,
    ):
        self.model_dir = Path(model_dir)
        if not has_onnx_assets(self.model_dir):
            raise FileNotFoundError(
                f"Incomplete Qwen-Audio-3.1-Jev-Tiny ONNX model in {self.model_dir}"
            )
        self.threads = default_threads() if threads is None else threads
        self.frontend = _create_session(
            self.model_dir / "frontend/frontend.onnx", self.threads
        )
        self.audio = _create_session(
            self.model_dir / "audio/audio.onnx", self.threads
        )
        self.decoder = _create_session(
            self.model_dir / "decoder/decoder.onnx", self.threads
        )
        self.state_inputs = {
            inp.name: inp
            for inp in self.decoder.get_inputs()
            if inp.name in STATE_NAMES
        }
        self.hidden_size = int(self.decoder.get_inputs()[1].shape[-1])
        self.tokenizer = Tokenizer.from_file(str(self.model_dir / "tokenizer.json"))

        self.turn = self._prepare_question(
            task=turn_question["type"],
            question_id="turn_completion",
            instructions=turn_question["instructions"],
            criteria=turn_question["criteria"],
        )
        self.floor = self._prepare_question(
            task=floor_question["type"],
            question_id="floor",
            instructions=floor_question["instructions"],
            criteria=floor_question["criteria"],
        )
        self._interrupt_index = self.floor.labels.index("interrupt")

    def _encode_text(self, text: str) -> list[int]:
        return self.tokenizer.encode(text, add_special_tokens=False).ids

    def _empty_state(self) -> tuple[np.ndarray, ...]:
        return tuple(
            np.zeros(
                [0 if isinstance(d, str) else d for d in self.state_inputs[name].shape],
                dtype=np.float32,
            )
            for name in STATE_NAMES
        )

    def _run_decoder_blocks(
        self,
        input_ids: np.ndarray,
        audio_embeds: np.ndarray,
        audio_mask: np.ndarray,
        state: tuple[np.ndarray, ...],
    ):
        last_choice = last_noul = last_score = None
        for start in range(0, input_ids.shape[-1], MAX_BLOCK):
            end = start + MAX_BLOCK
            feeds = {
                "input_ids": np.ascontiguousarray(input_ids[:, start:end], dtype=np.int64),
                "audio_embeds": np.ascontiguousarray(
                    audio_embeds[:, start:end], dtype=np.float32
                ),
                "audio_mask": np.ascontiguousarray(audio_mask[:, start:end], dtype=bool),
            }
            feeds.update(zip(STATE_NAMES, state, strict=True))
            choice, noul, score, *next_state = self.decoder.run(None, feeds)
            state = tuple(next_state)
            last_choice, last_noul, last_score = choice, noul, score
        return last_choice, last_noul, last_score, state

    def _prepare_question(
        self,
        *,
        task: str,
        question_id: str,
        instructions: str,
        criteria,
    ) -> PreparedQuestion:
        req_criteria = (
            {
                "true": "The proposition in the question is true.",
                "false": "The proposition in the question is false.",
            }
            if task == "noul" and criteria == [0, 1]
            else criteria
        )
        payload = {
            "state": {"audio": [{"id": "audio_0", "role": "input"}]},
            "model": MODEL_NAME,
            "questions": {
                question_id: {
                    "type": task,
                    "instructions": instructions,
                    "criteria": req_criteria,
                }
            },
        }
        system = f"{SYSTEM_PROMPT}\n\n{_compact_json(payload)}"
        prefix_ids = (
            self._encode_text(f"<|im_start|>system\n{system}<|im_end|>\n")
            + self._encode_text("<|im_start|>user\n")
            + self._encode_text(AUDIO_START)
        )
        suffix_ids = self._encode_text(AUDIO_END + DECISION_TOKEN)

        ids = np.array([prefix_ids], dtype=np.int64)
        embeds = np.zeros((1, ids.shape[1], self.hidden_size), dtype=np.float32)
        mask = np.zeros((1, ids.shape[1]), dtype=bool)
        *_, prefix_state = self._run_decoder_blocks(
            ids, embeds, mask, self._empty_state()
        )
        labels = ("true",) if task == "noul" else tuple(criteria.keys())
        return PreparedQuestion(
            task=task,
            question_id=question_id,
            labels=labels,
            prefix_ids=tuple(prefix_ids),
            suffix_ids=tuple(suffix_ids),
            prefix_state=prefix_state,
        )

    def encode_audio(self, waveform: np.ndarray) -> np.ndarray:
        samples = np.ascontiguousarray(waveform, dtype=np.float32).ravel()
        if samples.size < MIN_FRONTEND_SAMPLES:
            samples = np.pad(samples, (0, MIN_FRONTEND_SAMPLES - samples.size))
        features = self.frontend.run(None, {"waveform": samples})[0][0]
        chunks = [
            self.audio.run(
                None,
                {
                    "features": np.ascontiguousarray(
                        features[start : start + WINDOW_FRAMES][None], dtype=np.float32
                    )
                },
            )[0][0]
            for start in range(0, len(features), WINDOW_FRAMES)
        ]
        return np.concatenate(chunks, axis=0) if len(chunks) > 1 else chunks[0]

    def _eval_question(self, acoustic: np.ndarray, question: PreparedQuestion):
        max_audio = MAX_TOKENS - len(question.prefix_ids) - len(question.suffix_ids)
        if len(acoustic) > max_audio:
            acoustic = acoustic[-max_audio:]
        n = len(acoustic)
        tail_len = n + len(question.suffix_ids)
        tail_ids = np.zeros((1, tail_len), dtype=np.int64)
        tail_ids[0, n:] = question.suffix_ids
        embeds = np.zeros((1, tail_len, self.hidden_size), dtype=np.float32)
        mask = np.zeros((1, tail_len), dtype=bool)
        embeds[0, :n] = acoustic
        mask[0, :n] = True
        choice, noul, score, _ = self._run_decoder_blocks(
            tail_ids, embeds, mask, question.prefix_state
        )
        return _probabilities(
            question.task,
            len(question.labels),
            choice[0, -1],
            noul[0, -1],
            score[0, -1],
        )

    def predict(self, waveform: np.ndarray, *, overlap: bool = False) -> dict:
        if waveform.size == 0:
            return {"done_p": 0.0, "interrupt_p": None}
        acoustic = self.encode_audio(waveform)
        done_p = float(self._eval_question(acoustic, self.turn))
        interrupt_p = None
        if overlap:
            probs = self._eval_question(acoustic, self.floor)
            interrupt_p = float(probs[self._interrupt_index])
        return {"done_p": done_p, "interrupt_p": interrupt_p}
