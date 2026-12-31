#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""pocket_art.py [--preview DIR] -- draw the Pocket's two pictures.

    art/icon.bin   36x36    author icon: colour bars
    art/pc98.bin   521x165  platform picture: a desktop after the PC-9801RX

Both are original drawings made here, no logo and no photograph. Format
(Analogue's "Graphics Asset Formats"): 16 bits a pixel, brightness in the
upper 8 -- the first byte of the two -- stored rotated 90 degrees
counter-clockwise.
The Pocket shows the platform picture inverted, 0 as its white page, so that
one is stored as a negative; the icon it colours by context.
Needs Pillow; the .bin files are committed, so a build does not.
"""
import os, sys
from PIL import Image, ImageChops, ImageDraw


def icon():
    """Colour bars as their brightness: seven bars, the reversed strip under
    them, then white / black blocks -- the television test card's layout."""
    im = Image.new('L', (36, 36))
    d = ImageDraw.Draw(im)
    bars = [255, 222, 188, 154, 120, 88, 56]
    for n, v in enumerate(bars):
        d.rectangle((n * 5, 3, n * 5 + 4, 23), fill=v)
        d.rectangle((n * 5, 25, n * 5 + 4, 27), fill=bars[6 - n])
    d.rectangle((0, 29, 8, 33), fill=88)
    d.rectangle((9, 29, 18, 33), fill=255)
    d.rectangle((19, 29, 34, 33), fill=56)
    return im


def machine():
    """The 5-inch desktop of the late 80s: the swoop of louvres under the name
    plate, two lever drives on the right, the row of switches along the foot."""
    S = 6
    W, H = 521, 165
    im = Image.new('L', (W * S, H * S), 255)
    d = ImageDraw.Draw(im)

    def box(x0, y0, x1, y1, f, r=0):
        d.rounded_rectangle([round(x0 * S), round(y0 * S), round(x1 * S) - 1, round(y1 * S) - 1],
                            round(r * S), fill=f)

    def poly(p, f):
        d.polygon([(round(x * S), round(y * S)) for x, y in p], fill=f)

    L, R = 118, 403                                      # body
    box(L - 1, 2, R + 1, 89, 96, 2.6)                    # outline: the page is white
    box(L + 1, 87, R - 1, 112, 96, 2)
    box(L, 3, R, 88, 226, 2)
    box(L + 1, 3, R - 1, 5, 250, 1)                      # light along the top edge
    # louvres: full width at the foot, climbing to the left above the swoop
    def swoop(x):
        t = min(max((x - (L + 82)) / 78, 0), 1)
        return 47 + 29 * (t * t * (3 - 2 * t))
    for k in range(9):
        y = 47 + k * 4.5
        x1 = R - 1
        if y < 76:
            x1 = next(x for x in range(L, R) if swoop(x) > y)
        box(L + 1, y, x1, y + 2.2, 52)
    edge = [(x, swoop(x) - 0.5) for x in range(L, L + 162)]
    for (xa, ya), (xb, yb) in zip(edge, edge[1:]):
        poly([(xa, ya - 0.8), (xb, yb - 0.8), (xb, yb + 0.4), (xa, ya + 0.4)], 120)
    # name plate: strokes, not lettering
    for x, y, w, h, v in ((9, 11, 11, 3, 120), (9, 16, 34, 6, 95), (46, 16, 20, 8, 140),
                          (9, 25, 26, 1.4, 165), (9, 28, 20, 1.4, 165)):
        box(L + x, y, L + x + w, y + h, v)
    box(L + 14, 43, L + 19, 44.8, 60)
    box(L + 29, 43, L + 34, 44.8, 60)
    # two drives
    box(L + 209, 5, L + 210, 75, 175)
    for n, y in enumerate((5, 39)):
        box(L + 210, y + 1, L + 272, y + 20, 212, 1)
        box(L + 167, y + 21, L + 272, y + 25, 18)
        box(L + 167, y + 25, L + 272, y + 26, 250)
        box(L + 184, y + 11, L + 189, y + 13, 255 if n == 0 else 85)
        box(L + 239, y + 9, L + 251, y + 21.5, 150, 5)   # lever and its shadow
        box(L + 238, y + 8, L + 250, y + 20, 246, 5)
        box(L + 238, y + 8.5, L + 262, y + 14.5, 250, 3)
        box(L + 242, y + 14.5, L + 262, y + 15.5, 140)
    # foot: sockets, reset, clock switch, the flap over the DIP switches, power
    box(L + 2, 88, R - 2, 111, 214, 1.5)
    box(L, 87.4, R, 88.8, 110)
    box(L + 32, 93, L + 43, 104, 40, 5.5)
    box(L + 35, 96, L + 40, 101, 95, 2.5)
    box(L + 51, 92, L + 75, 106, 150, 1); box(L + 52, 93, L + 74, 105, 232, 1)
    box(L + 93, 95, L + 107, 103, 80, 1); box(L + 94.5, 96.5, L + 105.5, 101.5, 240)
    box(L + 112, 95, L + 120, 103, 80, 1); box(L + 113.5, 96.5, L + 117, 101.5, 240)
    box(L + 128, 91, L + 226, 107, 140, 1); box(L + 129, 92, L + 225, 106, 224, 1)
    box(L + 172, 92, L + 182, 93.6, 130)
    box(L + 262, 92, L + 278, 107, 120, 2); box(L + 263, 93, L + 277, 106, 244, 2)
    box(L + 8, 111, L + 26, 113, 60); box(R - 26, 111, R - 8, 113, 60)

    # keyboard, seen slightly from above
    cx, y0, y1, half, flare = 260, 119, 158, 143, 15
    poly([(cx - half - 1, y0 - 1), (cx + half + 1, y0 - 1), (cx + half + flare + 1.2, y1),
          (cx + half + flare, 164), (cx - half - flare, 164), (cx - half - flare - 1.2, y1)], 96)
    poly([(cx - half, y0), (cx + half, y0), (cx + half + flare, y1), (cx - half - flare, y1)], 228)
    poly([(cx - half - flare, y1), (cx + half + flare, y1), (cx + half + flare - 1, 163),
          (cx - half - flare + 1, 163)], 140)
    pitch = 5.7
    for r in range(6):
        y = y0 + 3 + r * pitch + (0.8 if r else 0)
        s = 1 + (y - y0) / (y1 - y0) * flare / half

        def key(a, b, f):
            q = [(cx + a * s, y), (cx + b * s, y), (cx + b * s, y + 4.4), (cx + a * s, y + 4.4)]
            poly(q, 78)
            poly([(q[0][0] + .7, y + .2), (q[1][0] - .7, y + .2), (q[2][0] - .7, y + 3.4),
                  (q[3][0] + .7, y + 3.4)], f)
        grey, cream = 150, 206
        if r == 0:
            key(-134, -124, grey); key(-122, -112, grey)
            for k in range(10):
                a = -104 + k * 14.2 + (5 if k > 4 else 0)
                key(a, a + 13, grey)
            for k in range(5):
                key(56 + k * 14.4 + 0.5, 69 + k * 14.4, grey)
            continue
        off = (0, 0, 4, 7, 11, 0)[r]
        if r == 5:
            key(-120, -109, grey); key(-107, -96, grey); key(-94, -82, grey)
            key(-80, 0, cream); key(2, 14, grey)
        else:
            key(-134, -124 + off, grey)
            x = -122 + off
            while x < 24:
                key(x, x + 10, cream); x += 11.4
            key(x, 47, grey)
        for k in range(3):                               # cursor block
            if r in (1, 3) or (r == 2 and k != 1) or (r == 4 and k == 1):
                key(53 + k * 10.6, 62.4 + k * 10.6, grey)
        for k in range(4):                               # ten-key
            key(90 + k * 11.2, 100 + k * 11.2, cream if k < 3 else grey)
    return im.resize((W, H), Image.LANCZOS)


def pack(im):
    r = im.rotate(90, expand=True)         # Pillow turns counter-clockwise
    return b''.join(bytes((v, 0)) for v in r.tobytes())


def main():
    os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
    prev = sys.argv[2] if sys.argv[1:2] == ['--preview'] else None
    for name, im in (('icon', icon()), ('pc98', machine())):
        if prev:
            im.save(os.path.join(prev, name + '.png'))
        else:
            open(f'art/{name}.bin', 'wb').write(
                pack(ImageChops.invert(im) if name == 'pc98' else im))


if __name__ == '__main__':
    main()
