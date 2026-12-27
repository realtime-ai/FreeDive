"""One event loop owns a session. Serialize incoming audio and control events."""

import asyncio
from collections import deque
from time import monotonic
from .stream import ASRInput
from .controller import Planner, combine
from .policy import (
    TIMING,
    STOP,
    compact,
    decide,
    evaluate_speculative,
    is_high_risk,
    takeover,
    switches_topic,
)
from .ports import (
    AudioFrame,
    EchoCanceller,
    Output,
    Model,
    Detector,
    Responder,
    Passthrough,
)


def elapsed(start):
    return round(1000 * (monotonic() - start), 3)


class VoiceSession:
    def __init__(
        self,
        output: Output,
        *,
        asr: Model,
        jev: Model,
        vad: Detector,
        responder: Responder,
        controller: Model | None = None,
        aec: EchoCanceller | None = None,
    ):
        self.output = output
        self.asr, self.jev = asr, jev
        self.responder = responder
        self.vad = vad
        self.aec = aec if aec is not None else Passthrough()
        self.controller = controller
        self.planner = Planner(controller)
        self.local_turn = False
        self.closed = False
        self.last_playback = -100.0
        self.recent_lines = ""
        self.history = []
        self.jobs = set()
        self.preview = self.judging = self.answer = self.rolling = None
        self.busy = False
        self.turn = 0
        self.lines = []
        self.heard = 0
        self.frame_id = 0
        self._spec_seq = 0
        self.input_stream = None
        self.reset_input()

    def new_segment(self):
        if self.input_stream:
            self.input_stream.closed = True
            if self.input_stream.started:
                self.spawn(self.input_stream.close)
        self.input_stream = ASRInput(self.asr)
        self.next_preview = TIMING.asr_chunk
        self.tail = None

    def context(self):
        if self.busy and self.heard:
            return self.lines[self.heard - 1][-48:]
        return self.history[-1]["content"][-48:] if self.history else ""

    def reset_input(self):
        self.planner.clear()
        self.new_segment()
        self.pre = deque(maxlen=9)
        self.frames = []
        self.hits = self.voiced = self.quiet = 0
        self.overlap = False
        self.wait_frames = TIMING.first
        self.speech_start = self.first_caption = None
        self.first_p = self.pending = None
        self.probe_at = TIMING.probe
        self.echo_reference = ""
        self.nudged = False
        self.recent_quiet = deque(maxlen=TIMING.asr_tail)
        self.stored_quiet = 0
        self.resumed_from = None
        self.previous_parts = []
        self.last_voice = None
        self.vad_ms = self.vad_count = 0
        self.timing = {}
        self.spec_candidate_key = ""
        self.spec_candidate_text = ""
        self.spec_candidate_since = 0.0
        self.spec_candidate_frame = 0
        self.spec_attempts = 0
        self.spec_last_dispatch_at = 0.0
        self.spec_last_dispatch_frame = 0
        self.spec_active_id = None
        self.spec_active_key = None
        self.spec_active_text = None
        self.spec_active_tier = None
        self.spec_high_risk = False
        self.spec_high_risk_notified = False

    async def emit(self, kind, **values):
        await self.output.event({"kind": kind, "turn": self.turn, **values})

    def spawn(self, function, *args):
        async def safe():
            try:
                await function(*args)
            except (ConnectionError, asyncio.CancelledError):
                return
            except Exception as exc:
                import traceback

                traceback.print_exc()
                if asyncio.current_task() in (self.judging, self.rolling):
                    self.reset_input()
                    await self.emit("resume")
                if not self.closed:
                    await self.emit(
                        "error", text=f"本轮失败，请重试（{type(exc).__name__}）"
                    )

        job = asyncio.create_task(safe())
        self.jobs.add(job)
        job.add_done_callback(self.jobs.discard)
        return job

    async def stop(self):
        if self.answer and self.answer is not asyncio.current_task():
            self.answer.cancel()
        if self.busy and self.heard and not self.local_turn:
            self.history.append(
                {"role": "assistant", "content": "".join(self.lines[: self.heard])}
            )
        if self.busy and self.lines:
            self.recent_lines = "".join(self.lines[-3:])
            self.last_playback = monotonic()
        self.busy = False
        self.turn += 1
        self.lines = []
        self.heard = 0
        await self.emit("stop")

    async def respond(
        self, text, *, timing=None, origin=None, local_line=None, announcement=None
    ):
        await self.stop()
        timing = dict(timing or {})
        self.local_turn = local_line is not None
        if self.local_turn:
            timing["local_reply"] = 1
        if announcement is not None:
            await self.emit("announcement", task_id=announcement, timing=timing)
        else:
            await self.emit(
                "user", text=text, answering=compact(text) not in STOP, timing=timing
            )
        if announcement is None and compact(text) in STOP:
            return
        if not self.local_turn and announcement is None:
            self.history.append({"role": "user", "content": text})
        self.history = self.history[-16:]
        # Keep full session history for later references. A deliberate topic
        # switch must not send the interrupted task as a second live request.
        request_history = (
            self.history[-1:] if switches_topic(text) else self.history.copy()
        )
        self.busy = True
        token = self.turn

        async def send(kind, data):
            if token != self.turn:
                raise asyncio.CancelledError
            if kind == "metrics":
                await self.emit("metrics", metrics={**timing, **data})
            elif kind == "line":
                self.lines.append(data)
                await self.emit("line", text=data)
            else:
                await self.emit("line_end", index=len(self.lines))

        async def generate():
            try:
                if origin is not None:
                    timing["to_local_ms" if self.local_turn else "to_request_ms"] = (
                        elapsed(origin)
                    )
                metrics = await self.responder(request_history, send, local_line)
                await self.emit(
                    "done",
                    metrics={
                        k: metrics[k]
                        for k in (
                            "first_text_ms",
                            "first_line_ms",
                            "llm_end_ms",
                        )
                        if k in metrics
                    },
                )
            except Exception:
                if token == self.turn:
                    await self.stop()
                raise

        self.answer = self.spawn(generate)

    async def trace(self, action, reason, verdict=None):
        # No transcript or audio in the decision trail. The client holds the last few events.
        verdict = verdict or {}
        await self.emit(
            "judge",
            action=action,
            reason=reason,
            quiet_ms=self.quiet * 32,
            done_p=verdict.get("done_p"),
            interrupt_p=verdict.get("interrupt_p"),
        )

    async def yield_floor(self):
        if self.busy:
            await self.stop()
            await self.emit("speech")

    def speculative_is_desktop(self, text: str) -> bool:
        return False

    async def start_speculative(self, spec_id: int, text: str, tier: str):
        pass

    async def _on_speculative_cancelled(self, spec_id: int, tier: str, reason: str):
        pass

    async def cancel_speculative(self, reason: str = "cancelled"):
        spec_id = self.spec_active_id
        tier = self.spec_active_tier
        if spec_id is None:
            return
        self.spec_active_id = None
        self.spec_active_key = None
        self.spec_active_text = None
        self.spec_active_tier = None
        await self._on_speculative_cancelled(spec_id, tier or "readonly", reason)

    def claim_speculative(self, text: str):
        key = compact(text)
        if self.spec_active_id is None or not key or key != self.spec_active_key:
            return None
        claimed = (self.spec_active_id, self.spec_active_tier)
        self.spec_active_id = None
        self.spec_active_key = None
        self.spec_active_text = None
        self.spec_active_tier = None
        return claimed

    def _spec_elapsed_ms(self, since_ts: float, since_frame: int) -> float:
        wall_ms = (monotonic() - since_ts) * 1000.0 if since_ts > 0 else 0.0
        frame_ms = max(0, self.frame_id - since_frame) * 32.0
        return max(wall_ms, frame_ms)

    async def _observe_speculative_caption(
        self, caption: str, *, tail_ready: bool = False, done_p: float | None = None
    ):
        text = caption.strip()
        key = compact(text)
        if not key:
            return
        now = monotonic()
        if is_high_risk(text):
            self.spec_high_risk = True
            await self.cancel_speculative("high_risk_blocked")
            if not self.spec_high_risk_notified:
                self.spec_high_risk_notified = True
                await self.emit(
                    "speculative",
                    state="blocked_high_risk",
                    tier="high_risk",
                    reason="命中高危动作，禁用抢跑",
                )
            return
        if self.spec_active_key is not None and key != self.spec_active_key:
            await self.cancel_speculative("text_changed")
        if key != self.spec_candidate_key:
            self.spec_candidate_key = key
            self.spec_candidate_text = text
            self.spec_candidate_since = now
            self.spec_candidate_frame = self.frame_id
        else:
            self.spec_candidate_text = text
        if self.spec_active_key == key:
            return
        stable_ms = self._spec_elapsed_ms(
            self.spec_candidate_since, self.spec_candidate_frame
        )
        since_last_ms = (
            self._spec_elapsed_ms(
                self.spec_last_dispatch_at, self.spec_last_dispatch_frame
            )
            if self.spec_attempts > 0
            else float(TIMING.speculative_cooldown_ms)
        )
        decision = evaluate_speculative(
            text,
            voiced=self.voiced,
            overlap=self.overlap,
            spoken=self.echo_reference,
            stable_ms=stable_ms,
            since_last_ms=since_last_ms,
            attempts=self.spec_attempts,
            done_p=done_p,
            is_desktop=self.speculative_is_desktop(text),
            tail_ready=tail_ready,
            high_risk_latched=self.spec_high_risk,
        )
        if not decision.allow:
            return
        self._spec_seq += 1
        spec_id = self._spec_seq
        self.spec_attempts += 1
        self.spec_last_dispatch_at = now
        self.spec_last_dispatch_frame = self.frame_id
        self.spec_active_id = spec_id
        self.spec_active_key = key
        self.spec_active_text = text
        self.spec_active_tier = decision.tier
        await self.start_speculative(spec_id, text, decision.tier)

    async def partial(self, pcm, probe=False, stream=None):
        stream = stream or self.input_stream
        if probe:
            result, verdict = await asyncio.gather(
                stream.update(pcm), self.jev.one(pcm=pcm[-256000:], overlap=True)
            )
            if stream is not self.input_stream or self.quiet >= TIMING.first:
                return
            if self.busy and takeover(
                result["text"], verdict["interrupt_p"], self.echo_reference
            ):
                await self.trace("yield", "确认插话，停止旧回复", verdict)
                await self.yield_floor()
        else:
            result = await stream.update(pcm)
        if result["text"] and stream is self.input_stream and self.quiet < TIMING.first:
            if self.speech_start is not None and self.first_caption is None:
                self.first_caption = elapsed(self.speech_start)
            caption = "".join(self.previous_parts) + result["text"]
            if len(compact(caption)) >= 3 and not self.quiet:
                self.planner.preview(caption, self.overlap, self.context())
            await self.emit("partial", text=caption)
            await self._observe_speculative_caption(caption)

    async def prepare_tail(self, stream, pcm, stats):
        start = monotonic()
        result = await stream.update(pcm)
        stats["asr_tail_ms"] = elapsed(start)
        if stream is self.input_stream and self.quiet >= TIMING.asr_tail:
            caption = "".join(self.previous_parts) + result["text"]
            self.planner.preview(
                caption,
                self.overlap,
                self.context(),
            )
            if caption.strip():
                await self._observe_speculative_caption(caption, tail_ready=True)

    async def finalize(self, pcm):
        stream, tail = self.input_stream, self.tail
        if tail:
            task, length, stats = tail
            await asyncio.shield(task)
            self.timing.update(stats)
            # Jev gets all the silence. ASR needs only the first 128 ms.
            pcm = pcm[:length]
        result = await stream.update(pcm, final=True)
        if stream is self.input_stream:
            self.planner.preview(
                "".join(self.previous_parts) + result["text"],
                self.overlap,
                self.context(),
            )
        return result

    async def rollover(self, pcm):
        result = await self.input_stream.update(pcm, final=True)
        self.new_segment()
        self.previous_parts.append(result["text"])
        await self.emit("partial", text="".join(self.previous_parts))

    async def voice_control(self, text):
        """Optional host commands recognized before backchannel handling."""
        return False

    async def decide(self, pcm):
        # Recheck the acoustic endpoint only once. Extra silence must not rewrite ASR.
        start = monotonic()

        async def measured(key, request):
            t = monotonic()
            result = await request
            self.timing[key] = elapsed(t)
            return result

        if self.first_p is None:
            self.timing = {
                "voice_frame": self.frame_id - self.quiet,
                "vad_frame_ms": round(self.vad_ms / max(1, self.vad_count), 3),
                "quiet_audio_ms": self.quiet * 32,
                "endpoint_wait_ms": elapsed(self.last_voice or start),
            }
            if self.first_caption is not None:
                self.timing["first_caption_ms"] = self.first_caption
            verdict, result = await asyncio.gather(
                measured(
                    "jev_ms", self.jev.one(pcm=pcm[-256000:], overlap=self.overlap)
                ),
                measured("asr_ms", self.finalize(pcm)),
            )
            self.timing["parallel_ms"] = elapsed(start)
            text = "".join(self.previous_parts) + result["text"]
            if self.resumed_from:
                old_text, count, old_voiced = self.resumed_from
                old, current = compact(old_text), compact(text)
                if current.startswith(old):
                    extra = current[len(old) :]
                    if extra in STOP:
                        text = extra
                    elif not extra:
                        # A blip or our own cue must not promote a held fragment.
                        self.frames = self.frames[:count]
                        self.new_segment()
                        self.stored_quiet = 0
                        self.recent_quiet.clear()
                        self.voiced = old_voiced
                        self.pending = old_text
                        self.wait_frames = self.resumed_from = None
                        await self.trace("hold", "没有新的有效内容", verdict)
                        await self.emit("hold", text=old_text, review=False)
                        return
            self.resumed_from = None
        else:
            self.timing["review_wait_ms"] = round(
                elapsed(self.last_voice or start)
                - self.timing["endpoint_wait_ms"]
                - self.timing["parallel_ms"],
                3,
            )
            verdict = await self.jev.one(pcm=pcm[-256000:], overlap=self.overlap)
            self.timing["review_ms"] = elapsed(start)
            text = self.pending
        if await self.voice_control(text):
            return
        choice = decide(
            text,
            voiced=self.voiced,
            overlap=self.overlap,
            spoken=self.echo_reference,
            done_p=verdict["done_p"],
            interrupt_p=verdict["interrupt_p"],
            first_p=self.first_p,
            high_risk=self.spec_high_risk or is_high_risk(text),
        )
        plan = None
        if self.controller and choice.action not in ("stop", "ignore", "hold"):
            prediction = await self.planner.resolve(
                text, self.overlap, self.context(), self.timing
            )
            plan = combine(choice, text, self.overlap, prediction)
            choice = plan.decision
            await self.emit(
                "controller",
                route=prediction.get("route", "rules"),
                action=choice.action,
                score=prediction.get("score"),
                ms=prediction.get("elapsed_ms"),
                wait_ms=self.timing.get("controller_wait_ms"),
            )
        await self.trace(choice.action, choice.reason, verdict)
        if choice.action == "ignore":
            await self.cancel_speculative("ignore")
            self.reset_input()
            await self.emit("resume")
        elif choice.action in ("answer", "local", "stop"):
            timing, origin = self.timing, self.last_voice
            if choice.action in ("answer", "local"):
                claimed = self.claim_speculative(text)
                if claimed is None:
                    await self.cancel_speculative("final_mismatch")
                else:
                    timing = {**timing, "speculative_used": 1}
            else:
                await self.cancel_speculative("stop")
            self.reset_input()
            if choice.action == "stop" and compact(text) not in STOP:
                await self.stop()
            elif choice.action == "local":
                await self.respond(
                    text, timing=timing, origin=origin, local_line=plan.line
                )
            else:
                await self.respond(text, timing=timing, origin=origin)
        else:
            await self.yield_floor()
            self.first_p = verdict["done_p"]
            self.pending = text
            self.wait_frames = choice.retry_at
            if choice.retry_at is None:
                await self.cancel_speculative("hold")
            else:
                await self._observe_speculative_caption(
                    text, tail_ready=True, done_p=verdict["done_p"]
                )
            await self.emit("hold", text=text, review=choice.retry_at is not None)

    async def wait_for_speech(self):
        # The only exits from a hold are more speech, explicit send, cancel or discard.
        if self.quiet >= TIMING.expire:
            await self.cancel_speculative("expired")
            await self.trace("discard", "长时间没有续说，已丢弃，未发送")
            self.reset_input()
            await self.emit("resume")

    def render(self, frame: AudioFrame):
        if self.closed or len(frame.pcm) != 1024:
            raise ValueError("Expected a live session and 512 PCM16 samples")
        self.aec.render(frame)

    async def feed(self, pcm: bytes, *, end_ms: float | None = None):
        if self.closed or len(pcm) != 1024:
            raise ValueError("Expected a live session and 512 PCM16 samples")
        frame = AudioFrame(pcm, (self.frame_id + 1) * 32 if end_ms is None else end_ms)
        pcm = self.aec.capture(frame)
        if len(pcm) != 1024:
            raise ValueError("AEC must return 512 PCM16 samples")
        received = monotonic()
        self.frame_id += 1
        prob = self.vad(pcm)
        if self.frames or self.voiced or prob >= 0.58:
            self.vad_ms += elapsed(received)
            self.vad_count += 1
        if prob >= 0.36:
            self.last_voice = received
        if not self.frames and not self.voiced:
            self.pre.append(pcm)
            self.hits = self.hits + 1 if prob >= 0.58 else 0
            if self.hits < TIMING.onset:
                return
            self.frames = list(self.pre)
            self.speech_start = received
            self.voiced = self.hits
            self.overlap = self.busy
            if self.busy:
                self.echo_reference = "".join(self.lines[-3:])
            elif monotonic() - self.last_playback < 1:
                self.echo_reference = self.recent_lines
            await self.emit("duck" if self.busy else "speech")
            return

        if prob >= 0.36:
            self.tail = None
            if self.judging and not self.judging.done():
                self.judging.cancel()
            # Remove the middle of a long pause, keeping a 128 ms margin at both
            # edges. The next onset can begin before VAD crosses its threshold.
            if self.stored_quiet > 2 * TIMING.asr_tail:
                del self.frames[-(self.stored_quiet - TIMING.asr_tail) :]
                self.frames.extend(self.recent_quiet)
            self.recent_quiet.clear()
            self.stored_quiet = 0
            if self.pending is not None:
                await self.cancel_speculative("resumed_speech")
                await self.emit("speech")
                self.resumed_from = self.pending, len(self.frames), self.voiced
                self.pending = self.first_p = None
                self.next_preview = len(self.frames) + 8
            self.quiet = 0
            self.wait_frames = TIMING.first
            self.voiced += 1
        else:
            self.quiet += 1
            self.recent_quiet.append(pcm)
            if self.quiet <= TIMING.uncertain:
                self.stored_quiet += 1
        # Preserve the pause but don't fill the Jev window with silence.
        if self.quiet <= TIMING.uncertain:
            self.frames.append(pcm)
        if self.judging and not self.judging.done():
            return
        if self.rolling and not self.rolling.done():
            return
        if (
            self.spec_candidate_text
            and self.spec_active_key is None
            and not self.spec_high_risk
            and self.pending is None
        ):
            await self._observe_speculative_caption(self.spec_candidate_text)
        if self.wait_frames is None:
            await self.wait_for_speech()
        elif self.quiet >= self.wait_frames:
            self.judging = self.spawn(self.decide, b"".join(self.frames))
        elif self.quiet == TIMING.asr_tail and self.first_p is None:
            pcm = b"".join(self.frames)
            stats = {}
            task = self.spawn(self.prepare_tail, self.input_stream, pcm, stats)
            self.tail = task, len(pcm), stats
        elif len(self.frames) >= 750 and self.quiet == 0:
            if self.preview:
                self.preview.cancel()
            await self.cancel_speculative("rollover")
            self.resumed_from = None
            self.rolling = self.spawn(self.rollover, b"".join(self.frames))
            self.frames = []
        elif self.quiet == 0 and (not self.preview or self.preview.done()):
            probe = self.busy and self.voiced >= self.probe_at
            if probe or len(self.frames) >= self.next_preview:
                self.next_preview = len(self.frames) + TIMING.asr_chunk
                if probe:
                    self.probe_at = self.voiced + TIMING.probe
                self.preview = self.spawn(
                    self.partial, b"".join(self.frames), probe, self.input_stream
                )

    async def control(self, event: dict):
        if self.closed:
            raise RuntimeError("Session closed")
        kind = event.get("kind")
        if (
            kind == "submit"
            and self.pending
            and event.get("text") == self.pending
            and event.get("turn") == self.turn
        ):
            if self.judging:
                self.judging.cancel()
            text = self.pending
            timing, origin = (
                {**self.timing, "manual": True},
                self.last_voice,
            )
            await self.trace("manual", "手动确认发送")
            if self.claim_speculative(text) is None:
                await self.cancel_speculative("manual_mismatch")
            self.reset_input()
            await self.respond(text, timing=timing, origin=origin)
        elif kind == "finish_input":
            # User explicitly ended dictation (e.g. toggled panel mic off):
            # flush any held phrase or active speech segment instead of discarding it.
            for task in (self.preview, self.judging, self.rolling):
                if task:
                    task.cancel()
            text = ""
            timing, origin = dict(self.timing), self.last_voice
            if self.pending:
                text = self.pending
            elif self.frames or self.previous_parts:
                pcm = b"".join(self.frames)
                result = await self.finalize(pcm) if pcm else {"text": ""}
                text = "".join(self.previous_parts) + result.get("text", "")
            text = text.strip()
            if text:
                if self.claim_speculative(text) is None:
                    await self.cancel_speculative("finish_mismatch")
            else:
                await self.cancel_speculative("finish_empty")
            self.reset_input()
            self.vad.reset()
            self.aec.reset()
            if text:
                await self.trace("manual", "手动结束收音并提交")
                await self.respond(text, timing={**timing, "manual": True}, origin=origin)
            else:
                await self.emit("resume")
        elif kind in ("stop", "text", "mute"):
            for task in (self.preview, self.judging, self.rolling):
                if task:
                    task.cancel()
            await self.cancel_speculative(kind)
            self.reset_input()
            self.vad.reset()
            self.aec.reset()
            if kind == "text" and event.get("text", "").strip():
                await self.respond(event["text"].strip()[:500])
            elif kind == "mute":
                await self.emit("resume")
            else:
                await self.stop()
        elif kind == "heard" and event.get("turn") == self.turn and self.busy:
            self.heard = min(len(self.lines), max(self.heard, int(event["index"])))
        elif (
            kind == "played"
            and event.get("turn") == self.turn
            and self.busy
            and self.heard == len(self.lines)
        ):
            if not self.local_turn:
                self.history.append(
                    {"role": "assistant", "content": "".join(self.lines)}
                )
            self.recent_lines = "".join(self.lines[-3:])
            self.last_playback = monotonic()
            self.busy = False

    async def close(self):
        if self.closed:
            return
        await self.cancel_speculative("close")
        self.closed = True
        self.planner.clear()
        self.aec.reset()
        for task in self.jobs:
            task.cancel()
        await asyncio.gather(*self.jobs, return_exceptions=True)
        await self.input_stream.close()
