#!/usr/bin/env python3
"""Cuts the mixing tray picture (art/mixing-tray.png) to the tray itself.

Drops the faint flecks around it (alpha under 40) and the empty margins,
and writes Splat/Assets.xcassets/MixingTray.imageset. The app narrows or
widens the tray to the room in the top bar by stretching the middle
between the two rounded ends (`TrayArt` in CanvasViewController.swift);
the ends' width, as a fraction of the tray's height, is printed here and
kept there as `capFraction`.
"""
import json, os
import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "mixing-tray.png")
OUT = os.path.join(HERE, "..", "Splat", "Assets.xcassets", "MixingTray.imageset")

im = np.array(Image.open(SRC).convert("RGBA"))
a = im[..., 3]
im[a < 40] = 0
ys, xs = np.where(im[..., 3] >= 40)
pad = 2
y0, y1 = max(ys.min() - pad, 0), min(ys.max() + pad + 1, im.shape[0])
x0, x1 = max(xs.min() - pad, 0), min(xs.max() + pad + 1, im.shape[1])
tray = im[y0:y1, x0:x1]
h, w = tray.shape[:2]
# The rounded end: the columns that are not yet full height at the rim.
full = (tray[..., 3] > 200).sum(0)
inner = np.where(full >= full.max() - 4)[0]
cap = max(inner.min(), w - 1 - inner.max())
os.makedirs(OUT, exist_ok=True)
Image.fromarray(tray).save(os.path.join(OUT, "mixing-tray.png"), optimize=True)
with open(os.path.join(OUT, "Contents.json"), "w") as f:
    json.dump({"images": [{"idiom": "universal", "filename": "mixing-tray.png", "scale": "1x"}],
               "info": {"author": "xcode", "version": 1}}, f, indent=2)
print(f"tray {w}x{h}, aspect {w / h:.3f}, end {cap}px = {cap / h:.3f} of the height")
