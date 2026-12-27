"""Run with python -m unittest discover -s tests. No models or network."""

import asyncio
from unittest import IsolatedAsyncioTestCase
from unittest.mock import AsyncMock, Mock

from duplex_voice import AudioFrame, VoiceSession
from duplex_voice.policy import Decision
from duplex_voice.controller import Planner, combine


class Core(IsolatedAsyncioTestCase):
    async def test_topic_switch_does_not_reissue_interrupted_task(self):
        s = self.session()
        await s.respond("讲个故事。")
        await s.answer
        await s.respond("换个话题，猫为什么会打呼噜？")
        await s.answer
        self.assertEqual(
            s.responder.await_args.args[0],
            [{"role": "user", "content": "换个话题，猫为什么会打呼噜？"}],
        )
        self.assertEqual(len(s.history), 2)

    def session(self, text="你好。", route="greet", aec=None):
        async def generate(history, send, line):
            await send("line", line or "测试回答")
            await send("line_end", None)
            return {}

        asr, jev, controller = AsyncMock(), AsyncMock(), AsyncMock()
        asr.one.return_value = {"text": text}
        jev.one.return_value = {"done_p": 0.998, "interrupt_p": None}
        controller.one.return_value = {"route": route, "score": 0.95, "compute_ms": 7}
        s = VoiceSession(
            AsyncMock(),
            asr=asr,
            jev=jev,
            controller=controller,
            responder=AsyncMock(side_effect=generate),
            vad=Mock(return_value=0),
            aec=aec,
        )
        self.addAsyncCleanup(s.close)
        return s

    async def test_aec_clock_and_input(self):
        aec = Mock()
        raw = bytes(1024)
        clean = bytes([1]) * 1024
        aec.capture.return_value = clean
        s = self.session(aec=aec)
        s.render(AudioFrame(raw, 10))
        await s.feed(raw, end_ms=12)
        aec.render.assert_called_once_with(AudioFrame(raw, 10))
        aec.capture.assert_called_once_with(AudioFrame(raw, 12))
        s.vad.assert_called_once_with(clean)
        await s.control({"kind": "mute"})
        aec.reset.assert_called_once()
        aec.capture.return_value = b"bad"
        with self.assertRaises(ValueError):
            await s.feed(raw)
        with self.assertRaises(ValueError):
            s.render(AudioFrame(b"bad", 22))

    async def test_local_history_is_private(self):
        s = self.session()
        s.voiced = 20
        await s.decide(bytes(4096))
        await s.answer
        s.output.audio.assert_not_awaited()
        await s.control(dict(kind="heard", turn=1, index=1))
        await s.control(dict(kind="played", turn=1))
        self.assertEqual(s.history, [])
        self.assertEqual(s.responder.await_args.args[2], "你好呀！")
        await s.control(dict(kind="text", text="问题"))
        await s.answer
        self.assertEqual(
            s.responder.await_args.args[0], [{"role": "user", "content": "问题"}]
        )

    async def test_model_cannot_send_held_speech(self):
        s = self.session("请给我一个关于", "delegate")
        s.voiced = 20
        await s.decide(bytes(4096))
        self.assertIsNotNone(s.pending)
        s.responder.assert_not_awaited()
        for action in ("ignore", "stop", "hold", "review"):
            base = Decision(action, "policy")
            self.assertEqual(
                combine(base, "你好", False, {"route": "greet", "score": 1}).decision,
                base,
            )

    async def test_preview_replaced(self):
        model = AsyncMock()
        model.one.return_value = {"route": "delegate", "score": 1}
        p = Planner(model)
        p.preview("你好", False, "")
        p.preview("你好，介绍你自己", False, "")
        await p.resolve("你好，介绍你自己", False, "", {})
        self.assertEqual(model.one.await_args.kwargs["text"], "你好，介绍你自己")
        count = model.one.await_count
        await p.resolve("你好，介绍你自己", False, "", {})
        self.assertEqual(model.one.await_count, count)
        p.clear()

    async def test_slow_and_failed_model(self):
        m = AsyncMock()
        m.one.side_effect = TimeoutError
        p = Planner(m, budget_ms=10)
        self.assertEqual((await p.resolve("你好", False, "", {}))["route"], "fallback")

        async def stall(**kwargs):
            await asyncio.sleep(3)

        m.one.side_effect = stall
        self.assertEqual((await p.resolve("新问题", False, "", {}))["route"], "timeout")
        p.clear()

    async def test_guard_compound_and_correction(self):
        answer = Decision("answer", "ok")
        for text, route in [
            ("你好，怎么煮鸡蛋？", "greet"),
            ("换个话题，猫为什么会打呼噜？", "hold"),
            ("不对，我的意思是周三出发。", "hold"),
            ("谢谢你，再说一个", "thanks"),
        ]:
            self.assertEqual(
                combine(
                    answer, text, False, dict(route=route, score=1)
                ).decision.action,
                "answer",
            )
        self.assertEqual(
            combine(
                answer, "我想订一张", False, dict(route="hold", score=1)
            ).decision.action,
            "hold",
        )
        self.assertEqual(
            combine(
                answer, "说得不错", True, dict(route="ack", score=1)
            ).decision.action,
            "ignore",
        )
