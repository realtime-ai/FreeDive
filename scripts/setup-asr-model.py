#!/usr/bin/env python3
"""Provision and SHA-256 verify mlx-community/Qwen3-ASR-1.7B-8bit locally."""

from __future__ import annotations

import concurrent.futures
import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

MODEL_KEY = "mlx-community/Qwen3-ASR-1.7B-8bit"
DEFAULT_DEST = (
    Path.home() / "Library/Application Support/OhMyDive/models/qwen3-asr-1.7b-8bit"
)


def sha256_file(path: Path) -> str:
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def verify_dir(directory: Path, files: dict[str, str]) -> bool:
    if not directory.is_dir():
        return False
    for name, expected in files.items():
        p = directory / name
        if not p.is_file() or sha256_file(p) != expected:
            return False
    return True


def link_or_copy(src: Path, dst: Path) -> None:
    if dst.exists() or dst.is_symlink():
        dst.unlink()
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)


def download_file(url: str, dest: Path, expected_sha: str) -> None:
    tmp = dest.with_suffix(dest.suffix + ".part")
    subprocess.run(
        [
            "curl",
            "-fsSL",
            "--retry",
            "3",
            "--connect-timeout",
            "15",
            "--max-time",
            "600",
            "-o",
            str(tmp),
            url,
        ],
        check=True,
    )
    actual = sha256_file(tmp)
    if actual != expected_sha:
        tmp.unlink(missing_ok=True)
        raise RuntimeError(f"SHA-256 mismatch for {dest.name}: {actual} != {expected_sha}")
    tmp.replace(dest)


def provision(models_json: Path, dest: Path) -> Path:
    spec = json.loads(models_json.read_text())[MODEL_KEY]
    revision: str = spec["revision"]
    files: dict[str, str] = spec["files"]

    if verify_dir(dest, files):
        print(f"Verified existing model at {dest} ({len(files)} files)")
        return dest

    dest.mkdir(parents=True, exist_ok=True)

    # Reuse already-verified local cache if available (fast hardlink, zero network).
    cache_candidates = [
        Path.home() / ".cache/ohmydive-bench" / revision,
        Path.home() / ".cache/huggingface/hub" / f"models--{MODEL_KEY.replace('/', '--')}" / "snapshots" / revision,
    ]
    for candidate in cache_candidates:
        if verify_dir(candidate, files):
            for name in files:
                link_or_copy(candidate / name, dest / name)
            assert verify_dir(dest, files), "Copied model failed verification"
            print(f"Linked verified model from {candidate} -> {dest}")
            return dest

    base_url = f"https://huggingface.co/{MODEL_KEY}/resolve/{revision}/"
    missing = [
        (name, sha)
        for name, sha in files.items()
        if not (dest / name).is_file() or sha256_file(dest / name) != sha
    ]
    print(f"Downloading {len(missing)} file(s) for {MODEL_KEY}@{revision[:8]} -> {dest}")
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        futures = [
            pool.submit(download_file, base_url + name, dest / name, sha)
            for name, sha in missing
        ]
        for fut in futures:
            fut.result()

    assert verify_dir(dest, files), f"Model verification failed in {dest}"
    print(f"Provisioned and verified {MODEL_KEY} at {dest}")
    return dest


def main() -> None:
    models_json = (
        Path(sys.argv[1])
        if len(sys.argv) > 1
        else Path(__file__).resolve().parents[1]
        / ".build/omni-asr/omni/sglang_omni_mlx/native/ci/models.json"
    )
    dest = Path(os.environ.get("VOICE_OMNI_ASR_MODEL") or DEFAULT_DEST).expanduser()
    provision(models_json, dest)


if __name__ == "__main__":
    main()
