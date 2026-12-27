"""Dynamic ASR hotword table with disk persistence and live reload."""

from __future__ import annotations

import json
import os
import re
from pathlib import Path
from typing import Iterable

DEFAULT_HOTWORDS: tuple[str, ...] = (
    # Example benchmark hotwords (EN/mixed + ZH)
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
    # Added per user request
    "WeCom",
    "企微",
    "OpenAI",
    "Claude",
)

DEFAULT_HOTWORDS_PATH = (
    Path.home() / "Library/Application Support/OhMyDive/hotwords.json"
)

_SPLIT_RE = re.compile(r"[\r\n,，;；]+")


def normalize_hotwords(raw: str | Iterable[str] | None) -> list[str]:
    """Normalize, strip, and case-insensitively deduplicate hotwords preserving order."""
    if raw is None:
        return []
    if isinstance(raw, str):
        items: Iterable[str] = _SPLIT_RE.split(raw)
    else:
        items = raw
    result: list[str] = []
    seen: set[str] = set()
    for item in items:
        if not isinstance(item, str):
            continue
        word = item.strip()
        if not word:
            continue
        key = word.casefold()
        if key in seen:
            continue
        seen.add(key)
        result.append(word)
    return result


def default_hotwords_path() -> Path:
    override = os.environ.get("VOICE_HOTWORDS_FILE", "").strip()
    if override:
        return Path(override).expanduser()
    return DEFAULT_HOTWORDS_PATH


class HotwordStore:
    """Thread/async-safe hotword store with mtime-based live reload and atomic saves."""

    def __init__(self, path: Path | str | None = None, *, seed_default: bool = True):
        self.path = Path(path).expanduser() if path is not None else default_hotwords_path()
        self._seed_default = seed_default
        self._words: list[str] = list(DEFAULT_HOTWORDS)
        self._sig: tuple[int, int] | None = None
        self._override: list[str] | None = None
        if "VOICE_HOTWORDS" in os.environ and path is None:
            self._override = normalize_hotwords(os.environ["VOICE_HOTWORDS"])
            self._words = list(self._override)
        else:
            self._ensure_seeded()
            self.reload()

    def _ensure_seeded(self) -> None:
        if not self._seed_default or self.path.exists():
            return
        try:
            self._write_file(list(DEFAULT_HOTWORDS))
        except OSError:
            pass

    def _write_file(self, words: list[str]) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.path.with_name(f".{self.path.name}.{os.getpid()}.tmp")
        if self.path.suffix.lower() == ".txt":
            body = "\n".join(words) + ("\n" if words else "")
        else:
            body = json.dumps(
                {"version": 1, "hotwords": words},
                ensure_ascii=False,
                indent=2,
            ) + "\n"
        tmp.write_text(body, encoding="utf-8")
        os.replace(tmp, self.path)
        st = self.path.stat()
        self._sig = (st.st_mtime_ns, st.st_size)

    def _parse_file(self) -> list[str]:
        raw = self.path.read_text(encoding="utf-8")
        if self.path.suffix.lower() == ".txt":
            lines = [
                line
                for line in raw.splitlines()
                if line.strip() and not line.lstrip().startswith("#")
            ]
            return normalize_hotwords(lines)
        data = json.loads(raw)
        if isinstance(data, list):
            return normalize_hotwords(data)
        if isinstance(data, dict):
            if data.get("enabled") is False:
                return []
            return normalize_hotwords(data.get("hotwords", []))
        return []

    def reload(self) -> list[str]:
        """Reload from disk if the file changed (or if not yet loaded)."""
        if self._override is not None:
            return list(self._override)
        try:
            st = self.path.stat()
        except FileNotFoundError:
            self._sig = None
            return list(self._words)
        except OSError:
            return list(self._words)
        sig = (st.st_mtime_ns, st.st_size)
        if sig == self._sig:
            return list(self._words)
        try:
            self._words = self._parse_file()
            self._sig = sig
        except (OSError, ValueError, json.JSONDecodeError):
            # Keep last known-good list if file is mid-edit.
            pass
        return list(self._words)

    def current(self) -> list[str]:
        return self.reload()

    def prompt(self) -> str:
        words = self.current()
        return "\n".join(words)

    def update(self, raw: str | Iterable[str], *, persist: bool = True) -> list[str]:
        words = normalize_hotwords(raw)
        self._override = None
        self._words = words
        if persist:
            self._write_file(words)
        else:
            self._override = list(words)
        return list(self._words)

    def reset(self, *, persist: bool = True) -> list[str]:
        return self.update(DEFAULT_HOTWORDS, persist=persist)
