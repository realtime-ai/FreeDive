"""Asynchronous local inference and text-only DeepSeek streaming."""

import asyncio
import base64
import json
import os
import re
import sys
from pathlib import Path

import httpx2

HERE = Path(__file__).resolve().parent
OUTPUT = HERE.parents[1] / "outputs/duplex"
SYSTEM = """你是实时中文语音助手，直接自然地回答。只输出简体中文。
第一句用三到八个汉字给出有用的简短回应，句末立即输出真实换行符。
接着补充一到两句，每句十到二十个汉字，每行只说一句。无需重复用户的话。
不要使用标题、列表、表情或特殊格式。没有联网查询或执行操作的能力，不要假装已经执行。"""
MODEL = "deepseek-flash"


class Worker:
    def __init__(self, kind):
        self.kind = kind
        self.lock = asyncio.Lock()
        self.ticket = 0

    async def start(self):
        exe = sys.executable
        if self.kind == "jev":
            candidate = os.getenv(
                "VOICE_JEV_PYTHON", str(Path.home() / "jev-bench/venv-mlx/bin/python")
            )
            if Path(candidate).is_file():
                exe = candidate
        env = {
            k: v
            for k, v in os.environ.items()
            if k in ("HOME", "PATH", "TMPDIR", "LANG") or k.startswith("VOICE_")
        }
        env.update(PYTHONDONTWRITEBYTECODE="1", HF_HUB_OFFLINE="1", TOKENIZERS_PARALLELISM="false")
        self.proc = await asyncio.create_subprocess_exec(
            exe,
            "-u",
            str(HERE / "worker.py"),
            self.kind,
            env=env,
            limit=2**20,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
        )
        info = await asyncio.wait_for(self.read(), 100)
        self.backend = info.get("backend", "unknown")
        self.engine = info.get("engine", self.backend)
        if not info.get("ready"):
            raise RuntimeError(f"{self.kind} initialization failed")

    async def read(self):
        line = await self.proc.stdout.readline()
        if not line:
            raise RuntimeError(f"{self.kind} worker stopped")
        return json.loads(line)

    async def close(self):
        if hasattr(self, "proc") and self.proc.returncode is None:
            self.proc.stdin.close()
            try:
                await asyncio.wait_for(self.proc.communicate(), 2)
            except TimeoutError:
                self.proc.kill()
                await self.proc.communicate()

    async def stream(self, **params):
        async with self.lock:
            self.ticket += 1
            key = self.ticket
            if "pcm" in params:
                params["pcm"] = base64.b64encode(params["pcm"]).decode()
            pipe = self.proc.stdin
            pipe.write(json.dumps({"id": key, **params}).encode() + b"\n")
            complete = False
            try:
                await pipe.drain()
                while True:
                    msg = await self.read()
                    if msg["id"] != key:
                        continue
                    if "error" in msg:
                        raise RuntimeError(msg["error"])
                    if msg.get("end"):
                        complete = True
                        return
                    yield msg
            finally:
                if not complete and not pipe.is_closing():
                    pipe.write(json.dumps({"cancel": key}).encode() + b"\n")

    async def one(self, **params):
        (result,) = [msg async for msg in self.stream(**params)]
        return result


def client():
    return httpx2.AsyncClient(
        headers={"Authorization": "Bearer " + os.environ["DEEPSEEK_API_KEY"]},
        timeout=20,
        limits=httpx2.Limits(keepalive_expiry=60),
    )


THINKING = dict(thinking={"type": "enabled"}, reasoning_effort="high", max_tokens=2048)


async def lines(http, history, stats, elapsed, *, thinking=False):
    mode = THINKING if thinking else dict(thinking={"type": "disabled"}, max_tokens=180)
    prompt = SYSTEM
    if thinking:
        prompt = """你是中文语音助手OhMyDive。只回答最后一个问题，前文仅作参考。直接给出口语化回答。
每句结束后立即输出真实换行符，总长不超过二百字。不要输出思考过程、标题、列表或格式标记。
没有联网或执行操作的能力，不能假装已经执行。"""

    body = dict(
        model=MODEL,
        **mode,
        stream=True,
        messages=[{"role": "system", "content": prompt}, *history],
    )
    pending = ""
    async with http.stream(
        "POST", "https://api.deepseek.com/chat/completions", json=body
    ) as resp:
        resp.raise_for_status()
        stats["headers_ms"] = elapsed()
        async for line in resp.aiter_lines():
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if payload == "[DONE]":
                break
            obj = json.loads(payload)
            if "error" in obj:
                raise RuntimeError("DeepSeek stream failed")
            if obj.get("usage"):
                stats["usage"] = obj["usage"]
            if not obj.get("choices"):
                continue
            choice = obj["choices"][0]
            text = choice["delta"].get("content") or ""
            if text.strip():
                stats.setdefault("first_text_ms", elapsed())
            # Spoken replies sometimes arrive as an entire paragraph.
            # Keep punctuation and allow the normal newline parser to flush it.
            if thinking:
                text = re.sub(r"([。！？]+)", r"\1\n", text)
            pending += text
            while "\n" in pending:
                part, pending = pending.split("\n", 1)
                if part.strip():
                    yield part.strip(), "newline"
            if choice.get("finish_reason") not in (None, "stop"):
                raise RuntimeError("Incomplete DeepSeek reply")
        else:
            raise RuntimeError("DeepSeek stream ended unexpectedly")
    if pending.strip():
        yield pending.strip(), "end"


