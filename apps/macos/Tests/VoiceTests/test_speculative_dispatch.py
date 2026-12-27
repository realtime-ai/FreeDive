"""Unit & session tests for Option A single-turn speculative semantic dispatch."""

import asyncio
import unittest
from unittest.mock import AsyncMock, Mock

from duplex_voice.policy import TIMING, decide, evaluate_speculative, is_high_risk
from skydive import SkySession


class SpeculativePolicyTests(unittest.TestCase):
    def test_high_risk_classifier_catches_irreversible_intents(self):
        for phrase in (
            "给老板发微信说方案已定稿",
            "把旧草稿删掉",
            "确认付款下单",
            "帮我把文件清空",
            "send email to boss",
            "rm -rf /tmp/demo",
        ):
            with self.subTest(phrase=phrase):
                self.assertTrue(is_high_risk(phrase))

        for safe in (
            "帮我打开计算器",
            "上海今天天气怎么样",
            "猫为什么会打呼噜",
            "帮我打开 Chrome 查天气",
        ):
            with self.subTest(safe=safe):
                self.assertFalse(is_high_risk(safe))

    def test_evaluate_speculative_rules_stability_cooldown_and_budget(self):
        # Unfinished / trailing comma blocked (single-turn policy)
        for incomplete in ("帮我打开", "打开备忘录，", "把文件移到", "猫为什么会"):
            d = evaluate_speculative(
                incomplete,
                voiced=12,
                overlap=False,
                spoken="",
                stable_ms=300,
                since_last_ms=1000,
                attempts=0,
                is_desktop=True,
            )
            self.assertFalse(d.allow, msg=incomplete)

        # Below stability window -> wait
        d_wait = evaluate_speculative(
            "帮我打开计算器",
            voiced=12,
            overlap=False,
            spoken="",
            stable_ms=120,
            since_last_ms=1000,
            attempts=0,
            is_desktop=True,
        )
        self.assertFalse(d_wait.allow)

        # Stable + complete desktop -> allowed in desktop tier
        d_ok = evaluate_speculative(
            "帮我打开计算器",
            voiced=12,
            overlap=False,
            spoken="",
            stable_ms=180,
            since_last_ms=1000,
            attempts=0,
            is_desktop=True,
        )
        self.assertTrue(d_ok.allow)
        self.assertEqual(d_ok.tier, "desktop")

        # Cooldown blocks immediate second dispatch
        d_cool = evaluate_speculative(
            "帮我打开日历",
            voiced=20,
            overlap=False,
            spoken="",
            stable_ms=200,
            since_last_ms=250,
            attempts=1,
            is_desktop=True,
        )
        self.assertFalse(d_cool.allow)

        # Token budget cap at max_per_turn (2)
        d_cap = evaluate_speculative(
            "帮我打开备忘录",
            voiced=30,
            overlap=False,
            spoken="",
            stable_ms=300,
            since_last_ms=900,
            attempts=TIMING.speculative_max_per_turn,
            is_desktop=True,
        )
        self.assertFalse(d_cap.allow)

        # High-risk hard fuse overrides everything
        d_risk = evaluate_speculative(
            "给老板发微信说好了",
            voiced=20,
            overlap=False,
            spoken="",
            stable_ms=500,
            since_last_ms=1000,
            attempts=0,
            is_desktop=True,
        )
        self.assertFalse(d_risk.allow)
        self.assertEqual(d_risk.tier, "high_risk")

    def test_high_risk_requires_quick_p_even_on_review(self):
        # Benign phrase with medium first_p=0.65 and review done_p=0.70 commits
        ok = decide(
            "帮我打开计算器",
            voiced=20,
            overlap=False,
            spoken="",
            done_p=0.70,
            interrupt_p=None,
            first_p=0.65,
        )
        self.assertEqual(ok.action, "answer")

        # High-risk phrase with done_p=0.70 must stay held until >= quick_p (0.90)
        held = decide(
            "给老板发微信说定了",
            voiced=20,
            overlap=False,
            spoken="",
            done_p=0.70,
            interrupt_p=None,
            first_p=0.65,
            high_risk=True,
        )
        self.assertEqual(held.action, "hold")


class SpeculativeSessionTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.output = AsyncMock()
        self.asr, self.jev = AsyncMock(), AsyncMock()
        self.fast = AsyncMock(return_value="猫打呼噜通常表示放松和愉悦。")
        self.s = SkySession(
            self.output, [self.asr, self.jev], None, fast_tool=self.fast
        )
        await self.s.ready(reference=False)
        self.addAsyncCleanup(self.s.close)
        self.s.vad = Mock(return_value=1)
        self.jev.one.return_value = dict(done_p=0.96, interrupt_p=None)

    def events(self, kind):
        return [
            c.args[0]
            for c in self.output.event.await_args_list
            if c.args[0]["kind"] == kind
        ]

    async def frames(self, n, speech):
        self.s.vad.return_value = int(speech)
        for _ in range(n):
            await self.s.feed((b"\x01\x10" if speech else bytes(2)) * 512)
            await asyncio.sleep(0)

    async def test_desktop_option_a_preplan_never_executes_before_pause_then_hits(self):
        self.asr.one.return_value = dict(text="帮我打开计算器")
        # 24 speech frames (~768ms): partial fires around frame 16, stability 180ms hits ~frame 22
        await self.frames(24, True)

        preplans = self.events("desktop_preplan")
        self.assertEqual(len(preplans), 1)
        self.assertEqual(preplans[0]["mode"], "execute")
        self.assertEqual(preplans[0]["text"], "帮我打开计算器")
        # Option A iron rule: zero desktop_start while user is still speaking!
        self.assertFalse(self.events("desktop_start"))

        # Now pause to commit
        await self.frames(TIMING.first, False)
        await asyncio.wait_for(self.s.judging, 2)

        starts = self.events("desktop_start")
        self.assertEqual(len(starts), 1)
        self.assertEqual(starts[0]["spec_id"], preplans[0]["spec_id"])
        self.assertFalse(self.events("desktop_preplan_cancel"))
        hits = [e for e in self.events("speculative") if e.get("state") == "hit"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0]["tier"], "desktop")

    async def test_self_correction_cancels_safari_preplan_and_promotes_chrome(self):
        current_text = ["帮我打开 Safari"]

        async def asr_side_effect(**kw):
            return dict(text=current_text[0])

        self.asr.one.side_effect = asr_side_effect

        # Speak Safari and stabilize -> triggers preplan #1 (no desktop_start!)
        await self.frames(24, True)
        self.assertEqual(len(self.events("desktop_preplan")), 1)
        self.assertIn("Safari", self.events("desktop_preplan")[0]["text"])
        self.assertFalse(self.events("desktop_start"))

        # User self-corrects to Chrome while continuing speech
        current_text[0] = "帮我打开 Chrome"
        await self.frames(24, True)

        cancels = self.events("desktop_preplan_cancel")
        self.assertEqual(len(cancels), 1)
        self.assertEqual(cancels[0]["reason"], "text_changed")
        preplans = self.events("desktop_preplan")
        self.assertEqual(len(preplans), 2)
        self.assertIn("Chrome", preplans[1]["text"])
        self.assertFalse(self.events("desktop_start"))

        # User pauses -> commits ONLY Chrome with preplan #2 promoted
        await self.frames(TIMING.first, False)
        await asyncio.wait_for(self.s.judging, 2)
        starts = self.events("desktop_start")
        self.assertEqual(len(starts), 1)
        self.assertIn("Chrome", starts[0]["text"])
        self.assertEqual(starts[0]["spec_id"], preplans[1]["spec_id"])

    async def test_readonly_qa_prefetch_reuses_single_llm_call_without_premature_output(self):
        self.asr.one.return_value = dict(text="猫为什么会打呼噜")
        await self.frames(24, True)

        # Prefetch already ran in background, but UI emitted zero premature answer lines!
        self.assertEqual(self.fast.await_count, 1)
        self.assertFalse(self.events("line"))
        self.assertFalse(self.events("user"))

        # Commit on pause -> reuses prefetched answer without calling fast_tool a second time!
        await self.frames(TIMING.first, False)
        await asyncio.wait_for(self.s.judging, 2)
        if self.s.answer:
            await self.s.answer
        self.assertEqual(self.fast.await_count, 1)
        self.assertEqual(self.s.lines, ["猫打呼噜通常表示放松和愉悦。"])
        hits = [e for e in self.events("speculative") if e.get("state") == "hit"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0]["tier"], "readonly")

    async def test_high_risk_fuses_speculation_completely(self):
        self.asr.one.return_value = dict(text="给老板发微信说方案已定稿")
        await self.frames(24, True)

        self.assertFalse(self.events("desktop_preplan"))
        self.assertFalse(self.events("desktop_start"))
        blocked = [
            e
            for e in self.events("speculative")
            if e.get("state") == "blocked_high_risk"
        ]
        self.assertEqual(len(blocked), 1)
        self.assertEqual(blocked[0]["tier"], "high_risk")

    async def test_token_budget_caps_speculative_attempts_at_two(self):
        phrases = ["帮我打开计算器", "帮我打开日历", "帮我打开备忘录"]
        idx = [0]

        async def asr_side_effect(**kw):
            return dict(text=phrases[idx[0]])

        self.asr.one.side_effect = asr_side_effect

        await self.frames(24, True)
        idx[0] = 1
        await self.frames(24, True)
        idx[0] = 2
        await self.frames(24, True)

        # Even across 3 distinct complete phrases in one turn, budget caps preplans at 2.
        self.assertEqual(len(self.events("desktop_preplan")), TIMING.speculative_max_per_turn)


if __name__ == "__main__":
    unittest.main()
