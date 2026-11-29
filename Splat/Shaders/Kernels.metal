// Kernels.metal
//
// GPU entry points. Each kernel only gathers texels, calls the shared
// physics in SplatCore.h and writes results back; /harness/engine.cpp
// mirrors every kernel on the CPU so the physics can be verified off-device.
//
// Vectors are built with splat::f2/f3/f4 rather than float4(a, b, c, d) so
// that this file also passes the strict C++ syntax check in
// /harness/mock_metal (see harness/README.md).

#include <metal_stdlib>
#include "SplatTypes.h"
#include "SplatCore.h"

using namespace metal;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

static inline bool insideCanvas(int2 p, constant SplatUniforms& U)
{
    return p.x >= 0 && p.y >= 0 && p.x < U.canvasSize.x && p.y < U.canvasSize.y;
}

static inline int2 clampToCanvas(int2 p, constant SplatUniforms& U)
{
    return splat::i2(clamp(p.x, 0, U.canvasSize.x - 1), clamp(p.y, 0, U.canvasSize.y - 1));
}

static inline uint tileIndexOf(int2 p, constant SplatUniforms& U)
{
    int tilesX = (U.canvasSize.x + SPLAT_TILE_SIZE - 1) / SPLAT_TILE_SIZE;
    return uint((p.y / SPLAT_TILE_SIZE) * tilesX + (p.x / SPLAT_TILE_SIZE));
}

static inline int2 tilePixel(device const uint* tiles, uint2 tg, uint2 tid)
{
    uint packed = tiles[tg.x];
    int tx = int(packed & 0xFFFFu);
    int ty = int(packed >> 16);
    return splat::i2(tx * SPLAT_TILE_SIZE + int(tid.x), ty * SPLAT_TILE_SIZE + int(tid.y));
}

// ---------------------------------------------------------------------------
// New canvas: generate paper, clear every layer.
// Dispatched over the whole canvas.
// ---------------------------------------------------------------------------
kernel void k_paperInit(constant SplatUniforms& U          [[buffer(BUF_UNIFORMS)]],
                        texture2d<float, access::write> paper  [[texture(TEX_PAPER)]],
                        texture2d<float, access::write> base   [[texture(TEX_BASE)]],
                        texture2d<float, access::write> surf   [[texture(TEX_SURF)]],
                        texture2d<float, access::write> oil    [[texture(TEX_OIL)]],
                        texture2d<float, access::write> inkA   [[texture(TEX_INK_IN)]],
                        texture2d<float, access::write> inkB   [[texture(TEX_INK_OUT)]],
                        texture2d<float, access::write> moistA [[texture(TEX_MOIST_IN)]],
                        texture2d<float, access::write> moistB [[texture(TEX_MOIST_OUT)]],
                        texture2d<float, access::write> stain  [[texture(TEX_STAIN)]],
                        uint2 gid [[thread_position_in_grid]])
{
    int2 p = splat::toI2(gid);
    if (!insideCanvas(p, U)) return;
    float2 x = splat::toF2(p) + 0.5f;
    splat::PaperSample s = splat::paperSample(U.surfaceKind, x, U.pxPerMM);
    float4 zero = float4(0.0f);
    paper.write(splat::f4(s.height, s.absorb, 0.0f, 0.0f), gid);
    base.write(splat::f4(s.albedo, 1.0f), gid);
    surf.write(zero, gid);
    oil.write(zero, gid);
    inkA.write(zero, gid);
    inkB.write(zero, gid);
    moistA.write(zero, gid);
    moistB.write(zero, gid);
    stain.write(zero, gid);
}

// ---------------------------------------------------------------------------
// Graphite: all of this frame's pencil dabs at once (deposition is
// order-independent). Dispatched over the dabs' bounding rectangle.
// ---------------------------------------------------------------------------
kernel void k_pencil(constant SplatUniforms& U               [[buffer(BUF_UNIFORMS)]],
                     device const SplatDab* dabs              [[buffer(BUF_DABS)]],
                     texture2d<float, access::read> paper     [[texture(TEX_PAPER)]],
                     texture2d<float, access::read> oil       [[texture(TEX_OIL)]],
                     texture2d<float, access::read_write> surf [[texture(TEX_SURF)]],
                     uint2 gid [[thread_position_in_grid]])
{
    if (int(gid.x) >= U.rectSize.x || int(gid.y) >= U.rectSize.y) return;
    int2 p = U.rectOrigin + splat::toI2(gid);
    if (!insideCanvas(p, U)) return;
    uint2 c = splat::toU2(p);
    float2 x = splat::toF2(p) + 0.5f;

    float4 sf = surf.read(c);
    float4 pa = paper.read(c);
    float4 ol = oil.read(c);
    float cover = splat::paintCoverAt(sf, ol);
    float reach = U.tool.radius * 1.1f * 4.2f + 2.0f;

    float kSum = 0.0f;
    float bSum = 0.0f;
    for (int i = 0; i < U.dabCount; ++i) {
        SplatDab d = dabs[i];
        float2 rel = x - d.pos;
        if (dot(rel, rel) > reach * reach) continue;
        splat::PencilOut o = splat::pencilDab(x, d, U.tool, pa.x, sf.y, cover, U.surface);
        kSum += o.k;
        bSum += o.burnish;
    }
    if (kSum <= 0.0f && bSum <= 0.0f) return;
    float2 gb = splat::pencilAccumulate(sf.x, sf.y, kSum, bSum);
    surf.write(splat::f4(gb.x, gb.y, sf.z, sf.w), c);
}

// ---------------------------------------------------------------------------
// Ink brush: add water + pigment for all of this frame's dabs.
// Dispatched over the dabs' bounding rectangle; writes the current ink
// state (the "in" texture of the next simulation step) in place.
// ---------------------------------------------------------------------------
kernel void k_inkDeposit(constant SplatUniforms& U                [[buffer(BUF_UNIFORMS)]],
                         device const SplatDab* dabs               [[buffer(BUF_DABS)]],
                         texture2d<float, access::read> paper      [[texture(TEX_PAPER)]],
                         texture2d<float, access::read_write> ink  [[texture(TEX_INK_IN)]],
                         uint2 gid [[thread_position_in_grid]])
{
    if (int(gid.x) >= U.rectSize.x || int(gid.y) >= U.rectSize.y) return;
    int2 p = U.rectOrigin + splat::toI2(gid);
    if (!insideCanvas(p, U)) return;
    uint2 c = splat::toU2(p);
    float2 x = splat::toF2(p) + 0.5f;

    float4 wet = ink.read(c);
    float paperH = paper.read(c).x;
    float reach = U.tool.radius * 1.5f + 2.0f;
    float water = wet.w;
    float3 pig = wet.xyz;
    bool touched = false;
    for (int i = 0; i < U.dabCount; ++i) {
        SplatDab d = dabs[i];
        float2 rel = x - d.pos;
        if (dot(rel, rel) > reach * reach) continue;
        splat::InkDeposit dep = splat::inkBrushDeposit(x, d, U.tool, paperH, water, U.surface);
        if (dep.water > 0.0f) {
            water += dep.water;
            pig += dep.pigment;
            touched = true;
        }
    }
    if (touched) ink.write(splat::f4(pig, water), c);
}

// ---------------------------------------------------------------------------
// Ink simulation substep over a list of active 16x16 tiles.
// Reads (inkIn, moistIn), writes (inkOut, moistOut), accumulates stain in
// place and flags tiles that are still wet. Neighbours in inactive tiles
// are dry by construction (see Renderer.swift, "wet tiles").
// ---------------------------------------------------------------------------
static inline splat::InkCell gatherInkCell(int2 q, int2 centre, splat::InkCell centreCell,
                                           constant SplatUniforms& U,
                                           device const uchar* tileMask,
                                           texture2d<float, access::read> paper,
                                           texture2d<float, access::read> surf,
                                           texture2d<float, access::read> oil,
                                           texture2d<float, access::read> inkIn,
                                           texture2d<float, access::read> moistIn)
{
    // Canvas border acts as a wall: a copy of the centre exchanges nothing.
    if (!insideCanvas(q, U)) return centreCell;
    uint2 c = splat::toU2(q);
    float4 pa = paper.read(c);
    float4 sf = surf.read(c);
    float4 ol = oil.read(c);
    if (tileMask[tileIndexOf(q, U)] == 0) {
        return splat::inkCellDry(pa, sf, ol, U.surface);
    }
    return splat::inkCellMake(inkIn.read(c), moistIn.read(c).x, pa, sf, ol, U.surface);
}

// 1 if the cell at q holds water (cells outside the canvas count as wet so
// the canvas border does not look like a drying rim).
static inline float wetAt(int2 q, constant SplatUniforms& U, device const uchar* tileMask,
                          texture2d<float, access::read> inkIn)
{
    if (!insideCanvas(q, U)) return 1.0f;
    if (tileMask[tileIndexOf(q, U)] == 0) return 0.0f;
    return inkIn.read(splat::toU2(q)).w > splat::INK_HWET ? 1.0f : 0.0f;
}

kernel void k_inkSim(constant SplatUniforms& U                   [[buffer(BUF_UNIFORMS)]],
                     device const uint* tiles                     [[buffer(BUF_TILES)]],
                     device const uchar* tileMask                 [[buffer(BUF_TILE_MASK)]],
                     device uchar* wetFlags                       [[buffer(BUF_WET_FLAGS)]],
                     texture2d<float, access::read> paper         [[texture(TEX_PAPER)]],
                     texture2d<float, access::read> surf          [[texture(TEX_SURF)]],
                     texture2d<float, access::read> oil           [[texture(TEX_OIL)]],
                     texture2d<float, access::read> inkIn         [[texture(TEX_INK_IN)]],
                     texture2d<float, access::write> inkOut       [[texture(TEX_INK_OUT)]],
                     texture2d<float, access::read> moistIn       [[texture(TEX_MOIST_IN)]],
                     texture2d<float, access::write> moistOut     [[texture(TEX_MOIST_OUT)]],
                     texture2d<float, access::read_write> stain   [[texture(TEX_STAIN)]],
                     uint2 tg  [[threadgroup_position_in_grid]],
                     uint2 tid [[thread_position_in_threadgroup]])
{
    threadgroup atomic_uint tileWet;
    if (tid.x == 0 && tid.y == 0) atomic_store_explicit(&tileWet, 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    int2 p = tilePixel(tiles, tg, tid);
    if (insideCanvas(p, U)) {
        uint2 c = splat::toU2(p);
        float4 pa = paper.read(c);
        float4 sf = surf.read(c);
        float4 ol = oil.read(c);
        splat::InkCell me = splat::inkCellMake(inkIn.read(c), moistIn.read(c).x, pa, sf, ol, U.surface);

        splat::InkCell nl = gatherInkCell(p + splat::i2(-1, 0), p, me, U, tileMask, paper, surf, oil, inkIn, moistIn);
        splat::InkCell nr = gatherInkCell(p + splat::i2( 1, 0), p, me, U, tileMask, paper, surf, oil, inkIn, moistIn);
        splat::InkCell nu = gatherInkCell(p + splat::i2( 0,-1), p, me, U, tileMask, paper, surf, oil, inkIn, moistIn);
        splat::InkCell nd = gatherInkCell(p + splat::i2( 0, 1), p, me, U, tileMask, paper, surf, oil, inkIn, moistIn);

        float farWet = 0.25f * (wetAt(p + splat::i2(-2, -2), U, tileMask, inkIn)
                              + wetAt(p + splat::i2( 2, -2), U, tileMask, inkIn)
                              + wetAt(p + splat::i2(-2,  2), U, tileMask, inkIn)
                              + wetAt(p + splat::i2( 2,  2), U, tileMask, inkIn));

        splat::InkStepOut o = splat::inkStep(me, nl, nr, nu, nd, farWet, pa.x, pa.y, U.surface, U.dt);

        inkOut.write(splat::f4(o.p, o.h), c);
        moistOut.write(splat::f4(o.m, 0.0f, 0.0f, 0.0f), c);
        if (o.stainAdd.x + o.stainAdd.y + o.stainAdd.z > 0.0f) {
            float4 st = stain.read(c);
            stain.write(splat::f4(st.xyz + o.stainAdd, st.w), c);
        }
        if (o.h > 0.0f || o.m > 0.0f) {
            atomic_store_explicit(&tileWet, 1u, memory_order_relaxed);
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid.x == 0 && tid.y == 0 && atomic_load_explicit(&tileWet, memory_order_relaxed) != 0u) {
        uint packed = tiles[tg.x];
        int tilesX = (U.canvasSize.x + SPLAT_TILE_SIZE - 1) / SPLAT_TILE_SIZE;
        uint idx = (packed >> 16) * uint(tilesX) + (packed & 0xFFFFu);
        wetFlags[idx] = 1;
    }
}

// ---------------------------------------------------------------------------
// Oil brush: load fresh paint. Dispatched over SPLAT_BRUSH_RES^2.
// ---------------------------------------------------------------------------
kernel void k_oilBrushLoad(constant SplatUniforms& U                [[buffer(BUF_UNIFORMS)]],
                           texture2d<float, access::write> brushOut  [[texture(TEX_BRUSH_OUT)]],
                           uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= uint(SPLAT_BRUSH_RES) || gid.y >= uint(SPLAT_BRUSH_RES)) return;
    float2 uv = (splat::toF2(gid) + 0.5f) / float(SPLAT_BRUSH_RES) * 2.0f - 1.0f;
    brushOut.write(splat::oilBrushLoadTexel(uv, U.tool, U.dab.seed), gid);
}

// Premultiplied bilinear read of the brush buffer at brush-space uv.
static inline splat::OilSide sampleBrush(texture2d<float, access::read> brush, float2 uv)
{
    float res = float(SPLAT_BRUSH_RES);
    float2 tc = (uv * 0.5f + 0.5f) * res - 0.5f;
    float2 f0 = floor(tc);
    float2 f = tc - f0;
    int2 i0 = splat::toI2(f0);
    float4 acc = float4(0.0f);
    float wsum = 0.0f;
    for (int j = 0; j < 2; ++j) {
        for (int i = 0; i < 2; ++i) {
            int2 q = splat::i2(clamp(i0.x + i, 0, SPLAT_BRUSH_RES - 1), clamp(i0.y + j, 0, SPLAT_BRUSH_RES - 1));
            float w = (i == 0 ? 1.0f - f.x : f.x) * (j == 0 ? 1.0f - f.y : f.y);
            float4 t = brush.read(splat::toU2(q));
            acc += splat::f4(t.xyz * t.w, t.w) * w;
            wsum += w;
        }
    }
    splat::OilSide s;
    s.v = acc.w / max(wsum, 1e-6f);
    s.c = acc.w > 1e-6f ? acc.xyz / acc.w : float3(0.0f);
    return s;
}

// ---------------------------------------------------------------------------
// Oil dab, brush side: every brush texel trades paint with the canvas point
// beneath it, then is topped up from the brush belly.
// Run before k_oilCanvas for the same dab; both read the same old state.
// ---------------------------------------------------------------------------
kernel void k_oilBrush(constant SplatUniforms& U                  [[buffer(BUF_UNIFORMS)]],
                       texture2d<float, access::read> paper        [[texture(TEX_PAPER)]],
                       texture2d<float, access::read> base         [[texture(TEX_BASE)]],
                       texture2d<float, access::read> surf         [[texture(TEX_SURF)]],
                       texture2d<float, access::read> oil          [[texture(TEX_OIL)]],
                       texture2d<float, access::read> ink          [[texture(TEX_INK_IN)]],
                       texture2d<float, access::read> stain        [[texture(TEX_STAIN)]],
                       texture2d<float, access::read> brushIn      [[texture(TEX_BRUSH_IN)]],
                       texture2d<float, access::write> brushOut    [[texture(TEX_BRUSH_OUT)]],
                       uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= uint(SPLAT_BRUSH_RES) || gid.y >= uint(SPLAT_BRUSH_RES)) return;
    float2 uv = (splat::toF2(gid) + 0.5f) / float(SPLAT_BRUSH_RES) * 2.0f - 1.0f;
    float4 b = brushIn.read(gid);
    splat::OilSide brush;
    brush.c = b.xyz;
    brush.v = b.w;

    float R = U.tool.radius;
    float pr = saturate(U.dab.pressure);
    float2 q = uv / splat::oilFootprint(pr);
    float2 x = splat::oilCanvasPoint(uv, U.dab, R);
    int2 p = splat::toI2(floor(x));
    if (insideCanvas(p, U)) {
        uint2 c = splat::toU2(p);
        float4 pa = paper.read(c);
        float4 sf = surf.read(c);
        float4 ol = oil.read(c);
        float k = splat::oilContact(uv, U.dab, U.tool, pa.x, ol.w + sf.z, brush.v, U.surface);
        if (k > 0.002f) {
            float4 wet = ink.read(c);
            float4 st = stain.read(c);
            splat::OilBakeOut bk = splat::oilBake(base.read(c).xyz, ol.xyz, st.xyz + wet.xyz, 0.0f);
            splat::OilSide canvas = splat::oilCanvasForPickup(bk.oil, ol.w, sf.x);
            brush = splat::oilBrushExchange(k, q, pr, canvas, brush);
        }
    }
    float bristle = splat::oilBristles(uv, U.tool.bristles, U.dab.seed, 1.0f);
    brush = splat::oilRefill(brush, U.tool.color.xyz, U.dab.reservoir, bristle);
    brushOut.write(splat::f4(brush.c, brush.v), gid);
}

// ---------------------------------------------------------------------------
// Oil dab, canvas side. Dispatched over the dab's bounding rectangle.
// ---------------------------------------------------------------------------
kernel void k_oilCanvas(constant SplatUniforms& U                  [[buffer(BUF_UNIFORMS)]],
                        texture2d<float, access::read> paper        [[texture(TEX_PAPER)]],
                        texture2d<float, access::read_write> base   [[texture(TEX_BASE)]],
                        texture2d<float, access::read_write> surf   [[texture(TEX_SURF)]],
                        texture2d<float, access::read_write> oil    [[texture(TEX_OIL)]],
                        texture2d<float, access::read_write> ink    [[texture(TEX_INK_IN)]],
                        texture2d<float, access::read_write> stain  [[texture(TEX_STAIN)]],
                        texture2d<float, access::read> brushIn      [[texture(TEX_BRUSH_IN)]],
                        uint2 gid [[thread_position_in_grid]])
{
    if (int(gid.x) >= U.rectSize.x || int(gid.y) >= U.rectSize.y) return;
    int2 p = U.rectOrigin + splat::toI2(gid);
    if (!insideCanvas(p, U)) return;
    uint2 c = splat::toU2(p);
    float2 x = splat::toF2(p) + 0.5f;

    float R = U.tool.radius;
    float2 uv = splat::oilLocal(x, U.dab, R);
    if (abs(uv.x) >= 1.0f || abs(uv.y) >= 1.0f) return;

    splat::OilSide brush = sampleBrush(brushIn, uv);
    float4 pa = paper.read(c);
    float4 sf = surf.read(c);
    float4 ol = oil.read(c);
    float k = splat::oilContact(uv, U.dab, U.tool, pa.x, ol.w + sf.z, brush.v, U.surface);
    if (k <= 0.002f) return;

    float pr = saturate(U.dab.pressure);
    float2 q = uv / splat::oilFootprint(pr);
    float4 wet = ink.read(c);
    float4 st = stain.read(c);
    splat::OilBakeOut bk = splat::oilBake(base.read(c).xyz, ol.xyz, st.xyz + wet.xyz, sf.x);
    splat::OilSide canvas;
    canvas.c = bk.oil;
    canvas.v = ol.w;
    canvas = splat::oilCanvasExchange(k, q, pr, canvas, brush);

    base.write(splat::f4(bk.base, 1.0f), c);
    oil.write(splat::f4(canvas.c, canvas.v), c);
    surf.write(splat::f4(0.0f, sf.y, sf.z, sf.w), c);
    stain.write(float4(0.0f), c);
    ink.write(float4(0.0f), c);
}

// ---------------------------------------------------------------------------
// Dry everything now: wet paint becomes part of the base and its relief,
// suspended ink settles. Dispatched over the whole canvas.
// ---------------------------------------------------------------------------
kernel void k_dryAll(constant SplatUniforms& U                   [[buffer(BUF_UNIFORMS)]],
                     texture2d<float, access::read_write> base    [[texture(TEX_BASE)]],
                     texture2d<float, access::read_write> surf    [[texture(TEX_SURF)]],
                     texture2d<float, access::read_write> oil     [[texture(TEX_OIL)]],
                     texture2d<float, access::read_write> inkA    [[texture(TEX_INK_IN)]],
                     texture2d<float, access::write> inkB         [[texture(TEX_INK_OUT)]],
                     texture2d<float, access::write> moistA       [[texture(TEX_MOIST_IN)]],
                     texture2d<float, access::write> moistB       [[texture(TEX_MOIST_OUT)]],
                     texture2d<float, access::read_write> stain   [[texture(TEX_STAIN)]],
                     uint2 gid [[thread_position_in_grid]])
{
    int2 p = splat::toI2(gid);
    if (!insideCanvas(p, U)) return;
    float4 ol = oil.read(gid);
    float4 wet = inkA.read(gid);
    float4 zero = float4(0.0f);
    if (ol.w > 0.0f) {
        float4 b = base.read(gid);
        float4 sf = surf.read(gid);
        base.write(splat::f4(splat::lerp(b.xyz, ol.xyz, splat::oilCoverage(ol.w)), 1.0f), gid);
        surf.write(splat::f4(sf.x, sf.y, sf.z + ol.w, sf.w), gid);
        oil.write(zero, gid);
    }
    if (wet.x + wet.y + wet.z > 0.0f) {
        float4 st = stain.read(gid);
        stain.write(splat::f4(st.xyz + wet.xyz, st.w), gid);
    }
    inkA.write(zero, gid);
    inkB.write(zero, gid);
    moistA.write(zero, gid);
    moistB.write(zero, gid);
}

// ---------------------------------------------------------------------------
// Composite + lighting into the display texture, over a tile list.
// ---------------------------------------------------------------------------
static inline void gatherHeights(int2 q, constant SplatUniforms& U,
                                 texture2d<float, access::read> paper,
                                 texture2d<float, access::read> surf,
                                 texture2d<float, access::read> oil,
                                 texture2d<float, access::read> ink,
                                 thread float& h, thread float& w)
{
    uint2 c = splat::toU2(clampToCanvas(q, U));
    float4 pa = paper.read(c);
    float4 sf = surf.read(c);
    float4 ol = oil.read(c);
    h = splat::heightAt(pa, sf, ol, U.surface);
    w = splat::waterSurfaceAt(pa, sf, ol, ink.read(c), U.surface);
}

kernel void k_composite(constant SplatUniforms& U               [[buffer(BUF_UNIFORMS)]],
                        device const uint* tiles                 [[buffer(BUF_TILES)]],
                        texture2d<float, access::read> paper     [[texture(TEX_PAPER)]],
                        texture2d<float, access::read> base      [[texture(TEX_BASE)]],
                        texture2d<float, access::read> surf      [[texture(TEX_SURF)]],
                        texture2d<float, access::read> oil       [[texture(TEX_OIL)]],
                        texture2d<float, access::read> ink       [[texture(TEX_INK_IN)]],
                        texture2d<float, access::read> moist     [[texture(TEX_MOIST_IN)]],
                        texture2d<float, access::read> stain     [[texture(TEX_STAIN)]],
                        texture2d<float, access::write> display  [[texture(TEX_DISPLAY)]],
                        uint2 tg  [[threadgroup_position_in_grid]],
                        uint2 tid [[thread_position_in_threadgroup]])
{
    int2 p = tilePixel(tiles, tg, tid);
    if (!insideCanvas(p, U)) return;
    uint2 c = splat::toU2(p);

    float4 pa = paper.read(c);
    float4 sf = surf.read(c);
    float4 ol = oil.read(c);
    float4 wet = ink.read(c);

    splat::CompositeIn ci;
    ci.base = base.read(c).xyz;
    ci.oilC = ol.xyz;
    ci.oilV = ol.w;
    ci.dryH = sf.z;
    ci.graphite = sf.x;
    ci.burnish = sf.y;
    ci.stain = stain.read(c).xyz;
    ci.susp = wet.xyz;
    ci.water = wet.w;
    ci.moist = moist.read(c).x;
    ci.paperH = pa.x;
    ci.wc = splat::waterSurfaceAt(pa, sf, ol, wet, U.surface);
    gatherHeights(p + splat::i2(-1, 0), U, paper, surf, oil, ink, ci.hl, ci.wl);
    gatherHeights(p + splat::i2( 1, 0), U, paper, surf, oil, ink, ci.hr, ci.wr);
    gatherHeights(p + splat::i2( 0,-1), U, paper, surf, oil, ink, ci.hu, ci.wu);
    gatherHeights(p + splat::i2( 0, 1), U, paper, surf, oil, ink, ci.hd, ci.wd);

    float3 lin = splat::composite(ci, U.surface, U.light.xyz);
    float3 srgb = splat::linearToSrgb(lin);
    // Triangular dither so smooth washes do not band in 8 bits.
    uint h = splat::hash2i(p.x, p.y, 7u);
    float dither = (splat::h01(h) + splat::h01(splat::hashU(h)) - 1.0f) / 255.0f;
    display.write(splat::f4(clamp(srgb + float3(dither), float3(0.0f), float3(1.0f)), 1.0f), c);
}

// ---------------------------------------------------------------------------
// Present: draw the display texture into the view, aspect-fit.
// ---------------------------------------------------------------------------
struct DisplayVertexOut {
    float4 position [[position]];
};

vertex DisplayVertexOut v_display(uint vid [[vertex_id]])
{
    // One triangle that covers the whole viewport.
    float2 p = splat::f2(float((vid << 1) & 2u), float(vid & 2u));
    DisplayVertexOut o;
    o.position = splat::f4(p.x * 2.0f - 1.0f, 1.0f - p.y * 2.0f, 0.0f, 1.0f);
    return o;
}

fragment float4 f_display(DisplayVertexOut in                     [[stage_in]],
                          constant SplatDisplayUniforms& D        [[buffer(0)]],
                          texture2d<float, access::sample> image  [[texture(0)]])
{
    float2 cp = (in.position.xy - D.offset) / D.scale;
    if (cp.x < 0.0f || cp.y < 0.0f || cp.x >= D.canvasSize.x || cp.y >= D.canvasSize.y) {
        return splat::f4(0.17f, 0.17f, 0.18f, 1.0f);
    }
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return image.sample(s, cp / D.canvasSize);
}
