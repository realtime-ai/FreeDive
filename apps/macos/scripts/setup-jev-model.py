#!/usr/bin/env python3
"""Provision and SHA-256 verify Qwen-Audio-3.1-Jev-Tiny ONNX INT8 locally."""

from __future__ import annotations

import concurrent.futures
import hashlib
import os
import subprocess
import sys
from pathlib import Path

MODEL_REPO = "ahmadw/Qwen-Audio-3.1-Jev-Tiny-ONNX-INT8"
REVISION = "cd8c9050f7287a2e173518183be47252e2ea4bd3"
DEFAULT_DEST = (
    Path.home()
    / "Library/Application Support/OhMyDive/models/qwen-audio-3.1-jev-tiny-onnx-int8"
)

ONNX_ASSETS = {
    "decoder/decoder.onnx": "a6da4e0f5debe8bf90540807987268d4414ab3c836da8f30141aa90af8ef7145",
    "frontend/frontend.onnx": "92fb8bb11a9f2b439c30f2ab726f5e2c45743e007aab6ce7af1a94103222ffb2",
    "frontend/frontend.onnx.data": "25bb3666fa5cf9c8ecfa3817e093d1768719d8be0ff06743115acaffebe61f4d",
    "audio/audio.onnx": "8f4b04d49217827f75be3281fe05f6ea0bf1cd714e452aadba85da1f1881331f",
    "tokenizer.json": "9be6569ee3ccf50bee3b0eec9efa1dda36067cd03e49ab0cf07aad35e28f5574",
}


def sha256_file(path: Path) -> str:
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def verify_dir(directory: Path) -> bool:
    if not directory.is_dir():
        return False
    for rel, expected in ONNX_ASSETS.items():
        p = directory / rel
        if not p.is_file() or sha256_file(p) != expected:
            return False
    return True


def download_file(url: str, dest: Path, expected_sha: str) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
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
        raise RuntimeError(
            f"SHA-256 mismatch for {dest.name}: {actual} != {expected_sha}"
        )
    tmp.replace(dest)


def provision(dest: Path) -> Path:
    if verify_dir(dest):
        print(f"Verified existing Jev-Tiny ONNX model at {dest} ({len(ONNX_ASSETS)} files)")
        return dest

    dest.mkdir(parents=True, exist_ok=True)
    base_url = f"https://huggingface.co/{MODEL_REPO}/resolve/{REVISION}/"
    missing = [
        (rel, sha)
        for rel, sha in ONNX_ASSETS.items()
        if not (dest / rel).is_file() or sha256_file(dest / rel) != sha
    ]
    print(f"Downloading {len(missing)} file(s) for {MODEL_REPO}@{REVISION[:8]} -> {dest}")
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        futures = [
            pool.submit(download_file, base_url + rel, dest / rel, sha)
            for rel, sha in missing
        ]
        for fut in futures:
            fut.result()

    assert verify_dir(dest), f"Model verification failed in {dest}"
    print(f"Provisioned and verified {MODEL_REPO} at {dest}")
    return dest


def main() -> None:
    dest = Path(
        sys.argv[1]
        if len(sys.argv) > 1
        else os.environ.get("VOICE_JEV") or DEFAULT_DEST
    ).expanduser()
    provision(dest)


if __name__ == "__main__":
    main()
