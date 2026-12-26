"""Shared MLX processes and speech adapters for the Web and macOS hosts."""

import asyncio
from contextlib import asynccontextmanager
import importlib.util
import os
from pathlib import Path

import numpy as np
import onnxruntime as ort

from hotwords import HotwordStore
from omni_asr import OmniASRWorker, resolve_omni_binary, resolve_omni_model
from pipeline import Worker, client
from duplex_voice import VoiceSession


class VoiceActivity:
    def __init__(self):
        folder = Path(importlib.util.find_spec("silero_vad").origin).parent
        opts = ort.SessionOptions()
        opts.inter_op_num_threads = opts.intra_op_num_threads = 1
        self.model = ort.InferenceSession(
            str(folder / "data/silero_vad.onnx"),
            opts,
            providers=["CPUExecutionProvider"],
        )
        self.reset()

    def reset(self):
        self.state = np.zeros((2, 1, 128), "f")
        self.tail = np.zeros((1, 64), "f")

    def __call__(self, pcm):
        frame = np.frombuffer(pcm, "<i2").astype("f")[None, :] / 32768
        data = np.concatenate([self.tail, frame], axis=1)
        prob, self.state = self.model.run(
            None,
            {"input": data, "state": self.state, "sr": np.array(16000, dtype=np.int64)},
        )
        self.tail = frame[:, -64:]
        return float(prob.item())


class LocalSession(VoiceSession):
    def __init__(self, output, models, http, *, aec=None):
        asr, jev = models
        super().__init__(output, asr=asr, jev=jev, vad=VoiceActivity(),
                         responder=self.compose, aec=aec)
        hotwords = getattr(asr, "hotwords", None)
        self.hotwords = hotwords if isinstance(hotwords, HotwordStore) else None

    def _asr_engine(self) -> str:
        engine = getattr(self.asr, "engine", None)
        return engine if isinstance(engine, str) else "python_mlx"

    def _jev_engine(self) -> str:
        engine = getattr(self.jev, "engine", None) or getattr(self.jev, "backend", None)
        return engine if isinstance(engine, str) else "unknown"

    async def _emit_hotwords(self):
        if self.hotwords is None:
            self.hotwords = HotwordStore()
        await self.emit(
            "hotwords",
            hotwords=self.hotwords.current(),
            path=str(self.hotwords.path),
            asr_engine=self._asr_engine(),
        )

    async def ready(self, *, reference):
        await self.emit(
            "ready",
            reference=reference,
            asr_engine=self._asr_engine(),
            jev_engine=self._jev_engine(),
        )
        if self.hotwords is not None:
            await self._emit_hotwords()

    async def control(self, event):
        kind = event.get("kind")
        if kind == "set_hotwords":
            if self.hotwords is None:
                self.hotwords = HotwordStore()
            self.hotwords.update(
                event.get("hotwords", []),
                persist=bool(event.get("persist", True)),
            )
            await self._emit_hotwords()
            return
        if kind == "get_hotwords":
            await self._emit_hotwords()
            return
        if kind == "reset_hotwords":
            if self.hotwords is None:
                self.hotwords = HotwordStore()
            self.hotwords.reset(persist=bool(event.get("persist", True)))
            await self._emit_hotwords()
            return
        await super().control(event)


def create_asr_worker(hotwords: HotwordStore | None = None):
    """Create the configured ASR backend (default: SGLang Omni MLX C++)."""
    store = hotwords or HotwordStore()
    backend = os.environ.get("VOICE_ASR_BACKEND", "omni").strip().lower()
    if backend in ("python", "legacy", "mlx-python"):
        worker = Worker("asr")
        worker.engine = "python_mlx"
        worker.hotwords = store
        return worker
    if backend == "auto":
        try:
            resolve_omni_binary()
            resolve_omni_model()
        except FileNotFoundError:
            worker = Worker("asr")
            worker.engine = "python_mlx"
            worker.hotwords = store
            return worker
        return OmniASRWorker(hotwords=store)
    if backend in ("omni", "cpp", "sglang-omni", ""):
        return OmniASRWorker(hotwords=store)
    raise ValueError(
        f"Unsupported VOICE_ASR_BACKEND={backend!r}. Use 'omni', 'python', or 'auto'."
    )


@asynccontextmanager
async def runtime(progress=None):
    hotwords = HotwordStore()
    models = [create_asr_worker(hotwords), Worker("jev")]
    silence = bytes(16000 * 2)

    async def start_and_warm(model, warm_kwargs):
        await model.start()
        if progress:
            await progress(model.backend)
        await model.one(pcm=silence, **warm_kwargs)

    async with client() as http:
        try:
            await asyncio.gather(
                start_and_warm(models[0], {}),
                start_and_warm(models[1], {"overlap": True}),
            )
            yield models, http
        finally:
            await asyncio.gather(*(m.close() for m in models), return_exceptions=True)
