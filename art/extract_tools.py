"""Cuts the tool pictures in art/sheets/ into one image per size for the
sidebar (Splat/Assets.xcassets/Tools), smallest first, each cropped to the
tool and with its faint left-edge halo removed, and writes beside each a
grey mask of the part that takes the current colour (the pencil's lead,
the brushes' bristles), strongest at the tip.

    python3 art/extract_tools.py
"""
import json, os, sys
import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
# Points on screen per pixel of the sheet, per tool: the sizes keep their
# proportions to each other. Saved at 3 pixels a point (the @3x image).
SCALE = {"pencil": 0.2, "ink": 0.26, "oil": 0.2, "sponge": 0.17, "cut": 0.23, "ruler": 0.1,
         # The guides' stencils (shown whole, about 44 points tall) and the
         # stamp (its rubber is the tip; the handle's knob runs off the edge).
         "circle": 0.104, "square": 0.092, "stamp": 0.125}
# Pictures with one size and no tip colour, shown as they are.
SINGLE = ("cut", "ruler", "circle", "square", "stamp")
# Every picture but the sponge is at least this long (points), its far end
# made straight and long enough that the screen's edge always cuts through
# the body, never shows its rounded end, even drawn smaller (see
# ToolArt.minScale).
MIN_LENGTH = 180
PX_PER_PT = 3
SHEETS = os.path.join(HERE, "sheets")
OUT = os.path.join(HERE, "..", "Splat", "Assets.xcassets", "Tools")

def runs(flags):
    """[start, end) runs of True."""
    out, start = [], None
    for i, f in enumerate(flags):
        if f and start is None: start = i
        if not f and start is not None: out.append((start, i)); start = None
    if start is not None: out.append((start, len(flags)))
    return out

def pieces(path):
    a = np.array(Image.open(path).convert("RGBA")).astype(np.float32)
    solid = a[..., 3] > 128
    out = []
    for y0, y1 in runs(solid.any(axis=1)):
        if y1 - y0 < 8: continue
        band = a[y0:y1].copy()
        cols = runs(solid[y0:y1].any(axis=0))
        x0, x1 = max(cols, key=lambda r: r[1] - r[0])   # the tool, not a halo
        band[:, :x0, 3] = 0
        band[:, x1:, 3] = 0
        rows = runs((band[..., 3] > 128).any(axis=1))
        r0, r1 = max(rows, key=lambda r: r[1] - r[0])
        p = band[max(r0 - 2, 0):r1 + 2, max(x0 - 2, 0):x1 + 2]
        # Nearly opaque (253) in the sheets: opaque.
        al = p[..., 3]
        al[al > 240] = 255
        out.append(p)
    out.sort(key=lambda p: p.shape[0])                  # smallest first
    return out

def luma(p):
    return (0.2126 * p[..., 0] + 0.7152 * p[..., 1] + 0.0722 * p[..., 2]) / 255

def lead_mask(p):
    """The pencil's lead: its saturated blue."""
    r, g, b = p[..., 0], p[..., 1], p[..., 2]
    mx = np.maximum(np.maximum(r, g), b); mn = np.minimum(np.minimum(r, g), b)
    sat = (mx - mn) / np.maximum(mx, 1)
    blue = (b > r + 25) & (b > g)
    m = np.clip((sat - 0.25) / 0.2, 0, 1) * blue * (p[..., 3] / 255)
    return m

def bristle_mask(p):
    """The bristles: right of the ferrule (the last grey metal before the
    tip), fading in from the ferrule so the paint sits toward the tip."""
    L = luma(p)
    solid = p[..., 3] > 200
    h, w = L.shape
    cols = []
    for x in range(w):
        v = L[:, x][solid[:, x]]
        cols.append(np.median(v) if len(v) > 2 else np.nan)
    cols = np.array(cols)
    right = np.max(np.where(~np.isnan(cols))[0])
    # From the tip leftwards: the bristles are pale (median 0.66 to 0.87);
    # the ferrule is the first run of grey metal (about 0.5) a few columns
    # long.
    dark = np.nan_to_num(cols, nan=1.0) < 0.6
    run = max(3, w // 60)
    x = right
    while x > run and not dark[x - run + 1:x + 1].all(): x -= 1
    ferrule = x
    span = max(right - ferrule, 1)
    xs = np.arange(w)
    ramp = np.clip((xs - ferrule - 0.12 * span) / (0.45 * span), 0, 1)
    return np.broadcast_to(ramp, L.shape) * (p[..., 3] / 255), ferrule

def heights(p):
    """Opaque height of each column, in sheet pixels."""
    return (p[..., 3] > 128).sum(axis=0).astype(np.float32)

def lengthen(p, mask, kind, need):
    """Gives the picture a straight far (left) end, so the screen's edge
    always cuts through the body and never shows a rounded end. The handle
    (or the pencil's body, the knife's grip) is cut a third of the way
    along and continues from there, repeated, until the picture is `need`
    sheet pixels long. The sponge is cut where its far end is thickest and
    not lengthened (ToolArt.pick keeps it long enough to reach the edge)."""
    h, w = p.shape[:2]
    if kind in ("ruler", "circle", "square", "stamp"):
        # Long enough as they are (a ruler's column repeated would repeat
        # a tick; a stencil or the stamp is shown whole).
        return p, None
    hs = heights(p)
    if kind == "sponge":
        a = int(np.argmax(hs[: int(0.4 * w)]))
        ext = p[:, a:]
        mext = None
    else:
        a = int(0.3 * w) if kind != "cut" else int(0.15 * w)
        n = max(need - (w - a), 0)
        col = p[:, a:a + 1]
        ext = np.concatenate([np.repeat(col, n, axis=1), p[:, a:]], axis=1)
        mext = None if mask is None else np.concatenate([np.zeros((h, n), np.float32), mask[:, a:]], axis=1)
    return ext, (mext if kind != "sponge" else None)

def tip_width(p, mask, kind, ferrule):
    """How wide the tool's mark would be, in sheet pixels: the oil brush's
    tip, the pencil's lead a little in from its point, the ink brush's
    bristles and the sponge at their widest."""
    hs = heights(p)
    right = int(np.max(np.where(hs > 0)[0]))
    if kind == "oil":
        span = right - ferrule
        x = int(right - 0.06 * span)
        return float(hs[x])
    if kind == "ink":
        return float(hs[ferrule:right + 1].max())
    if kind == "pencil":
        lead = (mask > 0.5).sum(axis=0)
        cols = np.where(lead > 0)[0]
        start = int(cols.min())
        x = int(right - 0.3 * (right - start))
        return float(lead[x])
    return float(hs.max())

def resized(img, f):
    w, h = img.size
    return img.resize((max(1, round(w * f)), max(1, round(h * f))), Image.LANCZOS)

def write(name, img):
    d = os.path.join(OUT, name + ".imageset")
    os.makedirs(d, exist_ok=True)
    img.save(os.path.join(d, name + ".png"), optimize=True)
    images = [{"idiom": "universal", "filename": name + ".png", "scale": "3x"}]
    json.dump({"images": images, "info": {"author": "xcode", "version": 1}},
              open(os.path.join(d, "Contents.json"), "w"), indent=2)

def save(name, p, f, mask=None):
    # Premultiply before resampling, so the edges don't pick up the
    # transparent pixels' colour.
    a = p[..., 3:4] / 255
    pre = Image.fromarray(np.clip(np.dstack([p[..., :3] * a, p[..., 3:]]), 0, 255).astype(np.uint8), "RGBA")
    small = np.array(resized(pre, f)).astype(np.float32)
    sa = small[..., 3:4] / 255
    small[..., :3] = np.where(sa > 0, small[..., :3] / np.maximum(sa, 1e-6), 0)
    write(name, Image.fromarray(np.clip(small, 0, 255).astype(np.uint8), "RGBA"))
    if mask is not None:
        write(name + "-tip", resized(Image.fromarray((np.clip(mask, 0, 1) * 255).astype(np.uint8), "L"), f))

def main(only=None):
    """Every picture, or only the kinds named (python3 art/extract_tools.py
    circle square stamp); the tip widths are written only for all."""
    os.makedirs(OUT, exist_ok=True)
    json.dump({"info": {"author": "xcode", "version": 1}, "properties": {"provides-namespace": False}},
              open(os.path.join(OUT, "Contents.json"), "w"), indent=2)
    summary, tips = {}, {}
    for kind, sheet, tip in [("pencil", "pencil-sizes.png", "lead"), ("ink", "ink-sizes.png", "bristles"),
                             ("oil", "oil-sizes.png", "bristles"), ("sponge", "sponge-sizes.png", None),
                             ("cut", "cut-tool.png", None), ("ruler", "ruler-tool.png", None),
                             ("circle", "circle-stencil.png", None), ("square", "square-stencil.png", None),
                             ("stamp", "stamp-tool.png", None)]:
        if only and kind not in only: continue
        ps = pieces(os.path.join(SHEETS, sheet))
        sizes = []
        for i, p in enumerate(ps):
            name = f"tool-{kind}-{i}" if kind not in SINGLE else f"tool-{kind}"
            mask, ferrule = None, 0
            if tip == "lead": mask = lead_mask(p)
            elif tip == "bristles": mask, ferrule = bristle_mask(p)
            tw = tip_width(p, mask, kind, ferrule) * SCALE[kind]
            p, mask = lengthen(p, mask, kind, int(MIN_LENGTH / SCALE[kind]))
            f = SCALE[kind] * PX_PER_PT
            save(name, p, f, mask)
            sizes.append([round(p.shape[1] * SCALE[kind]), round(p.shape[0] * SCALE[kind])])
            tips.setdefault(kind, []).append(round(tw, 2))
        summary[kind] = sizes
        print(kind, len(ps), "sizes in points:", sizes)
    print("tip widths (points):", tips)
    if not only: generate(tips)
    return summary

def generate(tips):
    """Writes the tip widths into ToolSidebar.swift, between its markers."""
    path = os.path.join(HERE, "..", "Splat", "App", "ToolSidebar.swift")
    src = open(path).read()
    begin, end = "    // BEGIN GENERATED by art/extract_tools.py", "    // END GENERATED"
    i, j = src.index(begin), src.index(end)
    body = "\n".join(f"        .{k}: [{', '.join(str(t) for t in tips[k])}]," for k in ("pencil", "ink", "oil", "sponge"))
    block = (begin + "\n    /// How wide each size picture's mark is, in points: the width its tip\n"
             "    /// stands for (see tip_width in the script).\n"
             "    static let tips: [ToolKind: [CGFloat]] = [\n" + body + "\n    ]\n")
    open(path, "w").write(src[:i] + block + src[j:])

if __name__ == "__main__":
    main(set(sys.argv[1:]) or None)
