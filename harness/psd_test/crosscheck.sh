#!/bin/bash
# Cross-checks PSDCodec.c against ImageMagick (`convert`), both ways:
# ImageMagick reads what we write, and we read what ImageMagick writes
# (RGB and CMYK, 8 and 16 bits, RLE and ZIP, .psd and .psb). Every layer
# and the merged picture must agree within a step of rounding.
#
#   psd_test/crosscheck.sh build/psd_test
set -u
bin=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
command -v convert >/dev/null || { echo "crosscheck: no ImageMagick, skipped"; exit 0; }
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
cd "$d"
bad=0

# compare FILE: each of our layers (and the merged picture) against
# ImageMagick's. Hidden layers are skipped, since ImageMagick folds their
# opacity into alpha.
compare() {
    local f=$1
    rm -f r.*.rgba
    "$bin" raw "$f" r >/dev/null || { echo "$f: our reader refused it"; bad=1; return; }
    local n i ours
    n=$(identify "$f" 2>/dev/null | wc -l)
    for ((i = 0; i < n; i++)); do
        if [ $i = 0 ]; then ours=r.composite.rgba
        else ours=$(ls r.*.rgba | grep -v composite | sort -t. -k2 -n | sed -n "${i}p"); fi
        convert "$f[$i]" -colorspace sRGB -depth 8 rgba:im.rgba 2>/dev/null
        python3 - "$f[$i]" im.rgba "$ours" "${2:-1}" <<'PY' || bad=1
import sys
name, a, b, tol = sys.argv[1], open(sys.argv[2], 'rb').read(), open(sys.argv[3], 'rb').read(), int(sys.argv[4])
if len(a) != len(b):
    print(name, 'size differs'); sys.exit(1)
worst = 0
for k in range(0, len(a), 4):
    worst = max(worst, abs(a[k + 3] - b[k + 3]))
    if a[k + 3] > 16 and b[k + 3] > 16:
        worst = max(worst, max(abs(a[k + c] - b[k + c]) for c in range(3)))
if worst > tol:
    print(name, 'differs by', worst); sys.exit(1)
PY
    done
}

# Ours, read by ImageMagick (its layer 0 is the merged picture; it skips
# folders, empty layers and our hidden layer's opacity, so compare only
# what it keeps).
"$bin" write ours.psd
identify ours.psd >/dev/null 2>&1 || { echo "ImageMagick can't read what we write"; bad=1; }
"$bin" raw ours.psd r >/dev/null
for pair in 0:composite 1:0 2:3 3:4; do
    convert "ours.psd[${pair%%:*}]" -depth 8 rgba:im.rgba
    cmp -s im.rgba "r.${pair##*:}.rgba" || python3 - im.rgba "r.${pair##*:}.rgba" <<'PY' || { echo "ours.psd[${pair%%:*}] differs"; bad=1; }
import sys
a, b = open(sys.argv[1], 'rb').read(), open(sys.argv[2], 'rb').read()
ok = len(a) == len(b) and all(abs(a[k] - b[k]) <= 1 for k in range(len(a)) if (k % 4 == 3 or (a[k - k % 4 + 3] > 16)))
sys.exit(0 if ok else 1)
PY
done

# ImageMagick's, read by us.
convert -size 64x48 gradient:red-blue -alpha set -channel A -fx "0.3+0.6*i/w" +channel a.png
convert -size 30x20 xc:none -fill green -draw "circle 15,10 15,2" b.png
bg='xc:rgb(250,240,230)'
convert -size 64x48 "$bg" a.png \( b.png -set page +5+7 \) -depth 8 rgb8.psd
convert -size 64x48 "$bg" a.png \( b.png -set page +5+7 \) -depth 16 rgb16.psd
convert -size 64x48 "$bg" a.png \( b.png -set page +5+7 \) -depth 8 -compress zip rgbzip.psd
convert -size 64x48 "$bg" a.png \( b.png -set page +5+7 \) -depth 16 -compress zip rgbzip16.psd
convert -size 64x48 "$bg" a.png \( b.png -set page +5+7 \) -depth 8 big.psb
convert -size 64x48 gradient:red-blue -colorspace CMYK cmyk.psd
convert a.png -depth 8 flat.psd
for f in rgb8.psd rgb16.psd rgbzip.psd rgbzip16.psd big.psb cmyk.psd flat.psd; do compare "$f"; done

if [ $bad = 0 ]; then echo "psd crosscheck: OK"; else echo "psd crosscheck: FAILED"; fi
exit $bad
