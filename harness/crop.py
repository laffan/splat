"""crop.py <in.png> <out.png> x0 y0 x1 y1 [scale] - crop and enlarge (nearest)."""
import sys
from PIL import Image
im = Image.open(sys.argv[1])
x0, y0, x1, y1 = map(int, sys.argv[3:7])
s = int(sys.argv[7]) if len(sys.argv) > 7 else 2
c = im.crop((x0, y0, x1, y1))
c = c.resize((c.width * s, c.height * s), Image.NEAREST)
c.save(sys.argv[2])
