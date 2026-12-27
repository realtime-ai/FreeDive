"""Real local models, synthetic microphone PCM and a controlled desktop peer."""

from pathlib import Path
import sys, os, asyncio, json, base64, wave, time
import numpy as np
from scipy.signal import resample_poly

base = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(base / "VoiceRuntime"))
os.environ.setdefault("VOICE_ROOT", str(Path.home() / "Code" / "Qwen-Audio-Jev"))
os.environ["DEEPSEEK_API_KEY"] = "offline-test"
os.environ["SKYDIVE_CHECK"] = "1"
from native_host import serve, PipeOutput


class Output(PipeOutput):
    def __init__(self, q):
        self.q = q
        self.messages = []
        self.stream = asyncio.Queue()

    async def event(self, m):
        k = m["kind"]
        turn = m.get("turn", 0)
        assert k not in ("pcm","cue"), "Unexpected output audio"
        if k == "line_end":
            await self.q.put(dict(kind="heard", index=m["index"], turn=turn))
        if k == "done":
            await self.q.put(dict(kind="played", turn=turn))
        self.messages.append(m)
        print(k, m.get("name", ""), m.get("text", ""), m.get("task_id", ""), flush=True)
        self.stream.put_nowait(m)

    async def until(self, k):
        while True:
            m = await self.stream.get()
            if m["kind"] == "error":
                raise RuntimeError(m)
            if m["kind"] == k:
                return m


async def play(q, name):
    with wave.open(str(base / "fixtures/voice" / f"{name}.wav")) as f:
        samples = resample_poly(
            np.frombuffer(f.readframes(f.getnframes()), "<i2").astype("f"), 2, 3
        ).astype("<i2")
    pcm = bytes(10240) + samples.tobytes() + bytes(1024 * 58)
    for i in range(0, len(pcm) - 1023, 1024):
        await q.put(dict(kind="mic", pcm=base64.b64encode(pcm[i : i + 1024]).decode()))
        await asyncio.sleep(0.032)


async def scenario(out, q):
    await out.until("ready")
    loaded = [m["name"] for m in out.messages if m["kind"] == "loaded"]
    assert loaded in (["asr", "jev"], ["asr", "acoustic"]), loaded
    if os.getenv("REQUIRE_JEV") == "1" and loaded[-1] != "jev":
        raise RuntimeError("Jev required, but local worker uses acoustic fallback")
    await play(q, "calculator")
    first = await out.until("desktop_start")
    assert "计算器" in first["text"] and first["mode"] == "execute"
    await q.put(
        dict(
            kind="desktop_progress",
            task_id=first["task_id"],
            phase="working",
            text="测试进行中",
        )
    )
    await out.until("done")
    await play(q,"stop")
    assert (await out.until("desktop_cancel"))["task_id"] == first["task_id"]
    await q.put(
        dict(kind="desktop_result", task_id=first["task_id"], text="过期的结果")
    )
    await play(q, "guide")
    guide = await out.until("desktop_start")
    assert guide["mode"] == "guide"
    await q.put(
        dict(
            kind="desktop_progress",
            task_id=guide["task_id"],
            phase="guide",
            text="请打开计算器。",
        )
    )
    while (await out.until("line"))["text"] != "请打开计算器。":
        pass
    await q.put(dict(kind="text", text="下一步"))
    await out.until("desktop_next")
    await q.put(
        dict(kind="desktop_result", task_id=guide["task_id"], text="已完成指引。")
    )
    while (await out.until("line"))["text"] != "已完成指引。":
        pass
    await out.until("done")
    assert all(m.get("text") != "过期的结果" for m in out.messages)
    kinds = [m["kind"] for m in out.messages]
    assert kinds.index("partial") < kinds.index("judge") < kinds.index("desktop_start")
    assert kinds.count("desktop_start") == 2 and kinds.count("desktop_cancel") == 1
    assert [m["text"] for m in out.messages if m["kind"] == "user"][0] == first["text"] or "计算器" in next(m["text"] for m in out.messages if m["kind"] == "user")
    print("PASS: voice interruption, guide advance, text result, no audio output")


async def main():
    q = asyncio.Queue(64)
    out = Output(q)
    service = asyncio.create_task(serve(out, q))
    test = asyncio.create_task(scenario(out, q))
    try:
        done, _ = await asyncio.wait(
            [service, test], timeout=180, return_when=asyncio.FIRST_COMPLETED
        )
        assert done, "timed out"
        for t in done:
            t.result()
    finally:
        for t in [service, test]:
            t.cancel()
        await asyncio.gather(service, test, return_exceptions=True)


asyncio.run(main())
