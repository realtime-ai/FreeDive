"""SGLang Omni MLX native C++ Qwen3-ASR client (realtime preview + hotword final)."""

from __future__ import annotations

import asyncio
import base64
import io
import json
import os
import re
import sys
import wave
from pathlib import Path
from typing import Iterable

import aiohttp

from hotwords import HotwordStore, normalize_hotwords

HERE = Path(__file__).resolve().parent
MODEL_REVISION = "a8379a2e2f9e313c9292cdf1af4055ab56d50d55"
_ASCII_BOUNDARY = re.compile(r"[A-Za-z0-9]$")
_ASCII_START = re.compile(r"^[A-Za-z0-9]")


def resolve_omni_binary() -> Path:
    """Locate the bundled or repo-built native qwen3_asr_server binary."""
    env_bin = os.environ.get("VOICE_OMNI_ASR_BIN", "").strip()
    candidates: list[Path] = []
    if env_bin:
        candidates.append(Path(env_bin).expanduser())
    # Packaged app: Contents/Resources/VoiceRuntime -> Contents/Helpers/qwen3_asr_server
    candidates.append(HERE.parents[1] / "Helpers/qwen3_asr_server")
    # Development tree: repo/VoiceRuntime -> repo/.build/omni-asr/Helpers/qwen3_asr_server
    candidates.append(HERE.parent / ".build/omni-asr/Helpers/qwen3_asr_server")
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
    searched = ", ".join(str(p) for p in candidates)
    raise FileNotFoundError(
        f"Native qwen3_asr_server binary not found (searched: {searched}). "
        "Run scripts/setup-omni-asr.sh or set VOICE_ASR_BACKEND=python to fall back."
    )


def resolve_omni_model() -> Path:
    """Locate the local Qwen3-ASR-1.7B-8bit model directory."""
    env_model = os.environ.get("VOICE_OMNI_ASR_MODEL", "").strip()
    candidates: list[Path] = []
    if env_model:
        candidates.append(Path(env_model).expanduser())
    candidates.append(
        Path.home() / "Library/Application Support/OhMyDive/models/qwen3-asr-1.7b-8bit"
    )
    candidates.append(Path.home() / ".cache/ohmydive-bench" / MODEL_REVISION)
    for candidate in candidates:
        if (candidate / "model.safetensors").is_file() and (
            candidate / "config.json"
        ).is_file():
            return candidate
    searched = ", ".join(str(p) for p in candidates)
    raise FileNotFoundError(
        f"Qwen3-ASR 1.7B 8bit model not found (searched: {searched}). "
        "Run scripts/setup-omni-asr.sh or set VOICE_ASR_BACKEND=python to fall back."
    )


def pcm16_to_wav(pcm: bytes, sample_rate: int = 16000) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(sample_rate)
        wav.writeframes(pcm)
    return buf.getvalue()


def join_parts(parts: Iterable[str]) -> str:
    out = ""
    for raw in parts:
        part = raw.strip()
        if not part:
            continue
        if not out:
            out = part
        elif _ASCII_BOUNDARY.search(out) and _ASCII_START.search(part):
            out = f"{out} {part}"
        else:
            out = f"{out}{part}"
    return out


class OmniASRWorker:
    """Async ASR adapter backed by SGLang Omni MLX native qwen3_asr_server.

    Implements the same `start()` / `one(**params)` / `close()` contract as `Worker`
    so `ASRInput` and `VoiceSession` keep VAD, Jev turn-taking, hold/resume, and
    desktop confirmation untouched.
    """

    def __init__(
        self,
        *,
        hotwords: HotwordStore | None = None,
        binary: Path | str | None = None,
        model_dir: Path | str | None = None,
        cache_limit_mb: int = 512,
        first_preview_wait_s: float = 0.35,
    ):
        self.kind = "asr"
        self.backend = "asr"
        self.engine = "omni_cpp"
        self.hotwords = hotwords or HotwordStore()
        self._binary_override = Path(binary).expanduser() if binary else None
        self._model_override = Path(model_dir).expanduser() if model_dir else None
        self._cache_limit_mb = cache_limit_mb
        self._first_preview_wait_s = first_preview_wait_s

        self.lock = asyncio.Lock()
        self.proc: asyncio.subprocess.Process | None = None
        self._http: aiohttp.ClientSession | None = None
        self._host = "127.0.0.1"
        self._port = 0

        # Active streaming utterance state (one stream at a time, matching StreamingASR)
        self.key = None
        self.offset = 0
        self._pcm = bytearray()
        self._ws: aiohttp.ClientWebSocketResponse | None = None
        self._ws_task: asyncio.Task | None = None
        self._session_id: str | None = None
        self._ws_final_prompt: str | None = None
        self._committed: dict[int, str] = {}
        self._live: dict[int, str] = {}
        self._preview_text = ""
        self._preview_event = asyncio.Event()
        self._waited_first_preview = False

    @property
    def base_url(self) -> str:
        return f"http://{self._host}:{self._port}"

    async def start(self) -> None:
        binary = self._binary_override or resolve_omni_binary()
        model_dir = self._model_override or resolve_omni_model()
        if not binary.is_file():
            raise FileNotFoundError(f"qwen3_asr_server binary not found: {binary}")
        if not (model_dir / "model.safetensors").is_file():
            raise FileNotFoundError(f"Qwen3-ASR model directory invalid: {model_dir}")

        env = {
            k: v
            for k, v in os.environ.items()
            if k in ("HOME", "PATH", "TMPDIR", "LANG", "DYLD_LIBRARY_PATH")
        }
        self.proc = await asyncio.create_subprocess_exec(
            str(binary),
            "--supervised",
            "--model-kind",
            "qwen3_asr",
            "--model-directory",
            str(model_dir),
            "--cache-limit-mb",
            str(self._cache_limit_mb),
            env=env,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=sys.stderr,
        )
        try:
            line = await asyncio.wait_for(self.proc.stdout.readline(), timeout=90)
        except TimeoutError as exc:
            await self.close()
            raise RuntimeError("qwen3_asr_server timed out during startup") from exc
        if not line:
            code = await self.proc.wait()
            raise RuntimeError(f"qwen3_asr_server exited early (code={code})")
        info = json.loads(line.decode("utf-8"))
        if info.get("event") != "ready" or info.get("host") not in (
            "127.0.0.1",
            "localhost",
        ):
            await self.close()
            raise RuntimeError(f"Unexpected qwen3_asr_server ready event: {info}")
        self._host = "127.0.0.1"
        self._port = int(info["port"])
        self._http = aiohttp.ClientSession(
            trust_env=False,
            timeout=aiohttp.ClientTimeout(total=30),
        )

    async def close(self) -> None:
        await self._close_stream()
        if self._http is not None:
            await self._http.close()
            self._http = None
        proc = self.proc
        self.proc = None
        if proc is not None and proc.returncode is None:
            try:
                if proc.stdin is not None and not proc.stdin.is_closing():
                    proc.stdin.write(b'{"command":"shutdown"}\n')
                    await proc.stdin.drain()
                    proc.stdin.close()
                await asyncio.wait_for(proc.wait(), timeout=5)
            except (TimeoutError, BrokenPipeError, ConnectionResetError):
                proc.kill()
                await proc.wait()

    async def _close_stream(self) -> None:
        ws = self._ws
        task = self._ws_task
        self._ws = None
        self._ws_task = None
        self._session_id = None
        self._ws_final_prompt = None
        if ws is not None and not ws.closed:
            try:
                # Server may not echo a WebSocket close frame; cap close timeout tightly.
                await asyncio.wait_for(ws.close(), timeout=0.5)
            except Exception:
                pass
        if task is not None:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    def _reset_segment(self) -> None:
        self.key = None
        self.offset = 0
        self._pcm.clear()
        self._committed.clear()
        self._live.clear()
        self._preview_text = ""
        self._preview_event.clear()
        self._waited_first_preview = False

    def _rebuild_preview(self) -> str:
        ids = sorted(set(self._committed) | set(self._live))
        parts = [
            self._committed[i] if i in self._committed else self._live[i]
            for i in ids
        ]
        return join_parts(parts)

    async def _read_ws(self, ws: aiohttp.ClientWebSocketResponse) -> None:
        try:
            async for msg in ws:
                if msg.type != aiohttp.WSMsgType.TEXT:
                    if msg.type in (
                        aiohttp.WSMsgType.CLOSE,
                        aiohttp.WSMsgType.CLOSED,
                        aiohttp.WSMsgType.ERROR,
                    ):
                        break
                    continue
                event = json.loads(msg.data)
                if event.get("type") == "transcription.segment":
                    seg_id = int(event.get("segment_id", 0))
                    text = str(event.get("text", ""))
                    if event.get("is_final"):
                        self._committed[seg_id] = text
                        self._live.pop(seg_id, None)
                    else:
                        self._live[seg_id] = text
                    self._preview_text = self._rebuild_preview()
                    if self._preview_text.strip():
                        self._preview_event.set()
        except asyncio.CancelledError:
            return
        except Exception:
            # Handle unclean close (e.g. server closing without a close frame).
            return

    async def _open_realtime(self, final_prompt: str) -> None:
        assert self._http is not None
        ws = await self._http.ws_connect(
            f"{self.base_url}/v1/realtime",
            heartbeat=None,
            receive_timeout=None,
        )
        session_cfg: dict[str, object] = {"turn_detection": None}
        if final_prompt:
            session_cfg["final_prompt"] = final_prompt
        await ws.send_json({"type": "session.update", "session": session_cfg})
        first = await asyncio.wait_for(ws.receive_json(), timeout=4.0)
        if first.get("type") != "transcription_session.updated":
            await ws.close()
            raise RuntimeError(f"Unexpected realtime handshake: {first}")
        self._ws = ws
        self._session_id = str(first["session_id"])
        self._ws_final_prompt = final_prompt
        self._ws_task = asyncio.create_task(self._read_ws(ws))

    async def _transcribe_final(self, pcm: bytes, prompt: str) -> str:
        if not pcm:
            return ""
        assert self._http is not None
        form = aiohttp.FormData()
        form.add_field("stream", "true")
        form.add_field("include_generation_metadata", "true")
        form.add_field("stop_at_end_of_text", "true")
        form.add_field("stop_on_token_loop", "true")
        form.add_field("max_new_tokens", "256")
        form.add_field("audio_layout", "voxt_swift")
        if prompt:
            form.add_field("prompt", prompt)
        if self._session_id:
            form.add_field("realtime_session", self._session_id)
            form.add_field("guess_auto_language", "true")
        form.add_field(
            "file",
            pcm16_to_wav(pcm),
            filename="audio.wav",
            content_type="audio/wav",
        )
        async with self._http.post(
            f"{self.base_url}/v1/audio/transcriptions",
            data=form,
        ) as resp:
            body = await resp.text()
            if resp.status != 200:
                raise RuntimeError(
                    f"qwen3_asr_server transcription failed ({resp.status}): {body[:250]}"
                )
        for line in body.splitlines():
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if not payload or not payload.startswith("{"):
                continue
            event = json.loads(payload)
            if event.get("type") == "transcript.text.done":
                return str(event.get("text", "")).strip()
        raise RuntimeError(f"Missing transcript.text.done in SSE response: {body[:250]}")

    def _active_prompt(self, override=None) -> str:
        if override is not None:
            return "\n".join(normalize_hotwords(override))
        return self.hotwords.prompt()

    async def one(self, **params) -> dict:
        async with self.lock:
            if self._http is None:
                raise RuntimeError("OmniASRWorker not started")

            key = params.get("stream")
            offset = int(params.get("offset", 0))

            if params.get("discard"):
                if key == self.key:
                    await self._close_stream()
                    self._reset_segment()
                return {"discarded": True}

            raw_pcm = params.get("pcm", b"")
            if isinstance(raw_pcm, str):
                pcm = base64.b64decode(raw_pcm)
            else:
                pcm = bytes(raw_pcm)

            final = bool(params.get("final", True))
            prompt = self._active_prompt(params.get("hotwords"))

            if offset == 0:
                await self._close_stream()
                self._reset_segment()
                self.key = key
                self.offset = 0
                if not final:
                    await self._open_realtime(prompt)

            if key != self.key or offset != self.offset:
                raise ValueError("ASR stream out of sync")

            if pcm:
                self._pcm.extend(pcm)
                self.offset += len(pcm) // 2
                # Only push audio to the realtime WS during non-final streaming.
                # Pushing the tail on final=True would queue an extra refresh right
                # ahead of the HTTP Final on the single-threaded C++ worker.
                if not final and self._ws is not None and not self._ws.closed:
                    try:
                        await self._ws.send_json(
                            {
                                "type": "input_audio_buffer.append",
                                "audio": base64.b64encode(pcm).decode("ascii"),
                            }
                        )
                    except Exception:
                        await self._close_stream()

            if not final:
                # Wait briefly once on the first substantive chunk so initial captions
                # surface immediately without ever stalling prepare_tail or finalize.
                if (
                    not self._preview_text
                    and not self._waited_first_preview
                    and len(self._pcm) >= 16000
                    and self._ws is not None
                    and not self._ws.closed
                ):
                    self._waited_first_preview = True
                    try:
                        await asyncio.wait_for(
                            self._preview_event.wait(),
                            timeout=self._first_preview_wait_s,
                        )
                    except TimeoutError:
                        pass
                return {"text": self._preview_text.strip(), "offset": self.offset}

            text = await self._transcribe_final(bytes(self._pcm), prompt)
            result = {"text": text, "offset": self.offset}
            if key is None:
                await self._close_stream()
                self._reset_segment()
            return result
