#!/usr/bin/env python3
"""Safe OTA1 flasher and USB JSON command tester for OhMyDive on M5Stack StopWatch.

Always flashes to OTA1 (0x510000), retaining the factory app in OTA0 (0x20000) and
backing up NVS/otadata before writing. Run with ESP-IDF's Python:
  python3 scripts/device.py install --port /dev/cu.usbmodemXXXX
"""
import argparse
import binascii
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import termios
import time

ROOT = Path(__file__).resolve().parents[1]


def parse_expected_mac(raw):
    if not raw:
        return None
    cleaned = raw.replace(':', '').replace('-', '').strip()
    return bytes.fromhex(cleaned)


def connect(port, expected_mac=None):
    import esptool
    rom = esptool.detect_chip(port=port, baud=115200, connect_attempts=3)
    mac = bytes(rom.read_mac())
    if expected_mac is not None and mac != expected_mac:
        rom.hard_reset()
        rom._port.close()
        raise RuntimeError(f'Connected MAC {mac.hex(":")} != expected {expected_mac.hex(":")}')
    stub = rom.run_stub()
    stub.flash_spi_attach(0)
    stub.change_baud(921600)
    return stub


def flash_chunk(port, address, file_path):
    subprocess.run([
        sys.executable, '-m', 'esptool', '--chip', 'esp32s3', '--port', port,
        '--baud', '921600', '--connect-attempts', '3', '--after', 'hard_reset',
        'write_flash', hex(address), str(file_path),
    ], check=True)


def boot_app(port, expected_mac=None):
    import esptool
    rom = esptool.detect_chip(port=port, baud=115200, connect_attempts=3)
    try:
        if expected_mac is not None and bytes(rom.read_mac()) != expected_mac:
            raise RuntimeError('Unexpected MAC on reboot')
        try:
            rom.watchdog_reset()
        except termios.error as err:
            if err.args[0] != 6:
                raise
    finally:
        rom._port.close()


def install(port, image_path=None, expected_mac=None):
    image = Path(image_path) if image_path else ROOT / '.build/firmware-build/StopWatch-UserDemo.bin'
    if not image.is_file() or image.stat().st_size >= 0x4f0000:
        raise RuntimeError(f'Firmware missing or exceeds OTA1 slot: {image}')

    recovery = ROOT / '.device/recovery'
    recovery.mkdir(parents=True, exist_ok=True, mode=0o700)
    stub = connect(port, expected_mac=expected_mac)
    try:
        table = stub.read_flash(0x8000, 4096)
        apps = []
        for offset in range(0, 4096, 32):
            magic, kind, _, start, size, _, _ = struct.unpack_from('<HBBII16sI', table, offset)
            if magic != 0x50aa:
                break
            if kind == 0:
                apps.append((start, size))
        if apps != [(0x20000, 0x4f0000), (0x510000, 0x4f0000)]:
            raise RuntimeError(f'Unexpected partition layout: {apps}')

        boot = stub.read_flash(0xd000, 8192)
        snapshot = ROOT / '.device/snapshots' / time.strftime('%Y%m%d-%H%M%S')
        snapshot.mkdir(parents=True, mode=0o700)
        manifest = {}
        for name, addr, size in [('nvs', 0x9000, 16384), ('otadata', 0xd000, 8192)]:
            val = boot if name == 'otadata' else stub.read_flash(addr, size)
            p = snapshot / f'{name}.bin'
            p.write_bytes(val)
            p.chmod(0o600)
            manifest[name] = {'address': addr, 'size': len(val), 'sha256': hashlib.sha256(val).hexdigest()}
            rec = recovery / f'{name}.bin'
            if not rec.exists():
                rec.write_bytes(val)
                rec.chmod(0o600)
        (snapshot / 'manifest.json').write_text(json.dumps(manifest, indent=2))

        valid = []
        for sector in (0, 1):
            seq = struct.unpack_from('<I', boot, sector * 4096)[0]
            crc = struct.unpack_from('<I', boot, sector * 4096 + 28)[0]
            if seq != 0xffffffff and crc == (binascii.crc32(struct.pack('<I', seq), 0xffffffff) & 0xffffffff):
                valid.append((seq, sector))
        latest, sector = max(valid, default=(0, 1))
        sequence = latest + 1
        if (sequence - 1) % 2 != 1:
            sequence += 1
        selector = bytearray(b'\xff' * 4096)
        struct.pack_into('<I', selector, 0, sequence)
        struct.pack_into('<I', selector, 24, 2)  # ESP_OTA_IMG_VALID
        struct.pack_into('<I', selector, 28, binascii.crc32(selector[:4], 0xffffffff) & 0xffffffff)
        selector_path = ROOT / '.device/ota1-selector.bin'
        selector_path.write_bytes(selector)
        selector_path.chmod(0o600)
    finally:
        stub.hard_reset()
        stub._port.close()

    flash_chunk(port, 0x510000, image)
    flash_chunk(port, 0xd000 + (1 - sector) * 4096, selector_path)
    boot_app(port, expected_mac=expected_mac)
    print('✅ Installed OhMyDive-Click into OTA1 (factory OTA0 preserved).')


def send_usb_cmd(port, payload_json):
    import serial
    with serial.Serial(port=port, baudrate=115200, timeout=1.0, write_timeout=2.0) as conn:
        line = payload_json.strip() + '\n'
        conn.write(line.encode('utf-8'))
        conn.flush()
        deadline = time.monotonic() + 2.5
        while time.monotonic() < deadline:
            raw = conn.readline()
            if raw:
                print(raw.decode('utf-8', errors='replace').rstrip())
                break


def main():
    parser = argparse.ArgumentParser(description='OhMyDive M5Stack StopWatch tool')
    sub = parser.add_subparsers(dest='cmd', required=True)

    p_inst = sub.add_parser('install', help='Flash OhMyDive firmware safely to OTA1')
    p_inst.add_argument('--port', required=True)
    p_inst.add_argument('--image')
    p_inst.add_argument(
        '--expected-mac',
        default=os.environ.get('OHMYDIVE_ESP32_MAC', ''),
        help='Optional target device MAC (AA:BB:CC:DD:EE:FF) safety check before flashing',
    )

    p_send = sub.add_parser('send', help='Send a JSON command over USB Serial JTAG')
    p_send.add_argument('--port', required=True)
    p_send.add_argument('payload', help='JSON string, e.g. \'{"t":"tap","x":0.5,"y":0.5}\'')

    args = parser.parse_args()
    if args.cmd == 'install':
        install(args.port, args.image, expected_mac=parse_expected_mac(args.expected_mac))
    elif args.cmd == 'send':
        send_usb_cmd(args.port, args.payload)


if __name__ == '__main__':
    main()
