#!/usr/bin/env python3
"""Render app/images: glows, orbs, comets, icons and titles. Needs Pillow and NumPy.

Usage: render_assets.py <NotoSansSC-Bold.otf>
"""
import json
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

APP = Path(__file__).resolve().parents[1] / 'app'
OUT = APP / 'images'
S = 8  # supersampling
W = (255, 255, 255, 255)
PANEL = 466
ORB_Y = 156  # orb centre on the panel; x is the panel centre

TITLES = {'wait': '等待配对', 'ready': '准备就绪', 'run': '正在执行', 'alert': '需要确认', 'stop': '已急停'}
# name: (highlight, body, shade)
PALETTE = {
    'wait': ('#A5B4FC', '#4F6BFF', '#1E1B6B'),
    'ready': ('#A7F3D0', '#14C8A0', '#04453F'),
    'run': ('#BAE6FD', '#1FA2FF', '#0B2F7A'),
    'alert': ('#FEF3C7', '#FFA51F', '#8A2C04'),
    'stop': ('#FECACA', '#FF4A4A', '#6B0A1E'),
}


def rgb(hexa):
    return np.array([int(hexa[i:i + 2], 16) for i in (1, 3, 5)], float)


def smooth(x):
    x = np.clip(x, 0, 1)
    return x * x * (3 - 2 * x)


def mix(a, b, t):
    return a + (b - a) * t[..., None]


def grid(w, h, sx, sy):
    y, x = np.mgrid[0:h, 0:w]
    return (x + .5) * sx, (y + .5) * sy


def glow(name):
    """Opaque 128 px backdrop, drawn over the whole panel with linear sampling."""
    n = 128
    x, y = grid(n, n, PANEL / n, PANEL / n)
    body = rgb(PALETTE[name][1])
    halo = np.exp(-(np.hypot(x - 233, y - ORB_Y) / 118) ** 2) * .50
    edge = smooth((np.hypot(x - 233, y - 233) - 150) / 90) * .13
    v = body * (halo + edge)[..., None]
    v = np.clip(v, 0, 255)
    Image.fromarray(v.astype(np.uint8)).save(OUT / f'glow_{name}.png', optimize=True)


def orb(name):
    """Glass sphere: body gradient, rim light, top reflection."""
    n, r = 128, 61
    hi, body, shade = map(rgb, PALETTE[name])
    x, y = grid(n, n, 1, 1)
    dx, dy = (x - 64) / r, (y - 64) / r
    d = np.hypot(dx, dy)
    c = mix(body, shade, smooth(np.hypot(dx * .9, dy + .45) / 1.45))
    c = mix(c, hi, np.exp(-((dx + .28) ** 2 + (dy + .55) ** 2) / .10) * .55)
    c = mix(c, hi, smooth((d - .80) / .2) * np.clip(-dy * .55 + .30, 0, 1))
    c = mix(c, body, np.exp(-(dx ** 2 / .35 + (dy - .78) ** 2 / .05)) * .55)
    a = np.clip((1 - d) * r + .5, 0, 1) * 255
    Image.fromarray(np.dstack([np.clip(c, 0, 255), a]).astype(np.uint8), 'RGBA').save(OUT / f'orb_{name}.png', optimize=True)


def comet(name):
    """Light travelling clockwise along the bezel. A 256x64 tile whose head is at x=226."""
    hi, body, _ = map(rgb, PALETTE[name])
    w, h, radius = 256, 64, 224
    x, y = grid(w, h, 1, 1)
    cx, cy = 226, 9 + radius  # ring centre in tile space
    ang = np.arctan2(x - cx, cy - y)  # 0 at the head, negative along the tail
    off = np.abs(np.hypot(x - cx, y - cy) - radius)
    tail = np.clip(1 + ang / 1.0, 0, 1) ** 2.2 * (ang <= 0)
    core = np.clip(2.6 - off, 0, 1) * tail
    halo = np.exp(-(off / 5) ** 2) * tail * .45
    dist = np.hypot(x - cx, y - 9)
    head = np.clip(4.8 - dist, 0, 1)
    bloom = np.exp(-(dist / 8) ** 2) * .7
    a = np.clip(np.maximum(core, head) + halo + bloom, 0, 1)
    c = mix(body, rgb('#FFFFFF'), np.clip(head + core * tail ** 3 * .6, 0, 1))
    c = mix(c, hi, np.clip(bloom * .5, 0, 1))
    Image.fromarray(np.dstack([np.clip(c, 0, 255), a * 255]).astype(np.uint8), 'RGBA').save(OUT / f'comet_{name}.png', optimize=True)


def title(name, text, font_path):
    font = ImageFont.truetype(font_path, 44)
    img = Image.new('RGBA', (256, 64), (255, 255, 255, 0))
    ImageDraw.Draw(img).text((128, 32), text, font=font, fill=W, anchor='mm')
    img.save(OUT / f'title_{name}.png', optimize=True)


def icon(name, draw):
    """Drawn on a 64-unit canvas."""
    n = 64 * S
    mask = Image.new('L', (n, n), 0)
    draw(ImageDraw.Draw(mask))
    a = np.asarray(mask.resize((64, 64), Image.LANCZOS), float) / 255
    img = Image.fromarray(np.dstack([np.full((64, 64, 3), 255.), a * 255]).astype(np.uint8), 'RGBA')
    img.save(OUT / f'icon_{name}.png', optimize=True)


def line(d, pts, width=6):
    pts = [(x * S, y * S) for x, y in pts]
    d.line(pts, fill=255, width=width * S, joint='curve')
    r = width * S / 2
    for x, y in (pts[0], pts[-1]):
        d.ellipse((x - r, y - r, x + r, y + r), fill=255)


def play(d):
    line(d, [(23, 13), (23, 51), (52, 32), (23, 13), (23, 30)], 6)
    d.polygon([(x * S, y * S) for x, y in [(23, 13), (23, 51), (52, 32)]], fill=255)


def alert(d):
    line(d, [(32, 9), (32, 36)], 8)
    d.ellipse((27 * S, 46 * S, 37 * S, 56 * S), fill=255)


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for old in OUT.glob('*.png'):
        old.unlink()
    for name, text in TITLES.items():
        glow(name)
        orb(name)
        title(name, text, sys.argv[1])
    comet('wait')
    comet('run')
    icon('wait', lambda d: line(d, [(16, 19), (47, 45), (32, 58), (32, 6), (47, 19), (16, 45)], 5))
    icon('ready', lambda d: line(d, [(11, 34), (26, 48), (53, 17)], 8))
    icon('run', play)
    icon('alert', alert)
    icon('stop', lambda d: d.rounded_rectangle((15 * S, 15 * S, 49 * S, 49 * S), 8 * S, fill=255))
    linear = ('glow', 'orb', 'comet')
    manifest = {
        f'images/{p.name}': {'format': 'indexed8', **({'linear': True} if p.name.startswith(linear) else {})}
        for p in sorted(OUT.glob('*.png'))
    }
    (APP / 'images.json').write_text(json.dumps(manifest, indent=2) + '\n')


if __name__ == '__main__':
    main()
