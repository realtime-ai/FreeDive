"""Local PCM -> session -> desktop regression tests. No microphone or network."""
import asyncio
import base64
import os
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, Mock, patch

from duplex_voice.policy import TIMING
from duplex_voice.stream import ASRInput
from skydive import SkySession
from worker import load


class VoiceInput(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.output = AsyncMock()
        self.asr, self.jev = AsyncMock(), AsyncMock()
        self.s = SkySession(self.output, [self.asr, self.jev], None,
                            fast_tool=AsyncMock(return_value="测试"))
        self.addAsyncCleanup(self.s.close)
        self.s.vad = Mock(return_value=1)
        self.asr.one.return_value = dict(text="帮我打开计算器。")
        self.score(.99)

    def score(self, p):
        self.jev.one.return_value = dict(done_p=p, interrupt_p=None)

    def events(self, kind):
        return [c.args[0] for c in self.output.event.await_args_list
                if c.args[0]["kind"] == kind]

    async def frames(self, n, speech):
        self.s.vad.return_value = int(speech)
        for _ in range(n):
            await self.s.feed((b'\x01\x10' if speech else bytes(2)) * 512)
            await asyncio.sleep(0)

    async def phrase(self):
        await self.frames(20, True)
        await self.frames(TIMING.first, False)
        await asyncio.wait_for(self.s.judging, 2)

    async def test_partial_wrong_final_correct_once(self):
        async def recognize(**kw):
            return dict(text="帮我打开计算器。" if kw.get("final") else "打开日历")
        self.asr.one.side_effect = recognize
        await self.frames(20, True)
        self.assertEqual(self.events("partial")[0]["text"], "打开日历")
        self.assertFalse(self.events("desktop_start"))
        await self.frames(TIMING.first, False)
        await self.s.judging
        await self.frames(40, False)
        self.assertEqual(len(self.events("desktop_start")), 1)
        self.assertIn("计算器", self.events("desktop_start")[0]["text"])

    async def test_review_never_redecodes(self):
        self.score(.65)
        await self.phrase()
        self.assertFalse(self.events("desktop_start"))
        self.score(.99)
        await self.frames(TIMING.medium - TIMING.first, False)
        await self.s.judging
        self.assertEqual(self.jev.one.await_count, 2)
        self.assertEqual(sum(bool(c.kwargs.get("final")) for c in self.asr.one.await_args_list), 1)
        self.assertEqual(len(self.events("desktop_start")), 1)

    async def test_low_score_expires_without_submit(self):
        self.score(.05)
        await self.phrase()
        self.assertTrue(self.s.pending)
        await self.frames(TIMING.expire, False)
        self.assertIsNone(self.s.pending)
        self.assertFalse(self.events("user"))
        self.assertEqual(self.jev.one.await_count, 1)

    async def test_incomplete_then_continue(self):
        self.asr.one.return_value = dict(text="帮我打开，")
        await self.phrase()
        self.assertTrue(self.s.pending)
        self.assertFalse(self.events("user"))
        self.asr.one.return_value = dict(text="帮我打开计算器。")
        await self.phrase()
        self.assertEqual(len(self.events("desktop_start")), 1)

    async def test_missing_target_survives_two_second_pause(self):
        self.asr.one.return_value = dict(text="帮我打开。")
        await self.phrase()
        await self.frames(63, False)
        self.assertEqual(self.s.pending, "帮我打开。")
        self.assertFalse(self.events("desktop_start"))
        self.assertFalse(self.events("user"))
        self.assertEqual(self.jev.one.await_count, 1)
        self.asr.one.return_value = dict(text="帮我打开计算器。")
        await self.phrase()
        self.assertEqual(len(self.events("desktop_start")), 1)
        self.assertIn("计算器", self.events("desktop_start")[0]["text"])

    async def test_semantic_boundaries(self):
        from duplex_voice.policy import decide
        for action, cases in {
            "hold": ["请帮我打开一下。", "在浏览器里搜索。", "把文件移到。",
                     "请将报告另存为", "不对，改成。", "引导我。", "我想问一下"],
            "answer": ["打开计算器。", "窗口已经打开。", "如何打开？", "下一步",
                       "把文件移到桌面", "不对，改成日历。", "停止操作"],
            "stop": ["停一下"],
        }.items():
            for text in cases:
                with self.subTest(text=text):
                    choice = decide(text, voiced=20, overlap=False, spoken="",
                                    done_p=.99, interrupt_p=None)
                    self.assertEqual(choice.action, action)

    async def test_finish_input_flushes_active_speech_and_starts_desktop(self):
        self.asr.one.return_value = dict(text="帮我把系统修改为黑夜模式，之后再恢复。")
        await self.s.control(dict(kind="set_voice_target", target="panel", panel_mode="execute"))
        # Speak without waiting for trailing silence endpoint, then toggle mic off via finish_input.
        await self.frames(16, True)
        self.assertFalse(self.events("desktop_start"))
        await self.s.control(dict(kind="finish_input"))
        starts = self.events("desktop_start")
        self.assertEqual(len(starts), 1)
        self.assertEqual(starts[0]["mode"], "execute")
        self.assertIn("黑夜模式", starts[0]["text"])

    async def test_mute_during_judgment(self):
        started = asyncio.Event()
        async def delayed(**kw):
            started.set()
            await asyncio.Event().wait()
        self.jev.one.side_effect = delayed
        await self.frames(20, True)
        await self.frames(TIMING.first, False)
        await asyncio.wait_for(started.wait(), 1)
        job = self.s.judging
        await self.s.control(dict(kind="mute"))
        await asyncio.gather(job, return_exceptions=True)
        self.assertFalse(self.events("user"))
        self.assertFalse(self.s.frames)

    async def test_offset_error_replays_entire_prefix(self):
        stream = ASRInput(self.asr)
        self.asr.one.side_effect = [dict(offset=2), dict(offset=9), dict(offset=4)]
        await stream.update(b"abcd")
        with self.assertRaisesRegex(RuntimeError, "offset mismatch"):
            await stream.update(b"abcdef")
        self.assertEqual(self.asr.one.await_args.kwargs["pcm"], b"ef")
        await stream.update(b"abcdefgh", final=True)
        self.assertEqual(self.asr.one.await_args.kwargs["pcm"], b"abcdefgh")
        self.assertEqual(self.asr.one.await_args.kwargs["offset"], 0)


class Backend(unittest.TestCase):
    def test_missing_weights(self):
        with tempfile.TemporaryDirectory() as d, patch.dict(os.environ, {"VOICE_JEV": d + "/absent"}):
            self.assertEqual(load("jev").backend, "acoustic")

    def test_jev_adapter_contract_with_fake_model(self):
        api = Mock()
        api.load.return_value = (object(), object())
        api.predict.return_value = {"answers": {"turn": {"probability": .81},
            "floor": {"probabilities": {"interrupt": .74}}}}
        with tempfile.TemporaryDirectory() as d, patch.dict(os.environ, {"VOICE_JEV": d}), patch.dict(sys.modules, mlx_vlm=api):
            run = load("jev")
            self.assertEqual(run.backend, "jev")
            result = next(run(dict(pcm=base64.b64encode(bytes(1024)), overlap=True)))
            self.assertEqual(result, dict(done_p=.81, interrupt_p=.74))
            self.assertEqual(set(api.predict.call_args.args[3]), {"turn", "floor"})
            self.assertEqual(len(api.predict.call_args.kwargs["audio"][0]), 512)
