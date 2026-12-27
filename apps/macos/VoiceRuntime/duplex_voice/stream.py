import asyncio
from itertools import count


class ASRInput:
    """Acknowledge each prefix once, even if a preview and final overlap."""

    ids = count(1)

    def __init__(self, worker):
        self.worker = worker
        self.key = next(self.ids)
        self.lock = asyncio.Lock()
        self.sent = 0
        self.started = False
        self.closed = False

    async def update(self, pcm, final=False):
        async with self.lock:
            if self.closed:
                raise asyncio.CancelledError
            if len(pcm) < self.sent:
                self.sent = 0
            offset = self.sent
            self.started = True
            # A cancelled request might have been processed already. Rebuild on
            # the next update if we didn't receive the worker acknowledgement.
            self.sent = 0
            result = await self.worker.one(
                pcm=pcm[offset:], stream=self.key, offset=offset // 2, final=final
            )
            if result.get("offset", len(pcm) // 2) != len(pcm) // 2:
                raise RuntimeError("ASR stream offset mismatch")
            self.sent = len(pcm)
            return result

    async def close(self):
        self.closed = True
        if self.started:
            async with self.lock:
                await self.worker.one(stream=self.key, discard=True)
