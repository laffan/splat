"""Convert the harness's PPM snapshots in a directory to PNG (needs Pillow)."""
import pathlib
import sys

from PIL import Image

out = pathlib.Path(sys.argv[1])
for ppm in sorted(out.glob("*.ppm")):
    Image.open(ppm).save(ppm.with_suffix(".png"))
    ppm.unlink()
    print("wrote", ppm.with_suffix(".png"))
