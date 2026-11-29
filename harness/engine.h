// engine.h - CPU mirror of Kernels.metal, for verifying the paint physics
// on Linux. Every function here corresponds 1:1 to a kernel and calls the
// same SplatCore.h functions; only texture access differs.

#pragma once

#include "SplatCore.h"
#include <vector>
#include <cstdint>

struct Tex4 {
    int w = 0, h = 0;
    std::vector<float4> d;
    void init(int W, int H) { w = W; h = H; d.assign(size_t(W) * H, float4(0.0f)); }
    float4 read(int x, int y) const { return d[size_t(y) * w + x]; }
    float4 read(uint2 c) const { return read(int(c.x), int(c.y)); }
    void write(float4 v, int x, int y) { d[size_t(y) * w + x] = v; }
    void write(float4 v, uint2 c) { write(v, int(c.x), int(c.y)); }
};

struct Rect {
    int x0 = 0, y0 = 0, x1 = 0, y1 = 0;   // half-open
    bool empty() const { return x1 <= x0 || y1 <= y0; }
};

struct Engine {
    int W = 0, H = 0;
    SplatUniforms U{};                     // canvas-wide fields kept here
    Tex4 paper, base, surf, oil, inkA, inkB, moistA, moistB, stain;
    Tex4 brushA, brushB;
    Rect wet;                              // bounding box of wet cells

    void init(int width, int height, int surfaceKind, float pxPerMM);

    // Kernels
    void paperInit();
    void pencil(const std::vector<SplatDab>& dabs);
    void inkDeposit(const std::vector<SplatDab>& dabs);
    void inkSimStep(float dt);
    void oilBrushLoad(const SplatDab& first);
    void oilDab(const SplatDab& d);
    void dryAll();
    void composite(std::vector<uint8_t>& rgb) const;

    // Helpers
    Rect dabRect(const std::vector<SplatDab>& dabs, float reach) const;
    bool inside(int x, int y) const { return x >= 0 && y >= 0 && x < W && y < H; }
};
