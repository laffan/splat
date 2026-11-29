#!/bin/sh
# Type-checks the app's Swift sources on Linux against stub Apple modules.
# Usage: SWIFTC=/path/to/swiftc ./typecheck.sh
# Limits: the stubs declare Apple APIs from memory, so this verifies the
# app's own code (names, types, optionals, C struct fields from
# SplatTypes.h) rather than the exact Apple signatures. @objc/#selector are
# rewritten because Linux Swift has no Objective-C runtime.
set -e
SWIFTC=${SWIFTC:-swiftc}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
OUT=$HERE/../build/stubs
mkdir -p "$OUT/src"
mod() { "$SWIFTC" -emit-module -parse-as-library -module-name "$1" -I "$OUT" "$HERE/$1.swift" -o "$OUT/$1.swiftmodule"; }
mod Metal; mod QuartzCore; mod simd; mod UIKit; mod MetalKit; mod SwiftUI
for f in "$ROOT"/Splat/App/*.swift "$ROOT"/Splat/Engine/*.swift; do
  sed -e 's/@objc //' -e 's/#selector(\([A-Za-z_]*\)\(([^)]*)\)\{0,1\})/Selector("\1")/g' "$f" > "$OUT/src/$(basename "$f")"
done
"$SWIFTC" -typecheck -I "$OUT" -import-objc-header "$ROOT/Splat/Engine/Splat-Bridging-Header.h" \
  -Xcc -DSPLAT_HARNESS -Xcc -I"$ROOT/harness" "$OUT"/src/*.swift
echo "Swift type-check OK"
