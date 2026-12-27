"""Private JSON lines over the two pipes owned by the macOS app."""

import asyncio
import base64
from datetime import datetime
import json
import os
from pathlib import Path
import sys

from duplex_voice import AudioFrame
from skydive import SkySession
from voice_runtime import runtime


def _voice_log_path() -> Path | None:
    if os.environ.get("SKYDIVE_CHECK"):
        return None
    p = Path.home() / "Library/Application Support/SkyDive/last-voice.log"
    try:
        p.parent.mkdir(parents=True, exist_ok=True)
        return p
    except OSError:
        return None


def _log_voice(path: Path | None, line: str) -> None:
    if path is None:
        return
    try:
        ts = datetime.now().strftime("%H:%M:%S.%f")[:-3]
        with path.open("a", encoding="utf-8") as f:
            f.write(f"[{ts}] {line}\n")
    except OSError:
        pass


class PipeOutput:
    def __init__(self, log_path: Path | None = None):
        self.log_path = log_path

    async def event(self, message):
        kind = message.get("kind")
        if kind in (
            "ready",
            "judge",
            "user",
            "hold",
            "speculative",
            "desktop_preplan",
            "desktop_preplan_cancel",
            "desktop_start",
            "desktop_cancel",
            "line",
            "error",
            "fatal",
        ):
            summary = {
                k: v
                for k, v in message.items()
                if k in (
                    "kind",
                    "mode",
                    "text",
                    "action",
                    "reason",
                    "done_p",
                    "state",
                    "tier",
                    "spec_id",
                    "asr_engine",
                    "jev_engine",
                )
            }
            _log_voice(self.log_path, f"OUT {json.dumps(summary, ensure_ascii=False)}")
        print(json.dumps(message, ensure_ascii=False), flush=True)


async def dispatch(session, message, *, reference, log_path=None):
    kind = message["kind"]
    if kind not in ("mic", "render"):
        if kind not in ("heard", "played"):
            _log_voice(log_path, f"IN  {json.dumps(message, ensure_ascii=False)}")
        await session.control(message)
        return
    pcm = base64.b64decode(message["pcm"], validate=True)
    if len(pcm) != 1024:
        raise ValueError("Expected 32 ms mono PCM16")
    if kind == "render":
        if reference:
            session.render(AudioFrame(pcm, message["end_ms"]))
    else:
        await session.feed(pcm, end_ms=message["end_ms"] if reference else None)


async def serve(output, incoming, *, aec_factory=None):
    async def progress(name):
        await output.event({"kind": "loaded", "name": name})

    async with runtime(progress) as handles:
        aec = aec_factory() if aec_factory else None
        session = SkySession(output, *handles, aec=aec)
        try:
            await session.ready(reference=aec is not None)
            while True:
                await dispatch(
                    session,
                    await incoming.get(),
                    reference=aec is not None,
                    log_path=getattr(output, "log_path", None),
                )
        finally:
            await session.close()


async def read_input(incoming):
    reader = asyncio.StreamReader()
    loop = asyncio.get_running_loop()
    transport, _ = await loop.connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer
    )
    try:
        while line := await reader.readline():
            await incoming.put(json.loads(line))
    finally:
        transport.close()


async def main(*, aec_factory=None):
    log_path = _voice_log_path()
    if log_path is not None:
        try:
            log_path.write_text("", encoding="utf-8")
        except OSError:
            pass
    output = PipeOutput(log_path)
    if not os.environ.get("DEEPSEEK_API_KEY"):
        await output.event(
            {
                "kind": "fatal",
                "text": "缺少 DeepSeek 配置。",
            }
        )
        return
    incoming = asyncio.Queue(maxsize=64)
    # EOF also cancels model warm-up if the window closes before ready.
    tasks = [
        asyncio.create_task(read_input(incoming)),
        asyncio.create_task(serve(output, incoming, aec_factory=aec_factory)),
    ]
    done, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    for task in pending:
        task.cancel()
    await asyncio.gather(*pending, return_exceptions=True)
    for task in done:
        task.result()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except BrokenPipeError:
        pass
    except Exception as exc:
        print(
            json.dumps(
                {
                    "kind": "fatal",
                    "text": f"本地引擎异常（{type(exc).__name__}），请检查模型和运行环境。",
                }
            ),
            flush=True,
        )
        raise
