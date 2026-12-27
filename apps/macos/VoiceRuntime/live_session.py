"""Full-duplex host: foreground routing, asynchronous work and speech arbitration."""

import asyncio
import re
from time import monotonic

from duplex_voice.tasks import TaskManager
from duplex_voice.policy import STOP, GO_ON, compact, switches_topic
from duplex_voice.controller import SOCIAL, LOCAL_LINES
from fast_front import fast_answer
from live_tools import DAYS, WEATHER, SEARCH, CHANGE, CITIES, location, weather, search
from pipeline import lines
from voice_runtime import LocalSession

PAUSE = STOP | {
    "你先别说话",
    "先别说话",
    "先不要说话",
    "不要说话",
    "暂停一下",
    "先等一下",
    "等一会儿",
    "你等一下",
    "先暂停",
    "别播了",
    "等会再说",
    "等等",
}
CONTINUE = GO_ON | {
    "继续说",
    "继续讲",
    "接着讲",
    "你继续说",
    "接着讲吧",
    "继续吧",
    "继续播放",
    "你接着讲",
    "可以说了",
    "恢复播放",
    "接着说吧",
    "你继续吧",
    "恢复",
}
CANCEL = re.compile(
    r"(?:不用查|别查|不要查|不查了|取消.{0,6}(?:查询|搜索|任务|天气)|停止(?:查询|搜索)|^算了$|^取消$)"
)
STATUS = re.compile(
    r"(查得怎么样|查的怎么样|查到没|查到了?[吗没]|查好没|查好了吗|刚才.*结果|进度怎么样|结果呢|有结果吗)"
)
CHAT = re.compile(
    "你叫|你是谁|你是誰|名字.*好听|你多大|你在干嘛|你喜欢|聊聊天|陪我聊|你好吗|心情|好累|好无聊|很难过|开心吗"
)
DEEP = re.compile(
    r"深入|分析一下|详细|仔细想|认真想|帮我想想|推理|推导|思考一下|讲.*故事|写.*(?:故事|文章|诗|方案)"
)
DAY = re.compile("今天|明天|后天|今日|明日")


class LiveSession(LocalSession):
    def __init__(
        self,
        output,
        models,
        http,
        *,
        aec=None,
        fast_tool=fast_answer,
        weather_tool=weather,
        search_tool=search,
    ):
        super().__init__(output, models, http, aec=aec)
        self.http = http
        self.tasks = TaskManager()
        self.fast_tool = fast_tool
        self.weather_tool = weather_tool
        self.search_tool = search_tool
        self.paused = False
        self.current = None
        self.offset = 0
        self.suspended = None
        self.last_weather = None
        self.need_city = False
        self.idle_after = 0
        self.responder = self.compose
        self.wake = asyncio.Event()
        self._spec_qa = None

    async def ready(self, *, reference):
        await super().ready(reference=reference)
        self.spawn(self.events)
        self.spawn(self.schedule)

    async def events(self):
        while True:
            event = await self.tasks.events.get()
            await self.emit("task", **event)
            self.wake.set()

    async def schedule(self):
        # Only the speech owner can start playback. A tool never writes to audio.
        while True:
            await self.wake.wait()
            self.wake.clear()
            while not self.closed:
                job = next(
                    (
                        j
                        for j in self.tasks.active()
                        if j.state in ("completed", "failed")
                        and j.delivery == "waiting"
                    ),
                    None,
                )
                if not job:
                    break
                if (
                    self.paused
                    or self.busy
                    or self.frames
                    or self.hits
                    or self.pending
                    or self.previous_parts
                ):
                    break
                remaining = self.idle_after - monotonic()
                if remaining > 0:
                    await asyncio.sleep(remaining)
                    continue
                await self.announce(job)
                break

    async def announce(self, job):
        if job.state == "cancelled":
            return
        self.current = job
        self.offset = job.heard
        job.delivery = "speaking"
        self.tasks.publish(job)
        await super().respond("", announcement=job.id)

    async def emit(self, kind, **values):
        if kind == "resume":
            self.idle_after = monotonic() + 0.35
            self.wake.set()
            if self.paused:
                kind = "paused"
        if kind == "line":
            values["speech_id"] = self.turn
        await super().emit(kind, **values)

    async def feed(self, pcm, *, end_ms=None):
        blocked = bool(self.hits or self.frames)
        await super().feed(pcm, end_ms=end_ms)
        if blocked and not self.hits and not self.frames:
            self.wake.set()

    async def voice_control(self, text):
        name = compact(text)
        if not (
            name in PAUSE
            or (name in CONTINUE and (self.paused or self.busy or self.suspended))
        ):
            return False
        self.reset_input()
        if name in PAUSE:
            await self.pause()
        else:
            await self.resume()
        return True

    async def yield_floor(self):
        # Swift has paused its player already. Keep the cursor until the final
        # transcript tells us whether this was a pause, a correction or a new task.
        if self.busy:
            await self.emit("duck")

    async def pause(self):
        self.paused = True
        await self.emit("paused")

    async def resume(self):
        self.paused = False
        await self.emit("resume")
        if not self.busy and self.suspended and self.suspended.state != "cancelled":
            previous, self.suspended = self.suspended, None
            await self.announce(previous)
        self.wake.set()

    def release(self, finished):
        job = self.current
        if not job:
            return
        self.current = None
        if job.state == "cancelled":
            return
        job.heard = self.offset + self.heard
        job.delivery = "delivered" if finished else "interrupted"
        if not finished:
            self.suspended = job
        self.tasks.publish(job)

    async def stop(self):
        # super.respond() also calls stop before starting an announcement.
        if self.busy:
            self.release(False)
        await super().stop()
        self.idle_after = monotonic() + 0.4
        self.wake.set()

    def _is_readonly_fast_candidate(self, text: str) -> bool:
        name = compact(text)
        if not name:
            return False
        if name in PAUSE or name in CONTINUE:
            return False
        if CANCEL.search(name) or STATUS.search(name):
            return False
        if any(re.fullmatch(pattern, name) for pattern in SOCIAL.values()):
            return False
        if self.weather_request(text) is not None:
            return False
        if SEARCH.search(name) or DEEP.search(name):
            return False
        return True

    def _drop_spec_qa(self):
        entry = self._spec_qa
        self._spec_qa = None
        if entry is not None:
            _, _, task = entry
            if not task.done():
                task.cancel()

    async def start_speculative(self, spec_id: int, text: str, tier: str):
        if tier != "readonly" or self.busy or self.paused:
            return
        if not self._is_readonly_fast_candidate(text):
            return
        self._drop_spec_qa()
        candidate_history = (
            [{"role": "user", "content": text}]
            if switches_topic(text)
            else (self.history + [{"role": "user", "content": text}])[-16:]
        )

        async def prefetch():
            return await self.fast_tool(self.http, candidate_history)

        task = asyncio.create_task(prefetch())
        self._spec_qa = (spec_id, compact(text), task)
        await self.emit(
            "speculative",
            state="started",
            tier="readonly",
            spec_id=f"spec-{spec_id}",
            text=text,
        )

    async def _on_speculative_cancelled(self, spec_id: int, tier: str, reason: str):
        if self._spec_qa is not None and self._spec_qa[0] == spec_id:
            self._drop_spec_qa()
            await self.emit(
                "speculative",
                state="cancelled",
                tier="readonly",
                spec_id=f"spec-{spec_id}",
                reason=reason,
            )

    async def control(self, event):
        kind = event.get("kind")
        if kind == "pause":
            await self.pause()
            return
        if kind == "continue":
            await self.resume()
            return
        if kind == "cancel_task":
            job = self.tasks.jobs.get(event.get("task_id"))
            if job:
                self.tasks.cancel(job)
                if job is self.current:
                    await self.stop()
            return
        if kind == "hangup":
            for job in self.tasks.active():
                self.tasks.cancel(job)
            self.paused = self.need_city = False
            self.suspended = self.last_weather = None
            await super().control({"kind": "stop"})
            return
        if (
            kind == "played"
            and event.get("turn") == self.turn
            and self.busy
            and self.heard == len(self.lines)
        ):
            self.release(True)
            self.idle_after = monotonic() + 0.35
        if kind == "stop":
            self.paused = False
        await super().control(event)
        if kind in ("played", "stop", "mute"):
            self.wake.set()

    async def respond(self, text, *, timing=None, origin=None, local_line=None):
        name = compact(text)
        if name in PAUSE:
            await self.pause()
            return
        if name in CONTINUE and (self.paused or self.suspended or self.busy):
            await self.resume()
            return
        if CANCEL.search(name) and not CHANGE.search(name):
            candidates = [j for j in self.tasks.active() if j.kind not in ("desktop","notice")]
            if "天气" in name:
                candidates = [j for j in candidates if j.kind == "weather"]
            elif "查" in name or "搜索" in name:
                candidates = [j for j in candidates if j.kind in ("weather", "search")]
            city = next((city for city in CITIES if city in name), None)
            if city:
                candidates = [j for j in candidates if city in j.title]
            if "全部" not in name and "所有" not in name:
                candidates = candidates[-1:]
            for job in candidates:
                self.tasks.cancel(job)
            self.need_city = False
            local_line = "好的，已取消。" if candidates else "现在没有进行中的查询。"
        self.paused = False
        # A side question before the first sentence should not strand a pending
        # answer. Once playback starts, keep the normal explicit resume cursor.
        job = self.current
        if (
            job
            and job.kind == "answer"
            and job.state == "running"
            and not self.lines
            and not self.offset
            and name not in STOP
            and not switches_topic(text)
        ):
            self.current = None
            job.delivery = "waiting"
            self.tasks.publish(job)
        # VoiceSession snapshots the confirmed turn after committing heard lines.
        # Announcements use the same playback cursor and add no synthetic user.
        await super().respond(text, timing=timing, origin=origin, local_line=local_line)

    def weather_request(self, text):
        name = compact(text)
        city = location(text)
        correction = bool(
            self.last_weather
            and CHANGE.search(name)
            and (
                city in CITIES
                or WEATHER.search(name)
                or DAY.search(name)
                or re.fullmatch(
                    r"(?:等等|不对)?(?:改成|换成|改查|改为)[一-龥]{2,5}", name
                )
            )
        )
        follow = self.last_weather and (
            re.fullmatch(r"(那)?(今天|明天|后天)(的)?(呢|怎么样|如何)?", name)
            or (name.endswith("呢") and city in CITIES)
        )
        explicit = WEATHER.search(name)
        if not (
            explicit
            or correction
            or follow
            or (
                self.need_city
                and city
                and not CHAT.search(name)
                and (city in CITIES or (len(name) <= 6 and not SEARCH.search(name)))
            )
        ):
            return None
        day = 2 if "后天" in name else 1 if "明天" in name or "明日" in name else 0
        if (
            self.last_weather
            and not city
            and (follow or DAY.search(name) or correction)
        ):
            city = self.last_weather[0]
        if (
            self.last_weather
            and (correction or follow or self.need_city)
            and not DAY.search(name)
        ):
            day = self.last_weather[1]
        return city, day, correction

    async def route(self, messages, metrics):
        text = messages[-1]["content"]
        name = compact(text)
        if STATUS.search(name):
            job = next(
                (
                    j
                    for j in reversed(list(self.tasks.jobs.values()))
                    if j.kind != "answer"
                ),
                None,
            )
            if not job:
                return "还没有查询记录。"
            if job.state == "cancelled":
                return "上一次查询已经取消了。"
            if job.state == "running":
                return "还在查，有结果我就告诉你。"
            if job.delivery == "waiting":
                return "查到了。"
            return "".join(job.lines)
        for key, pattern in SOCIAL.items():
            if re.fullmatch(pattern, name):
                return LOCAL_LINES[key]
        request = self.weather_request(text)
        if request:
            city, day, correction = request
            if re.search(
                "周末|下周|大后天|星期|昨天|一周|未来|下个月|[0-9]月[0-9]", name
            ):
                return "天气预报目前能查今天、明天和后天，你想查哪天？"
            if not city:
                self.need_city = True
                self.last_weather = ("", day)
                return "想查哪个城市的天气？"
            if correction:
                for job in reversed(self.tasks.active()):
                    if job.kind == "weather":
                        self.tasks.cancel(job)
                        break
            self.need_city = False
            self.last_weather = city, day
            self.tasks.start(
                "weather",
                city + DAYS[day] + "天气",
                lambda job: self.weather_tool(job, city, day),
            )
            return f"好，改查{city}。" if correction else "好，我查一下。"
        if SEARCH.search(name):
            reply = "#SEARCH"
        elif DEEP.search(name):
            self._drop_spec_qa()
            return None
        else:
            started = monotonic()
            spec_entry = self._spec_qa
            self._spec_qa = None
            if spec_entry is not None and spec_entry[1] == name:
                spec_id, _, spec_task = spec_entry
                was_ready = spec_task.done()
                try:
                    reply = await spec_task
                    metrics["speculative_hit"] = 1
                    metrics["speculative_ready"] = int(was_ready)
                    await self.emit(
                        "speculative",
                        state="hit",
                        tier="readonly",
                        spec_id=f"spec-{spec_id}",
                    )
                except asyncio.CancelledError:
                    try:
                        reply = await self.fast_tool(self.http, messages)
                    except Exception:
                        return "暂时没能回答，请再试一次。"
                except Exception:
                    return "暂时没能回答，请再试一次。"
                finally:
                    metrics["fast_ms"] = round((monotonic() - started) * 1000)
            else:
                if spec_entry is not None and not spec_entry[2].done():
                    spec_entry[2].cancel()
                try:
                    reply = await self.fast_tool(self.http, messages)
                except Exception:
                    return "暂时没能回答，请再试一次。"
                finally:
                    metrics["fast_ms"] = round((monotonic() - started) * 1000)
        if reply == "#SEARCH":
            self.tasks.start(
                "search",
                "联网搜索 · " + text[:20],
                lambda job: self.search_tool(job, self.http, text),
            )
            return "我搜一下。"
        return None if reply == "#THINK" else reply

    async def compose(self, history, send, line):
        if self.current is None:
            start = monotonic()
            metrics = {}
            answer = line or await self.route(history, metrics)
            metrics["front_ms"] = round((monotonic() - start) * 1000)
            await send("metrics", metrics)
            if answer:
                await send("line",answer)
                await send("line_end",None)
                return metrics
            text = history[-1]["content"]

            async def generate(job):
                def elapsed():
                    return round((monotonic() - job.created) * 1000, 2)

                async for sentence, _ in lines(
                    self.http, history, job.metrics, elapsed, thinking=True
                ):
                    job.metrics.setdefault("first_line_ms", elapsed())
                    job.append(sentence)
                job.metrics["llm_end_ms"] = elapsed()

            self.current = self.tasks.start("answer", text[:18], generate, auto=False)
            self.offset = 0
        job = self.current
        async for sentence in job.read(self.offset):
            await send("line",sentence)
            await send("line_end",None)
        return job.metrics

    async def close(self):
        self._drop_spec_qa()
        await self.tasks.close()
        await super().close()
