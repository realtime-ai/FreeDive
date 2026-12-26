"""Speculative decisions are local, disposable and tied to an exact transcript."""

import asyncio
from dataclasses import dataclass
import re
from time import monotonic

from .policy import Decision, STOP, compact, unfinished

LOCAL_LINES = {
    "greet": "你好呀！",
    "presence": "我在，你说。",
    "thanks": "不客气。",
    "bye": "好，再见。",
}
# Only permit simple social speech acts to bypass the reasoning backend.
SOCIAL = {
    "greet": r"(?:(?:你|您|大家)好|嗨|哈喽|早上好|下午好|晚上好|早安|hello|hi)[啊呀哇吗]?",
    "presence": r"(?:喂+|你?在吗|你?还在吗|你?在不在|你?能?听[见到](?:我(?:说话|的声音)?)?吗|听得见吗|你?能听清吗)",
    "thanks": r"(?:好[的嘞]?|嗯)?(?:非常|太|真是)?(?:谢谢|多谢|感谢)(?:你|您|啦|了|啊|呀|哦|哈)*",
    "bye": r"(?:好[的嘞]?)?(?:再见|拜拜|下次见|回头见|晚安|明天见)(?:啦|了|啊|呀|哦|明天见)?",
}
CORRECTION = re.compile(r"^(不对|换个话题|我的意思是|我是说|改成|纠正一下|说错了)")
INCOMPLETE = re.compile(
    r"(?:一张|一份|一位|一条|一本|一个|我想订|我打算|我准备|我是说|要不然|假设|之后再|说到|要去|的话就|先让我|你能帮我把)$"
)
ACK_ONLY = re.compile(
    r"(?:嗯+|对+|好+|不错|说得不错|有道理|是这样|我明白了|知道了|原来如此|没错|懂了|确实|这样啊)[啊呀呢哦]*"
)


@dataclass(frozen=True)
class Plan:
    decision: Decision
    line: str | None = None


def combine(base, text, overlap, prediction):
    """The local model can delay a submission but never force a Jev hold online."""
    if base.action in ("stop", "ignore"):
        return Plan(base)
    name = compact(text)
    route = prediction.get("route")
    score = prediction.get("score", 0)
    if (
        route == "stop"
        and score >= 0.8
        and re.fullmatch(
            r"(?:麻烦|请)?(?:先)?(?:停一下|安静|别说话|不要说了|听我说)", name
        )
    ):
        return Plan(Decision("stop", "本地识别到暂停请求"))
    if route == "ack" and overlap and score >= 0.7 and ACK_ONLY.fullmatch(name):
        return Plan(Decision("ignore", "本地判断为附和"))
    if base.action != "answer":
        return Plan(base)
    # Unambiguous device checks stay on the device even under timeout.
    if re.fullmatch(SOCIAL["presence"], name):
        return Plan(Decision("local", "本地在线确认"), LOCAL_LINES["presence"])
    if route in LOCAL_LINES:
        for key, pattern in SOCIAL.items():
            if re.fullmatch(pattern, name) and (
                key == route or {key, route} == {"presence", "greet"}
            ):
                return Plan(Decision("local", "本地简短回应"), LOCAL_LINES[key])
    if (
        route == "hold"
        and score >= 0.8
        and (
            INCOMPLETE.search(name)
            or (
                len(name) < 7
                and not CORRECTION.match(name)
                and not re.search(r"[吗呢么谁几啥哪何怎？?]", text)
                and not re.search(
                    r"^(请|帮|讲|给|说|查|介绍|推荐|解释|翻译|继续)", name
                )
            )
        )
    ):
        return Plan(Decision("hold", "本地判断还需要下文"))
    if route == "correct" or CORRECTION.match(name):
        return Plan(Decision("answer", "按修正后的请求回答"))
    return Plan(base)


class Planner:
    def __init__(self, model, budget_ms=100):
        self.model = model
        self.budget_ms = budget_ms
        self.clear()

    def clear(self):
        if getattr(self, "job", None) and not self.job.done():
            self.job.cancel()
        self.job = self.key = None
        self.calls = 0

    async def _run(self, text, overlap, context):
        start = monotonic()
        try:
            result = await asyncio.wait_for(
                self.model.one(text=text, overlap=overlap, context=context),
                timeout=0.65,
            )
            if not isinstance(result.get("route"), str) or not isinstance(
                result.get("score"), (float, int)
            ):
                raise ValueError("invalid controller response")
        except Exception:
            result = {"route": "fallback", "score": 0}
        result["elapsed_ms"] = round((monotonic() - start) * 1000, 2)
        return result

    def preview(self, text, overlap, context):
        if (
            self.model is None
            or not compact(text)
            or compact(text) in STOP
            or unfinished(text)
        ):
            return
        key = (text.strip(), overlap, context)
        if key == self.key:
            return
        self.clear_job()
        self.key = key
        self.calls += 1
        self.job = asyncio.create_task(self._run(*key))

    def clear_job(self):
        if self.job and not self.job.done():
            self.job.cancel()
        self.key = self.job = None

    async def resolve(self, text, overlap, context, timing):
        start = monotonic()
        self.preview(text, overlap, context)
        job = self.job
        if not job or self.key != (text.strip(), overlap, context):
            return {}
        ready = job.done()
        try:
            result = await asyncio.wait_for(asyncio.shield(job), self.budget_ms / 1000)
        except TimeoutError:
            result = {"route": "timeout", "score": 0}
        timing.update(
            controller_wait_ms=round((monotonic() - start) * 1000, 2),
            controller_calls=self.calls,
            controller_ready=int(ready),
        )
        if "elapsed_ms" in result:
            timing["controller_ms"] = result["elapsed_ms"]
        if "compute_ms" in result:
            timing["controller_compute_ms"] = result["compute_ms"]
        return result
