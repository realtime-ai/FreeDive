"""Host interfaces. No dependency on WebSocket, MLX or a cloud provider."""

from dataclasses import dataclass
from typing import Protocol, Any, Awaitable, Callable


@dataclass(frozen=True)
class AudioFrame:
    """32 ms, mono PCM16LE, 16 kHz. Timestamps use the host audio clock."""

    pcm: bytes
    end_ms: float


class EchoCanceller(Protocol):
    def render(self, frame: AudioFrame) -> None: ...
    def capture(self, frame: AudioFrame) -> bytes: ...
    def reset(self) -> None: ...


class Passthrough:
    def render(self, frame):
        pass

    def capture(self, frame):
        return frame.pcm

    def reset(self):
        pass


class Output(Protocol):
    async def event(self, message: dict) -> None: ...
class Model(Protocol):
    async def one(self, **request: Any) -> dict: ...


class Detector(Protocol):
    def __call__(self, pcm: bytes) -> float: ...
    def reset(self) -> None: ...


Send = Callable[[str, Any], Awaitable[None]]


class Responder(Protocol):
    async def __call__(
        self, history: list[dict], send: Send, local_line: str | None
    ) -> dict: ...
