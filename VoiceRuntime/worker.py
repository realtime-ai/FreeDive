"""Offline inference workers. Stdout is reserved for the local JSONL transport."""

import base64
import json
import os
import queue
import sys
import threading
from pathlib import Path

import numpy as np

ROOT = Path(os.environ["VOICE_ROOT"])
ASR = ROOT.parent / "asr-streaming/models/qwen3-asr-mlx-4bit-mixed"


def samples(req):
    return np.frombuffer(base64.b64decode(req["pcm"]), "<i2").astype("f") / 32768


class StreamingASR:
    """A single MLX session serves one local caller at a time."""

    def __init__(self, model):
        self.model = model
        self.state = self.key = None
        self.offset = 0

    def __call__(self, req):
        key = req.get("stream")
        offset = req.get("offset", 0)
        if req.get("discard"):
            if key == self.key:
                self.state = self.key = None
                self.offset = 0
            yield {"discarded": True}
            return
        if offset == 0:
            self.state = self.model.init_streaming(
                language="Chinese",
                chunk_size_sec=0.512,
                max_context_sec=26,
                max_new_tokens=160,
                reuse_window_prefix=True,
                finalization_mode="latency",
            )
            self.key, self.offset = key, 0
        if key != self.key or offset != self.offset or self.state is None:
            raise ValueError("ASR stream out of sync")
        pcm = samples(req)
        final = req.get("final", True)
        if pcm.size:
            # The controller coalesces packets while MLX is busy. Decode exactly
            # once per update, leaving a short final block for finish_streaming.
            self.state.chunk_size_samples = len(pcm) + int(final)
            self.state = self.model.feed_audio(pcm, self.state)
            self.offset += len(pcm)
        if final:
            self.state = self.model.finish_streaming(self.state)
        result = {"text": self.state.text.strip(), "offset": self.offset}
        # A Jev hold can be followed by more speech. In mlx-qwen3-asr 0.4.4
        # finish_streaming flushes the tail and preserves the live window.
        if final and key is None:
            self.state = self.key = None
            self.offset = 0
        yield result


def acoustic_turn(pcm):
    """Endpoint probability from trailing silence when local Jev weights are unavailable."""
    if pcm.size == 0:
        return {"done_p": 0.0, "interrupt_p": None}
    loud = np.flatnonzero(np.abs(pcm) > 0.012)
    if loud.size == 0:
        return {"done_p": 0.95, "interrupt_p": None}
    tail = (pcm.size - 1 - int(loud[-1])) / 16000
    if tail >= 0.42:
        done_p = 0.95
    elif tail >= 0.20:
        done_p = 0.70
    else:
        done_p = 0.12
    return {"done_p": done_p, "interrupt_p": None}


def load(kind):
    if kind == "asr":
        import mlx.core as mx
        from mlx_qwen3_asr import Session

        model = Session(model=str(os.environ.get("VOICE_ASR", ASR)), dtype=mx.float16)

        run = StreamingASR(model)
    elif kind == "jev":
        spec = json.loads(
            (Path(__file__).with_name("turn.json")).read_text()
        )
        turn = {
            "type": spec["task"],
            "instructions": spec["question"],
            "criteria": spec["criteria"],
        }
        floor = {
            "type": "choice",
            "instructions": "During an assistant reply, is the user taking the floor?",
            "criteria": {
                "interrupt": "The user wants to speak or stop the reply.",
                "ack": "A short encouraging acknowledgement. The assistant can continue.",
            },
        }
        from jev_onnx import JevOnnxRunner, has_onnx_assets, resolve_jev_model_dir

        backend_pref = os.environ.get("VOICE_JEV_BACKEND", "auto").strip().lower()
        model_dir = resolve_jev_model_dir()

        def _make_acoustic():
            def run(req):
                yield acoustic_turn(samples(req))

            run.backend = "acoustic"
            run.engine = "acoustic"
            return run

        if backend_pref == "acoustic":
            return _make_acoustic()

        if backend_pref in ("auto", "onnx", "") and has_onnx_assets(model_dir):
            runner = JevOnnxRunner(
                model_dir, turn_question=turn, floor_question=floor
            )

            def run(req):
                yield runner.predict(
                    samples(req), overlap=bool(req.get("overlap"))
                )

            run.backend = "jev"
            run.engine = "onnx_int8"
            return run

        if backend_pref == "onnx":
            raise FileNotFoundError(
                f"VOICE_JEV_BACKEND=onnx requested, but ONNX assets missing in {model_dir}"
            )

        if backend_pref in ("auto", "mlx", ""):
            try:
                if not model_dir.is_dir():
                    raise FileNotFoundError(model_dir)
                from mlx_vlm import load as load_jev, predict

                model, processor = load_jev(str(model_dir))

                def run(req):
                    q = {"turn": turn}
                    if req.get("overlap"):
                        q["floor"] = floor
                    answers = predict(model, processor, None, q, audio=[samples(req)])[
                        "answers"
                    ]
                    yield {
                        "done_p": answers["turn"]["probability"],
                        "interrupt_p": answers.get("floor", {})
                        .get("probabilities", {})
                        .get("interrupt"),
                    }

                run.backend = "jev"
                run.engine = "mlx_vlm"
                return run
            except (ImportError, FileNotFoundError, OSError):
                if backend_pref == "mlx":
                    raise
                # Local Jev weights are optional in auto mode. Fall back to an
                # acoustic endpoint estimate so the voice path still works.
                return _make_acoustic()

        raise ValueError(
            f"Unsupported VOICE_JEV_BACKEND={backend_pref!r}. Use 'auto', 'onnx', 'mlx', or 'acoustic'."
        )
    else:
        raise ValueError(kind)
    return run


def main():
    protocol = os.fdopen(os.dup(1), "w", buffering=1)
    os.dup2(2, 1)
    run = load(sys.argv[1])
    pending = queue.Queue()
    cancelled_through = 0

    def listen():
        nonlocal cancelled_through
        for line in sys.stdin:
            req = json.loads(line)
            if "cancel" in req:
                cancelled_through = req["cancel"]
            else:
                pending.put(req)
        pending.put(None)

    threading.Thread(target=listen, daemon=True).start()
    print(
        json.dumps(
            {
                "ready": True,
                "backend": getattr(run, "backend", sys.argv[1]),
                "engine": getattr(run, "engine", getattr(run, "backend", sys.argv[1])),
            }
        ),
        file=protocol,
    )
    while (req := pending.get()) is not None:
        key = req["id"]
        if key <= cancelled_through:
            continue
        try:
            for event in run(req):
                if key <= cancelled_through:
                    break
                print(json.dumps({"id": key, **event}), file=protocol)
            print(json.dumps({"id": key, "end": True}), file=protocol)
        except Exception as exc:
            print(json.dumps({"id": key, "error": str(exc)}), file=protocol)


if __name__ == "__main__":
    main()
