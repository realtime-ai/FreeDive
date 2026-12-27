"""Only committed turns may start a desktop task. No action authority in the voice worker."""

import asyncio
import os
import re
from duplex_voice.controller import ACK_ONLY, SOCIAL
from duplex_voice.policy import (
    ACK,
    FILLER,
    GO_ON,
    is_desktop_stop,
    is_explicit_desktop_stop,
    is_high_risk,
)
from live_session import (
    LiveSession,
    PAUSE,
    CONTINUE,
    compact,
    CANCEL,
    CHANGE as TOOL_CHANGE,
)
from voice_runtime import LocalSession

LEAD = (
    r"(?:(?:那个|嗯|诶|好|那)[，,\s]*)?"
    r"(?:(?:你)?(?:能|可以|能不能))?"
    r"(?:请|麻烦你|帮我|请帮我|给我|替我|我想|我要)*"
)
PREFIX = re.compile(
    rf"^(?:(?:oh\s*my\s*dive|sky\s*dive)[，,：:\s]*|"
    rf"{LEAD}(?:操作电脑|电脑操作|执行任务|桌面任务|帮我执行|执行)[，,：:\s]*)",
    re.I,
)
NEGATED = re.compile(r"^(?:不要|别|不用|不必|先别|先不要)")
ACTION = re.compile(
    rf"^{LEAD}(?:"
    r"打开|启动|开启|关闭|关掉|退出|切换到|切到|切换|修改|更改|设置|调整|"
    r"点击|单击|双击|右键|滚动|向[上下左右]滚|输入|按下|按一下|"
    r"在.{1,20}(?:打开|启动|点击|输入|查找|搜索|画|写|新建|创建|发|看|查|下载|保存|整理|修改|设置)|"
    r"返回上一页|回到主页|返回主页|关闭窗口|选中|截屏|截图|撤回|点赞|点个赞|"
    r"画一|画个|新建|查看(?:系统|存储|磁盘|空间|设置|日历|邮件|备忘录|下载|文件|桌面)|"
    r"连接蓝牙|断开蓝牙|调[大小](?:音量|亮度)|"
    r"给.{1,16}(?:发|发送|回|回复)(?:消息|微信|邮件|企微|飞书|钉钉|文件)|"
    r"把.{1,24}(?:移到|移动到|放到|复制到|粘贴到|保存到|另存为|整理|关闭|最小化|最大化|切到|切换|发给|修改|改|设|调|换|变|打开|开启|恢复)"
    r")"
)
GUIDE = re.compile(
    rf"^{LEAD}(?:屏幕指引|引导我|指导我|教我怎么|带我)[，,：:\s]*"
)
CHANGE = re.compile(r"^(?:不对[，,\s]*)?(?:改成|改为|换成|改一下|重新执行)[，,：:\s]*")
STOP_TASK = {
    "停",
    "停下",
    "停止",
    "取消",
    "别操作了",
    "停止操作",
    "取消操作",
    "停止任务",
    "取消任务",
    "停止执行",
    "暂停操作",
    "先停一下",
    "不要操作了",
    "不用了",
    "算了",
    "停止桌面任务",
}
STATUS = {
    "进度",
    "进度怎么样",
    "任务进度",
    "做到哪了",
    "执行到哪了",
    "现在到哪一步了",
    "任务怎么样了",
}
NEXT = {"下一步", "继续指引", "我做好了", "完成这一步了"}


def _is_social(name: str) -> bool:
    return any(re.fullmatch(pattern, name) for pattern in SOCIAL.values())


def _is_non_task_utterance(name: str) -> bool:
    return (
        _is_social(name)
        or name in ACK
        or name in GO_ON
        or bool(FILLER.fullmatch(name))
        or bool(ACK_ONLY.fullmatch(name))
    )


def intent(text, active, *, direct=False, default_mode="execute"):
    name = compact(text)
    if is_desktop_stop(text, active=active) or (
        name in STOP_TASK
        and (
            active
            or name
            in {"停止操作", "停止执行", "停止任务", "取消任务", "取消操作", "停止桌面任务"}
        )
    ):
        return "cancel", ""
    if active:
        if name in STATUS:
            return "status", ""
        if name in NEXT:
            return "advance", ""
        if CHANGE.match(text) and not re.search("天气|气温|预报", text):
            return "revise", text.strip()
    if GUIDE.match(text):
        return "guide", GUIDE.sub("", text, 1).strip()
    if PREFIX.match(text):
        return "execute", PREFIX.sub("", text, 1).strip()
    if NEGATED.match(name) or name in PAUSE or name in CONTINUE:
        return None, ""
    if ACTION.match(text):
        return "execute", text.strip()
    if (
        direct
        and name
        and len(name) >= 2
        and not _is_non_task_utterance(name)
    ):
        mode = "guide" if default_mode == "guide" else "execute"
        return mode, text.strip()
    return None, ""


class SkySession(LiveSession):
    desktop = None
    desktop_result = None
    desktop_mode = "execute"
    voice_target = "console"
    panel_mode = "execute"
    panel_desktop_busy = False
    progress = ""
    confirming = False
    guiding = False
    _spec_desktop = None
    _urgent_stopped_desktop = False

    @property
    def desktop_active(self) -> bool:
        return self.desktop is not None or self.panel_desktop_busy

    def speculative_is_desktop(self, text: str) -> bool:
        if self.desktop is not None or self.confirming:
            return False
        action, goal = intent(
            text,
            False,
            direct=(self.voice_target == "panel"),
            default_mode=self.panel_mode,
        )
        return action in ("execute", "guide") and bool(goal)

    async def start_speculative(self, spec_id: int, text: str, tier: str):
        if tier == "desktop":
            if self.desktop is not None or self.confirming:
                return
            action, goal = intent(
                text,
                False,
                direct=(self.voice_target == "panel"),
                default_mode=self.panel_mode,
            )
            if action not in ("execute", "guide") or not goal or is_high_risk(goal):
                return
            if self._spec_desktop is not None:
                old_id = self._spec_desktop[0]
                self._spec_desktop = None
                await self.emit(
                    "desktop_preplan_cancel",
                    spec_id=f"spec-{old_id}",
                    reason="superseded",
                )
            self._spec_desktop = (spec_id, action, goal, compact(goal))
            await self.emit(
                "desktop_preplan",
                spec_id=f"spec-{spec_id}",
                mode=action,
                text=goal,
            )
            await self.emit(
                "speculative",
                state="started",
                tier="desktop",
                spec_id=f"spec-{spec_id}",
                text=goal,
            )
            return
        await super().start_speculative(spec_id, text, tier)

    async def _on_speculative_cancelled(self, spec_id: int, tier: str, reason: str):
        if self._spec_desktop is not None and self._spec_desktop[0] == spec_id:
            self._spec_desktop = None
            await self.emit(
                "desktop_preplan_cancel",
                spec_id=f"spec-{spec_id}",
                reason=reason,
            )
            await self.emit(
                "speculative",
                state="cancelled",
                tier="desktop",
                spec_id=f"spec-{spec_id}",
                reason=reason,
            )
            return
        await super()._on_speculative_cancelled(spec_id, tier, reason)

    async def clear_notices(self):
        for notice in list(self.tasks.jobs.values()):
            if notice.kind == "notice":
                self.tasks.cancel(notice)
                if self.current is notice:
                    await self.stop()

    async def cancel_desktop(self):
        job = self.desktop
        if job:
            self.desktop = None
            self.confirming = self.guiding = False
            await self.clear_notices()
            self.tasks.cancel(job)
            await self.emit("desktop_cancel", task_id=job.id)

    async def _start_desktop(self, mode: str, goal: str) -> str:
        self._urgent_stopped_desktop = False
        await self.cancel_desktop()
        matched_spec_id = None
        if self._spec_desktop is not None:
            spec_id, spec_mode, _, spec_key = self._spec_desktop
            self._spec_desktop = None
            if spec_mode == mode and spec_key == compact(goal):
                matched_spec_id = f"spec-{spec_id}"
                await self.emit(
                    "speculative",
                    state="hit",
                    tier="desktop",
                    spec_id=matched_spec_id,
                )
            else:
                await self.emit(
                    "desktop_preplan_cancel",
                    spec_id=f"spec-{spec_id}",
                    reason="goal_mismatch",
                )
        result = asyncio.get_running_loop().create_future()

        async def work(job):
            job.append(await result)

        self.confirming = self.guiding = False
        self.progress = "正在准备桌面任务。"
        self.desktop_mode = mode
        self.desktop_result = result
        self.desktop = self.tasks.start("desktop", goal, work)
        payload = {"task_id": self.desktop.id, "mode": mode, "text": goal}
        if matched_spec_id is not None:
            payload["spec_id"] = matched_spec_id
        await self.emit("desktop_start", **payload)
        return "好，我来指引。" if mode == "guide" else "好，我来处理。"

    async def control(self, event):
        kind = event.get("kind")
        if kind == "desktop_state":
            self.panel_desktop_busy = bool(event.get("active"))
            return
        if kind == "set_voice_target":
            target = event.get("target")
            if target in ("panel", "console"):
                self.voice_target = target
            panel_mode = event.get("panel_mode")
            if panel_mode in ("execute", "guide"):
                self.panel_mode = panel_mode
            return
        if kind in ("desktop_result", "desktop_progress"):
            job = self.desktop
            if not job or event.get("task_id") != job.id:
                return
            text = event["text"][:300]
            await self.clear_notices()
            if kind == "desktop_result":
                self.desktop = None
                self.confirming = self.guiding = False
                if not self.desktop_result.done():
                    self.desktop_result.set_result(text)
            else:
                self.progress = text
                self.confirming = event.get("phase") == "confirm"
                self.guiding = event.get("phase") == "guide"
                if self.confirming or self.guiding:

                    async def notify(j):
                        j.append(text)

                    self.tasks.start("notice", "桌面提醒", notify)
            return
        if kind == "hangup" or (
            kind == "cancel_task"
            and self.desktop
            and event.get("task_id") == self.desktop.id
        ):
            self._urgent_stopped_desktop = False
            if kind == "hangup":
                self.panel_desktop_busy = False
            await self.cancel_speculative(kind)
            await self.cancel_desktop()
        await super().control(event)
        if kind == "hangup":
            await self.emit("hangup_ack")

    async def _urgent_stop_desktop(self):
        self._urgent_stopped_desktop = True
        await self.cancel_speculative("urgent_desktop_stop")
        if self.desktop is not None:
            await self.cancel_desktop()
        elif self.panel_desktop_busy:
            self.panel_desktop_busy = False
            await self.emit("desktop_stop", task_id="panel")

    async def _observe_speculative_caption(
        self, caption: str, *, tail_ready: bool = False, done_p: float | None = None
    ):
        if self.desktop_active and is_explicit_desktop_stop(caption):
            await self._urgent_stop_desktop()
            return
        await super()._observe_speculative_caption(
            caption, tail_ready=tail_ready, done_p=done_p
        )

    async def voice_control(self, text):
        if is_desktop_stop(text, active=self.desktop_active):
            await self.cancel_speculative("desktop_stop")
            self.reset_input()
            await self.respond(text)
            return True
        if self.desktop_active and compact(text) in STOP_TASK:
            await self.cancel_speculative("desktop_stop")
            self.reset_input()
            await self.respond(text)
            return True
        return await super().voice_control(text)

    async def route(self, messages, metrics):
        reply = await super().route(messages, metrics)
        if reply == "#STOP":
            if self.desktop:
                await self.cancel_desktop()
                self._urgent_stopped_desktop = False
                return "已停止桌面任务。"
            self.panel_desktop_busy = False
            await self.emit("desktop_stop", task_id="panel")
            return "已请求停止操作。"
        if reply in ("#DESKTOP", "#GUIDE"):
            mode = "guide" if reply == "#GUIDE" else "execute"
            goal = messages[-1]["content"].strip()
            if goal:
                return await self._start_desktop(mode, goal)
        return reply

    async def respond(self, text, *, timing=None, origin=None, local_line=None):
        action, goal = intent(
            text,
            self.desktop_active,
            direct=(self.voice_target == "panel"),
            default_mode=self.panel_mode,
        )
        if self.confirming and compact(text) in {
            "确认",
            "确定",
            "同意",
            "可以",
            "继续",
            "允许",
            "批准",
            "是的",
            "确认执行",
        }:
            action = "confirm"
        if (
            not action
            and self.desktop_active
            and CANCEL.search(compact(text))
            and not TOOL_CHANGE.search(compact(text))
        ):
            if "全部" in text or "所有" in text:
                await self.cancel_desktop()
            elif not any(word in text for word in ("查", "搜索", "天气")):
                action = "cancel"
        if not action and os.getenv("SKYDIVE_CHECK"):
            local_line = "未识别测试指令。"
        if not action:
            self._urgent_stopped_desktop = False
            return await super().respond(
                text, timing=timing, origin=origin, local_line=local_line
            )
        if action == "cancel":
            if self.desktop:
                await self.cancel_desktop()
                self._urgent_stopped_desktop = False
                answer = "已停止桌面任务。"
            elif self._urgent_stopped_desktop:
                self._urgent_stopped_desktop = False
                answer = "已停止桌面任务。"
            else:
                self.panel_desktop_busy = False
                await self.emit("desktop_stop", task_id="panel")
                answer = "已请求停止操作。"
        elif action == "status":
            self._urgent_stopped_desktop = False
            answer = self.progress or "当前没有桌面任务进度。"
        elif action == "confirm":
            self._urgent_stopped_desktop = False
            answer = "请在悬浮面板上手动确认。"
        elif action == "advance":
            self._urgent_stopped_desktop = False
            if self.guiding and self.desktop:
                await self.emit("desktop_next", task_id=self.desktop.id)
                answer = "好，继续指引。"
            else:
                answer = "当前没有等待推进的指引。"
        elif not goal:
            self._urgent_stopped_desktop = False
            answer = "请告诉我具体要做什么。"
        else:
            if action == "revise" and self.desktop:
                goal = self.desktop.title + "。用户更正：" + goal
                action = self.desktop_mode
            elif action == "revise":
                action = self.panel_mode
            answer = await self._start_desktop(action, goal)
        # Bypass LiveSession's generic cancel/pause routing for desktop commands.
        self.paused = False
        await LocalSession.respond(
            self, text, timing=timing, origin=origin, local_line=answer
        )
