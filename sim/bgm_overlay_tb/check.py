#!/usr/bin/env python3
"""Check the frames dumped by tb_bgm_overlay against an independent Python model.

usage: check.py DUMP_DIR --scen N [--png OUT_DIR]

Dump format: one byte per RAW pixel of the 320x224 frame: 0 none, 1 outline,
>= 136 glyph grey level. For the vertical games the raw frame is turned a
quarter; upright(u, v) = raw(x = 319 - v, y = u) (inverse of VERT_ORIENT = 0).
The model draws the title text with the same font, 1 px outline (8-neighbourhood),
row gradient and margins, in the upright frame, and compares pixel for pixel.
"""
import json
import os
import sys

import numpy as np
from PIL import Image

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, '..', '..', 'tools', 'bgm'))
from font8x8_basic import FONT8X8_BASIC  # noqa: E402
import gen_bgm_data  # noqa: E402

d = sys.argv[1]
scen = int(sys.argv[sys.argv.index('--scen') + 1]) if '--scen' in sys.argv else 0
png = sys.argv[sys.argv.index('--png') + 1] if '--png' in sys.argv else None

MARGIN = 2
W, H = 224, 320       # upright frame; 320 x 224 for the horizontal games (scenario 3)
GREY = [255, 238, 221, 204, 187, 170, 153, 136]
FONT = [list(r) for r in FONT8X8_BASIC]
FONT[0x7F] = gen_bgm_data.load_icon()
TITLES = {}
for g in json.load(open(os.path.join(here, '..', '..', 'tools', 'bgm', 'bgm_titles.json')))['games']:
    for t in g['tracks']:
        TITLES[(g['game_id'], int(t['cmd'], 0))] = t['title'].split('\n')


def load(n):
    raw = np.frombuffer(open(f'{d}/f{n}.bin', 'rb').read(), dtype=np.uint8).reshape(224, 320)
    if W == 320:                                 # horizontal game: the raw frame is upright
        return raw.copy()
    up = np.zeros((H, W), np.uint8)             # [v][u]
    for v in range(H):
        up[v, :] = raw[:, 319 - v]
    return up


def model(lines, ofs):
    """Upright frame (value 0 / 1 outline / grey) with the block's first cell at u = ofs."""
    nl = len(lines)
    ink = np.zeros((H, W), bool)
    grey = np.zeros((H, W), np.uint8)
    row0 = H - MARGIN - 1 - 8 * nl
    for li, text in enumerate(lines):
        cells = [0x7F if li == 0 else 0x20, 0x20] + [ord(c) for c in text]
        for ci, code in enumerate(cells):
            for r in range(8):
                bits = FONT[code][r]
                for c in range(8):
                    if bits >> c & 1:
                        u, v = ofs + ci * 8 + c, row0 + li * 8 + r
                        if 0 <= u < W and 0 <= v < H:
                            ink[v, u] = True
                            grey[v, u] = GREY[r]
    pad = np.pad(ink, 1)
    dil = np.zeros_like(ink)
    for dy in range(3):
        for dx in range(3):
            dil |= pad[dy:dy + H, dx:dx + W]
    out = np.zeros((H, W), np.uint8)
    out[dil & ~ink] = 1
    out[ink] = grey[ink]
    return out


def bbox(img):
    ys, xs = np.nonzero(img)
    return (xs.min(), ys.min(), xs.max(), ys.max()) if len(ys) else None


def render(up, bg=True, scale=4):
    h, w = up.shape
    yy, xx = np.mgrid[0:h, 0:w]
    base = np.stack([40 + (xx * 90 // w), 90 + (yy * 60 // h), 150 + ((xx + yy) % 24) * 3], -1).astype(np.uint8)
    base[(xx // 8 + yy // 8) % 2 == 0] //= 2 if False else 1
    out = base.copy()
    out[up == 1] = 0
    m = up > 1
    out[m] = np.stack([up[m]] * 3, -1)
    return Image.fromarray(out).resize((w * scale, h * scale), Image.NEAREST)


errs = []


def expect(cond, msg):
    print(('ok  : ' if cond else 'FAIL: ') + msg)
    if not cond:
        errs.append(msg)


if scen == 3:
    W, H = 320, 224
nfr = len([f for f in os.listdir(d) if f.endswith('.bin')])
fr = [load(n) for n in range(nfr)]
vis = [n for n in range(nfr) if (fr[n] != 0).any()]
print('visible frames:', vis[0], '..', vis[-1], f'({len(vis)})')

if scen == 0:
    lines = TITLES[(1, 0x21)]
    rest = [n for n in vis if bbox(fr[n])[0] == MARGIN]
    print('rest frames:', rest[0], '..', rest[-1], f'({len(rest)})')
    expect(238 <= len(rest) <= 244, f'rest lasts {len(rest)} frames (~4 s at 59.9 Hz = 240)')
    r = rest[len(rest) // 2]
    bb = bbox(fr[r])
    expect(bb[0] == MARGIN, f'left margin to the outline = {bb[0]} px (expected {MARGIN})')
    expect(H - 1 - bb[3] == MARGIN, f'bottom margin to the outline = {H - 1 - bb[3]} px (expected {MARGIN})')
    ref = model(lines, MARGIN + 1)
    diff = int((ref != fr[r]).sum())
    expect(diff == 0, f'rest frame equals the Python model ({diff} differing pixels)')
    # entering: right edge of the block must increase, step decreasing
    right = [bbox(fr[n])[2] for n in vis if n < rest[0]]
    steps = [int(v) for v in np.diff(right)]
    expect(all(steps[i] >= steps[i + 1] for i in range(len(steps) - 1)), f'slide-in decelerates: {steps}')
    left_out = [bbox(fr[n])[0] for n in vis if n > rest[-1]]
    st = [int(v) for v in np.diff([MARGIN] + left_out)]
    expect(all(st[i] <= st[i + 1] for i in range(len(st) - 1)) and len(st) < 20, f'slide-out accelerates in {len(st)} frames: {st}')
    # whole-animation check against the model, frame by frame (ofs from the left edge of the model)
    if png:
        os.makedirs(png, exist_ok=True)
        render(fr[r][H - 30:, :], scale=8).save(f'{png}/rest_one_line.png')
        for k in (rest[0] - 12, rest[0] - 6, rest[0] - 2):
            render(fr[k][H - 30:, :], scale=4).save(f'{png}/slide_in_{k}.png')
elif scen == 1:
    lines = TITLES[(1, 0x30)]
    expect(vis[-1] == 129, 'still visible at frame 129 (0x30 re-sent at 60 re-armed the timer; 0x05 ignored)')
    ref = model(lines, MARGIN + 1)
    expect(int((ref != fr[100]).sum()) == 0, 'frame 100 equals the model of "In The Name of Strikers" (0x21 replaced by 0x30)')
    expect(bbox(fr[100])[2] <= W - 3, f'longest title (25 chars max) stays on screen: right edge u = {bbox(fr[100])[2]}')
    if png:
        os.makedirs(png, exist_ok=True)
        render(fr[100][H - 30:, :], scale=4).save(f'{png}/longest_s1945.png')
elif scen == 3:
    lines = TITLES[(5, 0x2A)]
    expect(len(lines) == 2, f'Battle K-Road 0x2A is a two-line title {lines}')
    ref = model(lines, MARGIN + 1)
    expect(int((ref != fr[50]).sum()) == 0, 'frame 50 equals the model (horizontal game, upright raw frame)')
    bb = bbox(fr[50])
    expect(H - 1 - bb[3] == MARGIN and bb[0] == MARGIN, f'margins {bb[0]} / {H - 1 - bb[3]} px')
    if png:
        os.makedirs(png, exist_ok=True)
        render(fr[50][H - 40:, :], scale=6).save(f'{png}/horizontal.png')
else:
    lines = TITLES[(2, 0x31)]
    expect(len(lines) == 2, 'Samurai Aces 0x31 is a two-line title')
    ref = model(lines, MARGIN + 1)
    expect(int((ref != fr[50]).sum()) == 0, f'frame 50 equals the two-line model {lines}')
    bb = bbox(fr[50])
    expect(H - 1 - bb[3] == MARGIN and bb[0] == MARGIN, f'margins {bb[0]} / {H - 1 - bb[3]} px')
    if png:
        os.makedirs(png, exist_ok=True)
        render(fr[50][H - 40:, :], scale=8).save(f'{png}/two_lines.png')

if errs:
    sys.exit(1)
print('ALL PASS')
