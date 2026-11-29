"""profile.py <png> - luminance cross-sections through the wash test strokes."""
import sys
import numpy as np
from PIL import Image
a = np.asarray(Image.open(sys.argv[1]).convert('L')).astype(float)
for i, wv in enumerate([0, 25, 50, 75, 100]):
    x = 60 + i * 270 + 100
    col = a[55:140, x - 2:x + 3].mean(axis=1)
    paper = a[200:220, x].mean()
    ink = col < paper - 3
    if not ink.any():
        print(f"water {wv:3d}%: no mark"); continue
    idx = np.where(ink)[0]
    seg = col[idx[0]:idx[-1] + 1]
    n = len(seg)
    edge = min(seg[:max(2, n // 6)].min(), seg[-max(2, n // 6):].min())
    centre = seg[n // 2 - 2:n // 2 + 3].mean()
    print(f"water {wv:3d}%: width {n:3d}px  centre {centre:5.1f}  darkest rim {edge:5.1f}  "
          f"rim/centre density {np.log(paper/edge)/max(np.log(paper/centre),1e-3):4.2f}")
