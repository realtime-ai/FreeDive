"""Unit tests for dynamic hotwords, backend selection, and OmniASRWorker protocol."""

from __future__ import annotations

import asyncio
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from aiohttp import web

from hotwords import DEFAULT_HOTWORDS, HotwordStore, normalize_hotwords
from omni_asr import OmniASRWorker, join_parts
from voice_runtime import LocalSession, create_asr_worker


class HotwordsTest(unittest.TestCase):
    def test_defaults_include_examples_and_requested_terms(self):
        expected = {
            "OhMyDive",
            "Excalidraw",
            "Raft",
            "Qwen",
            "GitHub",
            "Figma",
            "Notion",
            "Slack",
            "Cursor",
            "DeepSeek",
            "Cloudflare",
            "Vercel",
            "飞书",
            "腾讯会议",
            "通义千问",
            "钉钉",
            "WeCom",
            "企微",
            "OpenAI",
            "Claude",
        }
        self.assertEqual(set(DEFAULT_HOTWORDS), expected)
        self.assertEqual(len(DEFAULT_HOTWORDS), 20)

    def test_normalize_splits_and_dedupes_case_insensitively(self):
        words = normalize_hotwords("WeCom, 企微，openai\nClaude; wecom；OPENAI  ")
        self.assertEqual(words, ["WeCom", "企微", "openai", "Claude"])

    def test_seed_save_and_live_disk_reload(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "hotwords.json"
            store = HotwordStore(p)
            self.assertTrue(p.is_file())
            self.assertEqual(store.current(), list(DEFAULT_HOTWORDS))

            # Dynamic external modification on disk is picked up on next read.
            updated = ["WeCom", "企微", "OpenAI", "Claude", "Anthropic"]
            p.write_text(json.dumps({"version": 1, "hotwords": updated}), encoding="utf-8")
            os.utime(p, ns=(p.stat().st_atime_ns, p.stat().st_mtime_ns + 5_000_000))
            self.assertEqual(store.current(), updated)
            self.assertEqual(store.prompt(), "\n".join(updated))

            # Malformed mid-edit file keeps last known-good list instead of crashing.
            p.write_text("{bad json", encoding="utf-8")
            os.utime(p, ns=(p.stat().st_atime_ns, p.stat().st_mtime_ns + 5_000_000))
            self.assertEqual(store.current(), updated)

            # Reset restores built-in defaults on disk.
            store.reset()
            self.assertEqual(store.current(), list(DEFAULT_HOTWORDS))

    def test_txt_format_and_env_override(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "hotwords.txt"
            p.write_text("# comment\nWeCom\n企微\nClaude\n", encoding="utf-8")
            store = HotwordStore(p)
            self.assertEqual(store.current(), ["WeCom", "企微", "Claude"])

        with patch.dict(os.environ, {"VOICE_HOTWORDS": "OpenAI, Claude"}):
            store = HotwordStore()
            self.assertEqual(store.current(), ["OpenAI", "Claude"])


class BackendSelectionTest(unittest.TestCase):
    def test_backend_selection_and_python_fallback(self):
        with tempfile.TemporaryDirectory() as d:
            store = HotwordStore(Path(d) / "hotwords.json")
            with patch.dict(os.environ, {}, clear=False):
                os.environ.pop("VOICE_ASR_BACKEND", None)
                w = create_asr_worker(store)
                self.assertIsInstance(w, OmniASRWorker)
                self.assertEqual(w.engine, "omni_cpp")

            with patch.dict(os.environ, {"VOICE_ASR_BACKEND": "python"}):
                w = create_asr_worker(store)
                self.assertEqual(w.engine, "python_mlx")

            with patch.dict(os.environ, {"VOICE_ASR_BACKEND": "auto"}), patch(
                "voice_runtime.resolve_omni_binary", side_effect=FileNotFoundError
            ):
                w = create_asr_worker(store)
                self.assertEqual(w.engine, "python_mlx")


class OmniASRProtocolTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.ws_updates = []
        self.ws_appends = []
        self.http_requests = []

        async def handle_ws(request):
            ws = web.WebSocketResponse()
            await ws.prepare(request)
            sid = f"sess-{len(self.ws_updates) + 1}"
            async for msg in ws:
                if msg.type != web.WSMsgType.TEXT:
                    continue
                data = json.loads(msg.data)
                if data.get("type") == "session.update":
                    self.ws_updates.append(data["session"])
                    await ws.send_json(
                        {"type": "transcription_session.updated", "session_id": sid}
                    )
                elif data.get("type") == "input_audio_buffer.append":
                    self.ws_appends.append(len(data["audio"]))
                    await ws.send_json(
                        {
                            "type": "transcription.segment",
                            "segment_id": 0,
                            "text": "打开企微",
                            "is_final": False,
                        }
                    )
            return ws

        async def handle_transcribe(request):
            reader = await request.multipart()
            fields = {}
            wav_size = 0
            while part := await reader.next():
                if part.name == "file":
                    wav_size = len(await part.read())
                else:
                    fields[part.name] = await part.text()
            self.http_requests.append((fields, wav_size))
            prompt = fields.get("prompt", "")
            text = "打开WeCom和Claude" if "WeCom" in prompt else "打开微康"
            sse = f'data: {json.dumps({"type": "transcript.text.done", "text": text}, ensure_ascii=False)}\n\n'
            return web.Response(text=sse, content_type="text/event-stream")

        self.app = web.Application()
        self.app.router.add_get("/v1/realtime", handle_ws)
        self.app.router.add_post("/v1/audio/transcriptions", handle_transcribe)
        self.runner = web.AppRunner(self.app)
        await self.runner.setup()
        self.site = web.TCPSite(self.runner, "127.0.0.1", 0)
        await self.site.start()
        self.port = self.site._server.sockets[0].getsockname()[1]

    async def asyncTearDown(self):
        await self.runner.cleanup()

    async def test_streaming_preview_final_hold_resume_and_dynamic_hotwords(self):
        with tempfile.TemporaryDirectory() as d:
            store = HotwordStore(Path(d) / "hotwords.json")
            worker = OmniASRWorker(hotwords=store)
            worker._port = self.port
            import aiohttp

            worker._http = aiohttp.ClientSession(trust_env=False)
            self.addAsyncCleanup(worker.close)

            # 1) Streaming partial + final with default hotwords (contains WeCom & Claude)
            chunk = bytes(16000)  # 0.5s PCM16
            partial = await worker.one(pcm=chunk, stream=1, offset=0, final=False)
            self.assertEqual(partial["text"], "打开企微")
            self.assertEqual(partial["offset"], 8000)
            self.assertIn("WeCom", self.ws_updates[0]["final_prompt"])
            self.assertIn("Claude", self.ws_updates[0]["final_prompt"])

            final1 = await worker.one(pcm=chunk, stream=1, offset=8000, final=True)
            self.assertEqual(final1["text"], "打开WeCom和Claude")
            self.assertEqual(final1["offset"], 16000)
            fields1, wav_size1 = self.http_requests[0]
            self.assertEqual(fields1["realtime_session"], "sess-1")
            self.assertEqual(fields1["guess_auto_language"], "true")
            self.assertEqual(fields1["audio_layout"], "voxt_swift")
            self.assertEqual(wav_size1, 44 + 32000)

            # 2) Simulate Jev hold -> user continues speaking on same stream=1
            final2 = await worker.one(pcm=chunk, stream=1, offset=16000, final=True)
            self.assertEqual(final2["offset"], 24000)
            _, wav_size2 = self.http_requests[1]
            self.assertEqual(wav_size2, 44 + 48000)

            # 3) Discard segment cleanly
            res = await worker.one(stream=1, discard=True)
            self.assertEqual(res, {"discarded": True})

            # 4) Dynamically remove WeCom and verify next utterance immediately uses updated list
            store.update(["OpenAI"])
            final3 = await worker.one(pcm=chunk, stream=2, offset=0, final=True)
            self.assertEqual(final3["text"], "打开微康")
            fields3, _ = self.http_requests[2]
            self.assertEqual(fields3["prompt"], "OpenAI")

    async def test_session_dynamic_hotwords_control_events(self):
        with tempfile.TemporaryDirectory() as d:
            store = HotwordStore(Path(d) / "hotwords.json")
            asr = AsyncMock()
            asr.hotwords = store
            asr.engine = "omni_cpp"
            jev = AsyncMock()
            output = AsyncMock()

            class DummyLocal(LocalSession):
                async def compose(self, history, send, local_line):
                    return {}

            session = DummyLocal(output, [asr, jev], None)
            self.addAsyncCleanup(session.close)
            await session.ready(reference=False)

            events = [c.args[0] for c in output.event.await_args_list]
            self.assertEqual(events[0]["kind"], "ready")
            self.assertEqual(events[0]["asr_engine"], "omni_cpp")
            self.assertEqual(events[1]["kind"], "hotwords")
            self.assertEqual(len(events[1]["hotwords"]), 20)

            await session.control(
                {"kind": "set_hotwords", "hotwords": ["WeCom", "企微", "Claude"]}
            )
            self.assertEqual(store.current(), ["WeCom", "企微", "Claude"])
            last = output.event.await_args_list[-1].args[0]
            self.assertEqual(last["kind"], "hotwords")
            self.assertEqual(last["hotwords"], ["WeCom", "企微", "Claude"])

    def test_join_parts_spacing(self):
        self.assertEqual(join_parts(["打开", "WeCom"]), "打开WeCom")
        self.assertEqual(join_parts(["Open", "Claude"]), "Open Claude")


if __name__ == "__main__":
    unittest.main()
