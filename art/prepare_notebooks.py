#!/usr/bin/env python3
"""Cuts the three notebook pictures (art/sheets/notebook-*.png) for the desk.

Each picture is a closed notebook seen from above: spine on the left, an
elastic band near the right edge that sticks out above and below the
cover, rounded right corners, a cream page edge along the bottom and a
ribbon hanging from the bottom left. The app stretches a picture to the
shape of a notebook's folded page by nine-slicing it: the corners (which
hold the spine, the ribbon, the band and the rounded corners) keep their
proportions and only the plain leather in between stretches
(`NotebookCover` in DocumentBrowser.swift).

This script crops each picture, measures where those parts are, writes

  Splat/Assets.xcassets/Notebook/notebook-<shape>.imageset       the cover
  Splat/Assets.xcassets/Notebook/notebook-<shape>-band.imageset  the band alone

and rewrites the generated block of measurements in DocumentBrowser.swift.
The band is drawn again on top of a decorated cover, so paint goes under it.
"""
import json, os, re
import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..")
ASSETS = os.path.join(ROOT, "Splat", "Assets.xcassets", "Notebook")
SWIFT = os.path.join(ROOT, "Splat", "App", "DocumentBrowser.swift")
SHAPES = ["square", "landscape", "portrait"]


def imageset(name, pixels):
    d = os.path.join(ASSETS, name + ".imageset")
    os.makedirs(d, exist_ok=True)
    Image.fromarray(pixels).save(os.path.join(d, name + ".png"), optimize=True)
    with open(os.path.join(d, "Contents.json"), "w") as f:
        json.dump({"images": [{"idiom": "universal", "filename": name + ".png", "scale": "1x"}],
                   "info": {"author": "xcode", "version": 1}}, f, indent=2)


def measure(name):
    im = np.array(Image.open(os.path.join(HERE, "sheets", f"notebook-{name}.png")).convert("RGBA"))
    im[im[..., 3] < 24] = 0
    ys, xs = np.where(im[..., 3] >= 128)
    pad = 2
    y0, y1 = max(ys.min() - pad, 0), min(ys.max() + pad + 1, im.shape[0])
    x0, x1 = max(xs.min() - pad, 0), min(xs.max() + pad + 1, im.shape[1])
    im = im[y0:y1, x0:x1].copy()
    h, w = im.shape[:2]
    solid = im[..., 3] >= 128
    cols = np.where(solid.any(0))[0]
    left, right = int(cols.min()), int(cols.max()) + 1
    top_of = np.array([np.argmax(solid[:, x]) if solid[:, x].any() else h for x in range(w)])
    bot_of = np.array([h - np.argmax(solid[::-1, x]) if solid[:, x].any() else 0 for x in range(w)])
    middle = np.arange(left + (right - left) // 4, left + 3 * (right - left) // 4)
    cover_top = int(np.median(top_of[middle]))
    cover_bottom = int(np.median(bot_of[middle]))
    cx = (left + right) // 2

    # The band: columns on the right half that rise above the cover.
    band_cols = [x for x in range(cx, right) if top_of[x] < cover_top - 3]
    band_left, band_right = min(band_cols), max(band_cols) + 1
    # The ribbon: columns on the left half that hang below the cover.
    ribbon_cols = [x for x in range(left, cx) if bot_of[x] > cover_bottom + 8]
    ribbon_right = max(ribbon_cols) + 1

    # The rounded corner: how far in from the right edge the top is level.
    level = [x for x in range(cx, right) if top_of[x] <= cover_top + 1 and not (band_left <= x < band_right)]
    radius = right - max(level)

    # The page edge: the cream rows above the bottom of the cover, read
    # down a column between the ribbon and the band.
    rgb = im[..., :3].astype(int).sum(2) // 3
    probe = (ribbon_right + band_left) // 2
    cream = [y for y in range(cover_bottom - 80, cover_bottom) if rgb[y, probe] > 110]
    page_top = min(cream)

    # The spine: the hinge is the last bright ridge in the first 70 columns.
    rows = slice(cover_top + (cover_bottom - cover_top) // 4, cover_top + 3 * (cover_bottom - cover_top) // 4)
    luma = im[rows, :, :3].astype(float).mean(axis=(0, 2))
    plateau = float(np.median(luma[left + 80:left + 200]))
    ridges = [x for x in range(left + 4, left + 70) if luma[x] > plateau + 12 and luma[x] >= luma[x - 1] and luma[x] >= luma[x + 1]]
    face_left = (max(ridges) if ridges else left + 40) + 6

    # A cream page edge down the right side, where the picture shows one:
    # paint stops short of it.
    edge = [x for x in range(right - 40, right) if np.median(rgb[rows, x]) > 90]
    face_right = (min(edge) - 2) if edge else right

    # Nine-slice caps: everything that must not stretch sits inside them.
    cap_left = max(face_left, ribbon_right) + 12
    cap_right = w - (band_left - 14)
    cap_top = cover_top + radius + 10
    cap_bottom = h - (min(page_top, cover_bottom - radius) - 10)

    imageset(f"notebook-{name}", im)
    band = im.copy()
    keep = np.zeros(w, bool)
    keep[band_left - 1:band_right + 1] = True
    band[:, ~keep] = 0
    imageset(f"notebook-{name}-band", band)

    return dict(name=name, w=w, h=h, body=(left, cover_top, right, cover_bottom),
                face=(face_left, cover_top, face_right, page_top), radius=radius,
                caps=(cap_left, cap_top, cap_right, cap_bottom), band=(band_left, band_right))


def swift(ms):
    lines = ["    // BEGIN GENERATED notebook art (art/prepare_notebooks.py)",
             "    static let art: [NotebookArt] = ["]
    for m in ms:
        b, f, c = m["body"], m["face"], m["caps"]
        lines.append(
            f'        NotebookArt(name: "notebook-{m["name"]}", size: CGSize(width: {m["w"]}, height: {m["h"]}),\n'
            f'                    body: CGRect(x: {b[0]}, y: {b[1]}, width: {b[2] - b[0]}, height: {b[3] - b[1]}),\n'
            f'                    face: CGRect(x: {f[0]}, y: {f[1]}, width: {f[2] - f[0]}, height: {f[3] - f[1]}),\n'
            f'                    cornerRadius: {m["radius"]},\n'
            f'                    caps: UIEdgeInsets(top: {c[1]}, left: {c[0]}, bottom: {c[3]}, right: {c[2]})),')
    lines += ["    ]", "    // END GENERATED notebook art"]
    return "\n".join(lines)


ms = [measure(n) for n in SHAPES]
for m in ms:
    b = m["body"]
    print(f'{m["name"]:9} {m["w"]}x{m["h"]} body {b[2]-b[0]}x{b[3]-b[1]} (aspect {(b[2]-b[0])/(b[3]-b[1]):.3f}) '
          f'face {m["face"]} r {m["radius"]} caps {m["caps"]} band {m["band"]}')
src = open(SWIFT).read()
pat = re.compile(r"    // BEGIN GENERATED notebook art.*?// END GENERATED notebook art", re.S)
if pat.search(src):
    open(SWIFT, "w").write(pat.sub(lambda _: swift(ms), src))
else:
    print("No generated block in DocumentBrowser.swift; add one inside `enum NotebookCover`:")
    print(swift(ms))
