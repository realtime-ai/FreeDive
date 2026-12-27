"""Offline checks for speech arbitration, shared conversation and tool cancellation."""

import asyncio
import json

import httpx2
from unittest import IsolatedAsyncioTestCase, main
from unittest.mock import AsyncMock

from fast_front import fast_answer
from skydive import SkySession as LiveSession
from live_tools import location, search


class Live(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.gate = asyncio.Event()
        self.output = AsyncMock()
        self.fast = AsyncMock(return_value="我叫OhMyDive。")

        async def forecast(job, city, day):
            await self.gate.wait()
            job.append(city + "第一句。")
            job.append(city + "第二句。")

        self.s = LiveSession(
            self.output,
            [AsyncMock(), AsyncMock()],
            None,
            weather_tool=forecast,
            fast_tool=self.fast,
        )
        await self.s.ready(reference=False)
        self.addAsyncCleanup(self.s.close)

    async def say(self, text):
        await self.s.control(dict(kind="text", text=text))
        if self.s.answer:
            await self.s.answer

    async def played(self):
        s = self.s
        await s.control(dict(kind="heard", turn=s.turn, index=len(s.lines)))
        await s.control(dict(kind="played", turn=s.turn))

    async def announced(self):
        async with asyncio.timeout(2):
            while not self.s.current:
                await asyncio.sleep(0.01)
        await self.s.answer

    async def test_chat_while_waiting(self):
        await self.say("查询北京天气")
        (job,) = self.s.tasks.active()
        await self.say("你叫什么名字")
        self.assertEqual(self.s.lines, ["我叫OhMyDive。"])
        self.fast.assert_awaited_once()
        self.gate.set()
        await job.runner
        self.assertEqual(job.delivery, "waiting")
        self.s.frames = [b"speech"]
        await self.played()
        await asyncio.sleep(0.5)
        self.assertIsNone(self.s.current)
        self.s.reset_input()
        await self.s.emit("resume")
        await self.announced()
        self.assertEqual(self.s.lines, job.lines)
        await self.played()
        self.assertEqual(job.delivery, "delivered")
        self.assertFalse(self.s.tasks.active())

    async def test_pause_is_not_cancel(self):
        await self.say("查北京天气")
        (task,) = self.s.tasks.active()
        await self.played()
        self.assertTrue(await self.s.voice_control("你先别说话。"))
        self.gate.set()
        await task.runner
        await asyncio.sleep(0.5)
        self.assertEqual(task.delivery, "waiting")
        self.assertTrue(await self.s.voice_control("继续。"))
        await self.announced()
        turn = self.s.turn
        await self.s.voice_control("暂停")
        await self.s.voice_control("接着讲")
        self.assertEqual(turn, self.s.turn)
        self.assertTrue(self.s.busy)
        await self.played()

    async def test_correction_and_cancel(self):
        await self.say("查天气")
        self.assertIn("城市", "".join(self.s.lines))
        self.assertFalse(self.s.tasks.jobs)
        await self.say("北京")
        (first,) = self.s.tasks.active()
        await self.say("等等改成上海")
        (second,) = self.s.tasks.active()
        self.assertEqual(first.state, "cancelled")
        self.assertIn("上海", second.title)
        await self.say("算了，不用查了。")
        self.assertEqual(second.state, "cancelled")
        self.gate.set()
        await self.played()
        self.assertFalse(self.s.tasks.active())
        self.assertEqual(first.lines + second.lines, [])

    async def test_resume_after_interruption(self):
        self.gate.set()
        await self.say("北京天气")
        await self.played()
        await self.announced()
        await self.s.control(dict(kind="heard", turn=self.s.turn, index=1))
        await self.say("你叫什么名字")
        await self.played()
        await self.say("接着讲")
        self.assertEqual(self.s.lines, ["北京第二句。"])
        await self.played()

    async def test_concurrent_hangup(self):
        await self.say("查北京天气")
        await self.say("再查上海天气")
        first, second = self.s.tasks.active()
        await self.s.control(dict(kind="cancel_task", task_id=first.id))
        self.assertEqual(first.state, "cancelled")
        self.assertEqual(second.state, "running")
        await self.s.control(dict(kind="hangup"))
        self.assertEqual(second.state, "cancelled")
        self.assertFalse(self.s.busy)

    async def test_search_rejects_unverified_result(self):
        http = AsyncMock()
        from unittest.mock import Mock

        response = Mock()
        response.json.return_value = {
            "choices": [{"finish_reason": "stop", "message": {"content": "捏造的答案"}}]
        }
        http.post.return_value = response
        job = self.s.tasks.start(
            "search", "测试", lambda job: search(job, http, "查询")
        )
        await job.runner
        self.assertEqual(job.state, "failed")
        self.assertNotIn("捏造", "".join(job.lines))

    async def test_shared_context_and_reasoning_filter(self):
        bodies = []

        def serve(req):
            body = json.loads(req.content)
            bodies.append(body)
            if body.get("stream"):
                chunks = [
                    {"reasoning_content": "不可朗读"},
                    {"content": "薄荷色。未听完。"},
                ]
                sse = "".join(
                    "data: " + json.dumps({"choices": [{"delta": d}]}) + "\n"
                    for d in chunks
                )
                return httpx2.Response(200, text=sse + "data: [DONE]\n")
            answer = ["记住了。", "#THINK", "", "薄荷色。"][len(bodies) - 1]
            return httpx2.Response(
                200,
                json={
                    "choices": [
                        {"message": {"content": answer}, "finish_reason": "stop"}
                    ]
                },
            )

        async with httpx2.AsyncClient(transport=httpx2.MockTransport(serve)) as http:
            self.s.http = http
            self.s.fast_tool = fast_answer
            await self.s.emit("partial", text="半句话")
            await self.s.emit("hold", text="未确认")
            self.assertFalse(bodies)
            await self.say("猫叫青柠")
            await self.played()
            await self.say("它适合什么颜色，说说原因")
            self.assertEqual(self.s.lines, ["薄荷色。", "未听完。"])
            await self.s.control(dict(kind="heard", turn=self.s.turn, index=1))
            await self.say("刚才什么颜色")
        fast, handoff, think, recall = bodies
        self.assertEqual(fast["thinking"]["type"], "disabled")
        self.assertEqual(fast["max_tokens"], 32)
        self.assertEqual(think["thinking"]["type"], "enabled")
        self.assertEqual(think["reasoning_effort"], "high")
        self.assertEqual(handoff["messages"][1:], think["messages"][1:])
        self.assertEqual(
            [m["content"] for m in recall["messages"][1:]],
            [
                "猫叫青柠",
                "记住了。",
                "它适合什么颜色，说说原因",
                "薄荷色。",
                "刚才什么颜色",
            ],
        )

    async def test_thinking_survives_side_question(self):
        from unittest.mock import patch

        started = asyncio.Event()
        snapshots = []

        async def delay(http, history, stats, elapsed, *, thinking):
            snapshots.append(history)
            started.set()
            await self.gate.wait()
            yield "分析完了。", "end"

        with patch("live_session.lines", delay):
            await self.s.control(dict(kind="text", text="详细分析一下"))
            await asyncio.wait_for(started.wait(), 1)
            job = self.s.current
            await self.say("你叫什么名字")
            self.assertEqual(job.delivery, "waiting")
            self.gate.set()
            await job.runner
            self.assertEqual(len(snapshots[0]), 1)
            await self.played()
            await self.announced()
            self.assertEqual(self.s.lines, ["分析完了。"])
            await self.played()
            self.assertEqual(self.s.history[-1]["content"], "分析完了。")

    async def test_no_partial_or_duplicate_answer_on_failure(self):
        self.fast.side_effect = TimeoutError()
        await self.say("你好")
        self.fast.assert_not_awaited()
        await self.played()
        await self.say("换个话题，说点开心的")
        self.assertEqual(len(self.fast.await_args.args[1]), 1)
        self.assertIn("再试", self.s.lines[0])
        self.assertFalse(self.s.tasks.jobs)

    def test_places(self):
        self.assertEqual(location("帮我查一下今天的天气"), "")
        self.assertEqual(location("北京，不对，改成上海明天"), "上海")
        self.assertEqual(location("哈尔滨会下雪吗？"), "哈尔滨")


if __name__ == "__main__":
    main()
