"""Test faces for the stamp preview: 800 x 800 grey PGMs (255 = raised
rubber, which takes ink), as the Stampbox's pen would draw them.

    python3 stamp_faces.py <dir>
"""
import math, os, sys
from PIL import Image, ImageDraw, ImageFont

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
S = 800

def font(size):
    for f in ["/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf",
              "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"]:
        if os.path.exists(f): return ImageFont.truetype(f, size)
    return ImageFont.load_default()

# 1: a postmark: two rings, a word and a star, drawn with a thick pen.
a = Image.new("L", (S, S), 0); d = ImageDraw.Draw(a)
d.ellipse([60, 60, 740, 740], outline=255, width=26)
d.ellipse([130, 130, 670, 670], outline=255, width=10)
d.text((400, 330), "SPLAT", font=font(150), fill=255, anchor="mm")
pts = []
for i in range(10):
    r = 120 if i % 2 == 0 else 50
    t = -math.pi / 2 + i * math.pi / 5
    pts.append((400 + r * math.cos(t), 520 + r * math.sin(t)))
d.polygon(pts, fill=255)
a.save(os.path.join(out, "face_postmark.pgm"))

# 2: a solid block with the word cut out of it (reversed), the hardest
# test of an even print.
b = Image.new("L", (S, S), 0); d = ImageDraw.Draw(b)
d.rounded_rectangle([70, 220, 730, 580], radius=40, fill=255)
d.text((400, 400), "INK", font=font(260), fill=0, anchor="mm")
b.save(os.path.join(out, "face_block.pgm"))

# 3: a leaf in fine lines, as a small pen tip draws.
c = Image.new("L", (S, S), 0); d = ImageDraw.Draw(c)
pts = [(400 + 300 * math.sin(t) * math.sin(t / 2) ** 0.5 * 0.9, 700 - 600 * t / math.pi)
       for t in [i * math.pi / 60 for i in range(61)]]
left = [(400 - (x - 400), y) for x, y in pts]
d.line(pts, fill=255, width=8, joint="curve")
d.line(left, fill=255, width=8, joint="curve")
d.line([(400, 720), (400, 110)], fill=255, width=9)
for k in range(1, 9):
    y = 700 - k * 65
    w = 230 * math.sin(math.pi * k / 9.5)
    d.line([(400, y), (400 - w, y - 60)], fill=255, width=6)
    d.line([(400, y), (400 + w, y - 60)], fill=255, width=6)
c.save(os.path.join(out, "face_leaf.pgm"))
print("faces in", out)
