"""Compose the README images in docs/harness/ from harness renders in
build/out (run the scenarios first; see README, Verification harness)."""
import os
import sys
from PIL import Image, ImageDraw

out = sys.argv[1] if len(sys.argv) > 1 else 'build/out'
docs = sys.argv[2] if len(sys.argv) > 2 else '../docs/harness'
grey = (40, 40, 44)
ink = (230, 230, 230)

# Ink after lift (flow)
cols = [Image.open(f'{out}/flow_{i}.png') for i in range(4)]
w, h = cols[0].size; s = 3; pad = 24
sheet = Image.new('RGB', (w * s * 4 + 3 * 6, h * s + pad), grey); d = ImageDraw.Draw(sheet)
for i, (im, label) in enumerate(zip(cols, ['at lift', '0.25 s', '1 s', 'dry'])):
    x = i * (w * s + 6); sheet.paste(im.resize((w * s, h * s), Image.NEAREST), (x, pad)); d.text((x + 6, 6), label, fill=ink)
sheet.save(f'{docs}/ink-flow-after-lift.png')

# Swatches: pencil ramp and dried ink dilutions on three papers
rows = ['pencil', '0', '0.5', '1']
labels = ['Pencil 4B', 'Ink, water 0%', 'Ink, water 50%', 'Ink, water 100%']
papers = ['Bristol', 'Graph paper', 'Cold-press']
ims = [[Image.open(f'{out}/sw_{r}_s{p}_{0 if r == "pencil" else 2}.png') for p in range(3)] for r in rows]
w, h = ims[0][0].size; s = 2; padl = 110; padt = 22
sheet = Image.new('RGB', (padl + 3 * (w * s + 6), padt + 4 * (h * s + 6)), grey); d = ImageDraw.Draw(sheet)
for j, p in enumerate(papers): d.text((padl + j * (w * s + 6) + 6, 5), p, fill=ink)
for i, row in enumerate(ims):
    d.text((6, padt + i * (h * s + 6) + h * s // 2 - 6), labels[i], fill=ink)
    for j, im in enumerate(row): sheet.paste(im.resize((w * s, h * s), Image.LANCZOS), (padl + j * (w * s + 6), padt + i * (h * s + 6)))
sheet.save(f'{docs}/pencil-ink-swatches.jpg', quality=90)

# Presence
tiles, names = [], []
for wv in ['0.2', '0.5']:
    for pr in ['0', '1']:
        tiles.append(Image.open(f'{out}/pres_{pr}_{wv}_2.png').crop((10, 0, 300, 90)))
        names.append(f'water {int(float(wv) * 100)}%, presence {pr}')
w, h = tiles[0].size; s = 2
sheet = Image.new('RGB', (2 * (w * s + 6), 2 * (h * s + 22)), grey); d = ImageDraw.Draw(sheet)
for i, (t, label) in enumerate(zip(tiles, names)):
    x = (i % 2) * (w * s + 6); y = (i // 2) * (h * s + 22)
    sheet.paste(t.resize((w * s, h * s), Image.LANCZOS), (x, y + 20)); d.text((x + 6, y + 5), label, fill=ink)
sheet.save(f'{docs}/ink-presence.png')

# Ink and paint
a = Image.open(f'{out}/interact_s0_0.png').crop((30, 40, 1400, 460)); b = Image.open(f'{out}/interact_s0_1.png').crop((30, 40, 1400, 460))
w, h = a.size; pad = 24
sheet = Image.new('RGB', (w, 2 * (h + pad)), grey); d = ImageDraw.Draw(sheet)
d.text((8, 6), 'Wet: paint dragged through wet ink (left), paint-free brush (centre), ink brush through wet paint (right)', fill=ink)
sheet.paste(a, (0, pad)); d.text((8, h + pad + 6), 'After the ink has dried', fill=ink); sheet.paste(b, (0, h + 2 * pad))
sheet.resize((w * 3 // 4, (2 * (h + pad)) * 3 // 4)).save(f'{docs}/ink-paint-interaction.jpg', quality=88)

# Water brush
a = Image.open(f'{out}/blend_0.png'); b = Image.open(f'{out}/blend_1.png')
w, h = a.size; pad = 22
sheet = Image.new('RGB', (w * 2, 4 * h + 2 * pad), grey); d = ImageDraw.Draw(sheet)
sheet.paste(a.resize((w * 2, h * 2), Image.LANCZOS), (0, pad)); d.text((8, 5), 'Just after the water brush: wet strokes (left), drying (centre), after Dry (right)', fill=ink)
sheet.paste(b.resize((w * 2, h * 2), Image.LANCZOS), (0, 2 * h + 2 * pad)); d.text((8, 2 * h + pad + 5), 'Dry', fill=ink)
sheet = sheet.resize((sheet.width * 3 // 4, sheet.height * 3 // 4), Image.LANCZOS)
sheet.save(f'{docs}/ink-water-blend.jpg', quality=88)

# Paper switch and transparent export
ims = [Image.open(f'{out}/papers_{i}.png') for i in range(3)]
clear = Image.open(f'{out}/papers_2_clear.png').convert('RGBA')
w, h = ims[0].size
chk = Image.new('RGBA', (w, h), (255, 255, 255, 255)); dc = ImageDraw.Draw(chk)
for y in range(0, h, 12):
    for x in range(0, w, 12):
        if (x // 12 + y // 12) % 2: dc.rectangle((x, y, x + 11, y + 11), fill=(205, 205, 210, 255))
chk.alpha_composite(clear)
pad = 22
sheet = Image.new('RGB', (2 * w + 6, 2 * (h + pad)), grey); d = ImageDraw.Draw(sheet)
names = ['Flat white', 'Graph paper (switched after drawing)', 'Cold-press (switched after drawing)', 'Transparent PNG export, over a checkerboard']
for i, im in enumerate(ims + [chk.convert('RGB')]):
    x = (i % 2) * (w + 6); y = (i // 2) * (h + pad)
    sheet.paste(im, (x, y + pad)); d.text((x + 6, y + 5), names[i], fill=ink)
sheet.save(f'{docs}/paper-switch-export.jpg', quality=90)

# Brush forms
if os.path.exists(f'{out}/stamps_0.png'):
    Image.open(f'{out}/stamps_0.png').convert('RGB').save(f'{docs}/brush-forms.jpg', quality=90)

# 1x vs 2x canvas
rows = []
for name, snap, box in [('res_s0', 2, (120, 0, 240, 90)), ('res_s2', 2, (120, 0, 240, 90)), ('res_papers', 0, (20, 30, 260, 160))]:
    if not os.path.exists(f'{out}/{name}_x1_{snap}.png'):
        rows = []
        break
    a = Image.open(f'{out}/{name}_x1_{snap}.png').crop(box)
    b = Image.open(f'{out}/{name}_x2_{snap}.png').crop(tuple(2 * v for v in box))
    w, h = b.size
    row = Image.new('RGB', (2 * w + 8, h), grey)
    row.paste(a.resize((w, h), Image.BICUBIC), (0, 0)); row.paste(b, (w + 8, 0))
    rows.append(row)
if rows:
    W = max(r.width for r in rows); H = sum(r.height + 24 for r in rows)
    sheet = Image.new('RGB', (W, H), grey); d = ImageDraw.Draw(sheet); y = 0
    for r, label in zip(rows, ['Bristol, 50% water', 'Cold-press, 50% water', 'Pencil, ink and oil']):
        d.text((6, y + 5), label + ': 1x canvas enlarged (left), 2x canvas (right)', fill=ink); sheet.paste(r, (0, y + 22)); y += r.height + 24
    sheet.save(f'{docs}/resolution-1x-2x.jpg', quality=90)

for f in sorted(os.listdir(docs)):
    print(f, os.path.getsize(f'{docs}/{f}') // 1024, 'KB')

# Crop: paper magnified with the strokes (before) vs strokes only (now)
if os.path.exists(f'{out}/crop_strokes_2.png'):
    src = Image.open(f'{out}/crop_src_2.png').convert('RGB')
    ImageDraw.Draw(src).rectangle((280, 40, 440, 150), outline=(220, 40, 40), width=2)
    a = Image.open(f'{out}/crop_paperzoom_2.png'); b = Image.open(f'{out}/crop_strokes_2.png')
    w, h = a.size; pad = 22
    sheet = Image.new('RGB', (src.width + w * 2 + 16, max(src.height, h) + pad), grey); d = ImageDraw.Draw(sheet)
    sheet.paste(src, (0, pad)); d.text((6, 5), 'Original (cold-press) and the crop box', fill=ink)
    sheet.paste(a, (src.width + 8, pad)); d.text((src.width + 14, 5), 'Crop 3x, paper magnified too (before)', fill=ink)
    sheet.paste(b, (src.width + w + 16, pad)); d.text((src.width + w + 22, 5), 'Crop 3x, strokes only (now)', fill=ink)
    sheet.save(f'{docs}/crop-paper.jpg', quality=90)

# Crop redraw: whole strokes vs only the stretches near the box
if os.path.exists(f'{out}/trim_trimmed_0.png'):
    a = Image.open(f'{out}/trim_whole_0.png').convert('RGB'); b = Image.open(f'{out}/trim_trimmed_0.png').convert('RGB')
    for im in (a, b):
        ImageDraw.Draw(im).rectangle((330, 0, 470, 299), outline=(220, 40, 40), width=2)
    pad = 22
    sheet = Image.new('RGB', (a.width, 2 * (a.height + pad)), grey); d = ImageDraw.Draw(sheet)
    d.text((6, 5), 'Whole strokes redrawn', fill=ink); sheet.paste(a, (0, pad))
    d.text((6, a.height + pad + 5), 'Only the stretches near the box (resumed with the brush state they had there)', fill=ink)
    sheet.paste(b, (0, a.height + 2 * pad))
    sheet.save(f'{docs}/crop-trim.jpg', quality=90)
