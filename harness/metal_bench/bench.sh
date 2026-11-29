#!/bin/sh
# GPU cost of scripted strokes through the iPad Renderer, offscreen, on a
# Metal-capable Mac with Xcode. Canvas is the 12.9" iPad Pro size.
#
# Builds the benchmark twice: against BENCH_BASE (default: the last commit
# with the previous ink solver) and against the working tree, so one run
# compares both on the same GPU. Set BENCH_BASE=none to skip the baseline.
set -eu
cd "$(dirname "$0")/../.."
root=$(pwd)
out=$root/harness/build/metal_bench
base=${BENCH_BASE:-8bbefcbc1f96d25ca3805346c9d32b2f78707f54}
mkdir -p "$out"

build_and_run() {  # $1 = source tree, $2 = label
    dir=$out/$2
    mkdir -p "$dir"
    xcrun -sdk macosx metal -c "$1/Splat/Shaders/Kernels.metal" -o "$dir/Splat.air"
    xcrun -sdk macosx metallib "$dir/Splat.air" -o "$dir/default.metallib"
    xcrun -sdk macosx swiftc -O -import-objc-header "$1/Splat/Engine/Splat-Bridging-Header.h" \
        "$1"/Splat/Engine/*.swift "$root/harness/metal_bench/main.swift" -o "$dir/run"
    echo "=== $2 ==="
    "$dir/run" "$dir/default.metallib"
}

if [ "$base" != "none" ]; then
    git fetch -q --depth=1 origin "$base" 2>/dev/null || true
    if git cat-file -e "$base^{commit}" 2>/dev/null; then
        rm -rf "$out/base-src"
        git worktree add -q -f --detach "$out/base-src" "$base"
        if grep -q "var offscreen" "$out/base-src/Splat/Engine/Renderer.swift"; then
            build_and_run "$out/base-src" "baseline $base" || echo "baseline benchmark failed"
        else
            echo "baseline $base predates the benchmark hooks; skipping"
        fi
        git worktree remove -f "$out/base-src" || true
    else
        echo "baseline $base unavailable; skipping"
    fi
fi
build_and_run "$root" "working tree"
