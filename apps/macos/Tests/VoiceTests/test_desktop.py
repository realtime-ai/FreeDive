import asyncio
from unittest import IsolatedAsyncioTestCase
from unittest.mock import AsyncMock
from skydive import SkySession, intent


class Desktop(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.pipe = AsyncMock()
        self.s = SkySession(
            self.pipe,
            [AsyncMock(), AsyncMock()],
            None,
            fast_tool=AsyncMock(return_value="你好。"),
        )
        await self.s.ready(reference=False)
        self.addAsyncCleanup(self.s.close)

    async def say(self, text):
        await self.s.control(dict(kind="text", text=text))
        if self.s.answer:
            await self.s.answer

    def events(self, kind):
        return [
            call.args[0]
            for call in self.pipe.event.await_args_list
            if call.args[0]["kind"] == kind
        ]

    async def test_only_committed_input(self):
        for k in ("partial", "hold", "judge", "speech", "duck"):
            await self.s.emit(k, text="打开计算器")
        self.assertFalse(self.events("desktop_start"))
        await self.say("打开计算器")
        self.assertEqual(self.events("desktop_start")[0]["mode"], "execute")
        self.s.fast_tool.assert_not_awaited()

    async def test_revise_then_cancel(self):
        await self.say("打开计算器")
        old = self.s.desktop
        await self.say("不对，改成日历")
        current = self.s.desktop
        self.assertNotEqual(old.id, current.id)
        self.assertEqual(old.state, "cancelled")
        self.assertEqual(self.events("desktop_cancel")[-1]["task_id"], old.id)
        await self.s.control(dict(kind="desktop_result", text="过期", task_id=old.id))
        self.assertIs(current, self.s.desktop)
        await self.s.control(dict(kind="cancel_task", task_id=current.id))
        self.assertIsNone(self.s.desktop)
        self.assertEqual(current.state, "cancelled")

    async def test_manual_confirmation_only(self):
        await self.say("执行任务，删除草稿")
        job = self.s.desktop
        await self.s.control(
            dict(
                kind="desktop_progress",
                phase="confirm",
                task_id=job.id,
                text="等待手动确认",
            )
        )
        await self.say("确认")
        self.assertIn("手动确认", self.s.lines[-1])
        await self.say("下一步")
        self.assertFalse(self.events("desktop_next"))
        self.assertFalse(self.events("desktop_approve"))
        self.assertIs(self.s.desktop, job)
        await self.say("停止操作")
        self.assertIsNone(self.s.desktop)

    async def test_side_chat_pause_resume_stop(self):
        await self.say("引导我打开日历")
        job = self.s.desktop
        await self.say("你先别说话")
        self.assertTrue(self.s.paused)
        self.assertIs(self.s.desktop, job)
        await self.say("接着讲")
        self.assertFalse(self.s.paused)
        await self.say("你叫什么名字")
        self.assertIs(self.s.desktop, job)
        await self.s.control(
            dict(
                kind="desktop_progress", phase="guide", text="打开日历", task_id=job.id
            )
        )
        await self.say("下一步")
        self.assertEqual(self.events("desktop_next")[-1]["task_id"], job.id)
        await self.s.control(dict(kind="hangup"))
        self.assertEqual(job.state, "cancelled")
        self.assertIsNone(self.s.desktop)
        self.assertTrue(self.events("hangup_ack"))

    async def test_status_and_result_once(self):
        await self.say("请打开日历")
        job = self.s.desktop
        await self.s.control(
            dict(
                kind="desktop_progress",
                phase="working",
                text="正在执行第2步",
                task_id=job.id,
            )
        )
        await self.say("进度怎么样")
        self.assertEqual(self.s.lines, ["正在执行第2步"])
        for _ in range(2):
            await self.s.control(
                dict(kind="desktop_result", text="完成了", task_id=job.id)
            )
        await asyncio.wait_for(job.runner, 1)
        self.assertEqual(job.lines, ["完成了"])
        self.assertFalse(self.s.desktop)

    def test_distinguish_tool_from_chat(self):
        for text in (
            "今天天气怎么样",
            "联网搜索最新新闻",
            "不要打开日历",
            "怎么打开计算器",
            "讲个故事",
        ):
            self.assertIsNone(intent(text, False)[0])
        self.assertEqual(intent("帮我在浏览器搜索咖啡", False)[0], "execute")
        self.assertEqual(
            intent("屏幕指引，帮我查找文件", False), ("guide", "帮我查找文件")
        )
        self.assertEqual(
            intent("OhMyDive，帮我查看系统存储空间", False),
            ("execute", "帮我查看系统存储空间"),
        )
        self.assertEqual(intent("那个，你能帮我打开计算器吗", False)[0], "execute")
        self.assertEqual(intent("在白板上画一匹马", False)[0], "execute")
        self.assertEqual(intent("查看系统存储空间", False)[0], "execute")
        self.assertEqual(
            intent("带我调整显示器分辨率", False), ("guide", "调整显示器分辨率")
        )
        self.assertEqual(
            intent("帮我把系统修改为黑夜模式，之后再恢复", False),
            ("execute", "帮我把系统修改为黑夜模式，之后再恢复"),
        )
        self.assertIsNone(intent("恢复播放", False)[0])

    async def test_panel_direct_execution_mode(self):
        await self.s.control(
            dict(kind="set_voice_target", target="panel", panel_mode="execute")
        )
        # Greetings stay local and do not launch a desktop run.
        await self.say("你好")
        self.assertFalse(self.events("desktop_start"))

        # Negations do not launch a desktop run.
        await self.say("不要打开日历")
        self.assertFalse(self.events("desktop_start"))

        # Any natural task in panel mode directly triggers OhMyDive execution with 0 LLM hops.
        self.s.fast_tool.reset_mock()
        await self.say("查一下我电脑里还有多少空间")
        starts = self.events("desktop_start")
        self.assertEqual(len(starts), 1)
        self.assertEqual(starts[0]["mode"], "execute")
        self.assertEqual(starts[0]["text"], "查一下我电脑里还有多少空间")
        self.s.fast_tool.assert_not_awaited()

        # Finish first task, switch panel mode to guide, and verify guide mode is honored.
        await self.s.control(
            dict(kind="desktop_result", text="已完成", task_id=self.s.desktop.id)
        )
        await self.s.control(
            dict(kind="set_voice_target", target="panel", panel_mode="guide")
        )
        await self.say("看看蓝牙耳机怎么连")
        starts = self.events("desktop_start")
        self.assertEqual(len(starts), 2)
        self.assertEqual(starts[1]["mode"], "guide")
        self.assertEqual(starts[1]["text"], "看看蓝牙耳机怎么连")

    async def test_console_fast_front_desktop_fallback(self):
        self.s.fast_tool = AsyncMock(return_value="#DESKTOP")
        await self.say("去给老王发个周报")
        starts = self.events("desktop_start")
        self.assertEqual(len(starts), 1)
        self.assertEqual(starts[0]["mode"], "execute")
        self.assertEqual(starts[0]["text"], "去给老王发个周报")

        await self.s.control(
            dict(kind="desktop_result", text="已完成", task_id=self.s.desktop.id)
        )
        self.s.fast_tool = AsyncMock(return_value="#GUIDE")
        await self.say("教我把截图发到群里")
        starts = self.events("desktop_start")
        self.assertEqual(len(starts), 2)
        self.assertEqual(starts[1]["mode"], "guide")
