#!/bin/sh
# Run the iPad renderer offscreen on a Metal-capable Mac with Xcode.
set -eu
cd "$(dirname "$0")/../.."
out=harness/build/metal_check
mkdir -p "$out"
xcrun -sdk macosx metal -c Splat/Shaders/Kernels.metal -o "$out/Splat.air"
xcrun -sdk macosx metallib "$out/Splat.air" -o "$out/default.metallib"
xcrun -sdk macosx swiftc -O -import-objc-header Splat/Engine/Splat-Bridging-Header.h \
    Splat/Engine/*.swift harness/metal_check/main.swift -o "$out/run"
"$out/run" "$out/default.metallib"
# Cost of scripted strokes, compared with the commit before the ink rework.
harness/metal_bench/bench.sh
