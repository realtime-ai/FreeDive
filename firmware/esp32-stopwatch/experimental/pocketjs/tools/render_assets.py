#!/usr/bin/env python3
"""Render app/images (titles in Noto Sans SC Bold, state icons). Needs Pillow.

Usage: render_assets.py <NotoSansSC-Bold.otf>
"""
import sys
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

OUT = Path(__file__).resolve().parents[1] / 'app' / 'images'
S = 8  # supersampling
W = (255, 255, 255, 255)

TITLES = {'wait': '等待配对', 'ready': '准备就绪', 'run': '正在执行', 'alert': '需要确认', 'stop': '已急停'}


def title(name, text, font_path):
    font = ImageFont.truetype(font_path, 40)
    img = Image.new('RGBA', (256, 64), (255, 255, 255, 0))
    ImageDraw.Draw(img).text((128, 32), text, font=font, fill=W, anchor='mm')
    img.save(OUT / f'title_{name}.png', optimize=True)


def icon(name, draw):
    mask = Image.new('L', (64 * S, 64 * S), 0)
    draw(ImageDraw.Draw(mask))
    img = Image.new('RGBA', (64, 64), (255, 255, 255, 0))
    img.putalpha(mask.resize((64, 64), Image.LANCZOS))
    img.save(OUT / f'icon_{name}.png', optimize=True)


def line(d, pts, width=6):
    pts = [(x * S, y * S) for x, y in pts]
    d.line(pts, fill=255, width=width * S, joint='curve')
    r = width * S / 2
    for x, y in (pts[0], pts[-1]):
        d.ellipse((x - r, y - r, x + r, y + r), fill=255)


def poly(d, pts, fill=255):
    d.polygon([(x * S, y * S) for x, y in pts], fill=fill)


def alert(d):
    line(d, [(32, 14), (32, 36)], 7)
    d.ellipse((28 * S, 45 * S, 36 * S, 53 * S), fill=255)


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for name, text in TITLES.items():
        title(name, text, sys.argv[1])
    icon('wait', lambda d: line(d, [(19, 21), (44, 43), (32, 54), (32, 10), (44, 21), (19, 43)], 5))
    icon('ready', lambda d: line(d, [(16, 33), (28, 45), (49, 21)], 7))
    icon('run', lambda d: poly(d, [(23, 14), (23, 50), (51, 32)]))
    icon('alert', alert)
    icon('stop', lambda d: d.rounded_rectangle((18 * S, 18 * S, 46 * S, 46 * S), 5 * S, fill=255))


if __name__ == '__main__':
    main()
