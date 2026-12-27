"""Session-scoped jobs with separate computation and speech delivery lifetimes."""

import asyncio
from dataclasses import dataclass, field
from time import monotonic
from uuid import uuid4


@dataclass
class Job:
    kind: str
    title: str
    id: str = field(default_factory=lambda: uuid4().hex)
    state: str = "running"
    delivery: str = "waiting"
    lines: list[str] = field(default_factory=list)
    sources: list[str] = field(default_factory=list)
    metrics: dict = field(default_factory=dict)
    heard: int = 0
    created: float = field(default_factory=monotonic)
    changed: asyncio.Event = field(default_factory=asyncio.Event)
    runner: asyncio.Task | None = None

    def append(self, line):
        if self.state == "running" and line.strip():
            self.lines.append(line.strip())
            self.changed.set()

    async def read(self, index=0):
        while self.state != "cancelled":
            if index < len(self.lines):
                yield self.lines[index]
                index += 1
            elif self.state != "running":
                return
            else:
                self.changed.clear()
                await self.changed.wait()


class TaskManager:
    def __init__(self):
        self.session_id = uuid4().hex
        self.jobs = {}
        self.events = asyncio.Queue()

    def publish(self, job):
        self.events.put_nowait(
            dict(
                session_id=self.session_id,
                task_id=job.id,
                category=job.kind,
                title=job.title,
                state=job.state,
                delivery=job.delivery,
                sources=list(job.sources),
                elapsed_ms=round((monotonic() - job.created) * 1000),
                result="".join(job.lines)
                if job.state in ("completed", "failed")
                else "",
            )
        )

    def start(self, kind, title, work, *, auto=True):
        job = Job(kind, title, delivery="waiting" if auto else "speaking")
        self.jobs[job.id] = job
        for key, old in list(self.jobs.items()):
            if len(self.jobs) <= 24:
                break
            if old.state != "running" and old.delivery in (
                "delivered",
                "cancelled",
                "interrupted",
            ):
                del self.jobs[key]
        self.publish(job)
        job.runner = asyncio.create_task(self._run(job, work))
        return job

    async def _run(self, job, work):
        try:
            async with asyncio.timeout(None if job.kind == "desktop" else 35):
                await work(job)
            if not job.lines:
                raise ValueError("empty result")
            if job.state == "running":
                job.state = "completed"
        except asyncio.CancelledError:
            return
        except Exception as exc:
            if job.state == "cancelled":
                return
            job.metrics["error"] = type(exc).__name__
            job.append(
                {
                    "weather": "天气查询没有成功，请稍后再试。",
                    "search": "没能核实联网搜索结果，请稍后再试。",
                }.get(job.kind, "这次回答遇到了问题，请再试一次。")
            )
            job.state = "failed"
        finally:
            job.changed.set()
            if job.state != "cancelled":
                self.publish(job)

    def cancel(self, job):
        if job.state == "cancelled" or job.delivery == "delivered":
            return
        job.state = job.delivery = "cancelled"
        job.changed.set()
        if job.runner and not job.runner.done():
            job.runner.cancel()
        self.publish(job)

    def active(self):
        return [
            job
            for job in self.jobs.values()
            if job.delivery not in ("cancelled", "delivered")
        ]

    async def close(self):
        for job in self.active():
            self.cancel(job)
        await asyncio.gather(
            *(j.runner for j in self.jobs.values() if j.runner), return_exceptions=True
        )
