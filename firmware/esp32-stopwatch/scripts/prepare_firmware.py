#!/usr/bin/env python3
"""Prepare M5Stack StopWatch hardware base + OhMyDive BLE HID overlay.

Disk-smart: if OHMYDIVE_STOPWATCH_CACHE points to a local M5StopWatch-UserDemo
checkout with pre-fetched components, symlinks its read-only third-party
components to save ~480MB of disk space; otherwise clones pinned upstream
M5StopWatch-UserDemo dependencies automatically.
"""
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / '.build' / 'firmware-source'
_cache_env = os.environ.get('OHMYDIVE_STOPWATCH_CACHE', '').strip()
LOCAL_CACHE = Path(_cache_env) if _cache_env else None
REVISION = 'ab9336692458b8ac234573c7d070c40135ae5061'


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True)


def ensure_base_repo():
    SOURCE.parent.mkdir(parents=True, exist_ok=True)
    if not SOURCE.exists():
        if LOCAL_CACHE is not None and (LOCAL_CACHE / '.git').exists():
            print('Cloning base repo from local cache...', flush=True)
            run('git', 'clone', '--quiet', '--local', str(LOCAL_CACHE), str(SOURCE))
        else:
            run('git', 'clone', '--quiet', '--filter=blob:none',
                'https://github.com/m5stack/M5StopWatch-UserDemo.git', str(SOURCE))
    run('git', 'checkout', '--quiet', '--detach', REVISION, cwd=SOURCE)


def ensure_dependencies():
    repos = json.loads((SOURCE / 'repos.json').read_text())

    def fetch_one(item):
        rel = item['path']
        target = SOURCE / rel
        cached = (LOCAL_CACHE / rel) if LOCAL_CACHE is not None else None
        if target.exists() or target.is_symlink():
            return
        target.parent.mkdir(parents=True, exist_ok=True)
        if cached is not None and cached.exists():
            target.symlink_to(cached)
            print(f'{rel} linked from local cache', flush=True)
            return
        args = ['git', '-c', 'advice.detachedHead=false', 'clone', '--quiet', '--depth', '1', '--branch', item['branch']]
        if item.get('with_submodules'):
            args.extend(['--recurse-submodules', '--shallow-submodules'])
        run(*args, item['url'], str(target))
        if item.get('patch'):
            run('git', 'apply', str(SOURCE / item['patch']), cwd=target)
        print(f'{rel} cloned', flush=True)

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(fetch_one, repos))

    # Reuse managed_components cache if present locally
    if LOCAL_CACHE is not None:
        cached_mc = LOCAL_CACHE / 'managed_components'
        target_mc = SOURCE / 'managed_components'
        if cached_mc.exists() and not (target_mc.exists() or target_mc.is_symlink()):
            target_mc.symlink_to(cached_mc)
            print('managed_components linked from local cache', flush=True)


def apply_overlay():
    overlay_root = ROOT / 'firmware' / 'overlay'
    for item in overlay_root.rglob('*'):
        if item.is_file():
            dst = SOURCE / item.relative_to(overlay_root)
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(item, dst)

    # Brand boot logo on M5Stack StopWatch
    header = SOURCE / 'main' / 'hal' / 'hal.h'
    text = subprocess.check_output(['git', 'show', 'HEAD:main/hal/hal.h'], cwd=SOURCE, text=True)
    text = text.replace('_label_logo->setText("StopWatch")', '_label_logo->setText("OhMyDive")')
    text = text.replace('_label_version->setText(common::FirmwareVersion)', '_label_version->setText("0.1.0")')
    header.write_text(text)

    # Ensure main/CMakeLists.txt links NimBLE, USB Serial JTAG, HAL, Wi-Fi, NVS
    cmake = SOURCE / 'main' / 'CMakeLists.txt'
    text = subprocess.check_output(['git', 'show', 'HEAD:main/CMakeLists.txt'], cwd=SOURCE, text=True)
    requirements = (
        'bt esp_http_client esp-tls esp_driver_usb_serial_jtag lvgl mooncake mooncake_log '
        'smooth_ui_toolkit M5GFX M5IOE1 M5PM1 BMI270_BMM150_Sensor ArduinoJson '
        'espressif__esp_codec_dev espressif__i2c_bus espressif__esp-dsp 78__esp-wifi-connect '
        'nvs_flash esp_timer esp_wifi esp_netif fatfs esp_http_server app_update'
    )
    cmake.write_text(text.replace('INCLUDE_DIRS', 'PRIV_REQUIRES ' + requirements + '\n    INCLUDE_DIRS'))

    defaults = subprocess.check_output(['git', 'show', 'HEAD:sdkconfig.defaults'], cwd=SOURCE, text=True)
    defaults += '\n' + (ROOT / 'firmware' / 'sdkconfig.defaults').read_text()
    (SOURCE / 'sdkconfig.defaults').write_text(defaults)

    stamp = SOURCE / '.ohmydive-config-hash'
    digest = hashlib.sha256(defaults.encode()).hexdigest()
    if not stamp.exists() or stamp.read_text() != digest:
        (SOURCE / 'sdkconfig').unlink(missing_ok=True)
        stamp.write_text(digest)

    project = SOURCE / 'CMakeLists.txt'
    text = subprocess.check_output(['git', 'show', 'HEAD:CMakeLists.txt'], cwd=SOURCE, text=True)
    project.write_text(text.replace(
        'project(StopWatch-UserDemo)',
        'set(PROJECT_VER "0.1.0-ohmydive.1")\nproject(StopWatch-UserDemo)'
    ))
    print('Prepared OhMyDive-ESP32 firmware source at', SOURCE)


if __name__ == '__main__':
    ensure_base_repo()
    ensure_dependencies()
    apply_overlay()
