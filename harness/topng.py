"""Convert the harness's PPM / PAM (RGBA) snapshots in a directory to PNG (needs Pillow)."""
import pathlib
import sys

from PIL import Image


def read_pam(path):
    data = path.read_bytes()
    end = data.index(b"ENDHDR\n") + len(b"ENDHDR\n")
    fields = dict(line.split(b" ", 1) for line in data[:end].splitlines()[1:-1])
    w, h = int(fields[b"WIDTH"]), int(fields[b"HEIGHT"])
    return Image.frombytes("RGBA", (w, h), data[end:end + w * h * 4])


out = pathlib.Path(sys.argv[1])
for src in sorted(list(out.glob("*.ppm")) + list(out.glob("*.pam"))):
    image = read_pam(src) if src.suffix == ".pam" else Image.open(src)
    image.save(src.with_suffix(".png"))
    src.unlink()
    print("wrote", src.with_suffix(".png"))
