// engine.cpp - CPU mirror of Kernels.metal. Keep in step with that file.

#include "engine.h"
#include <algorithm>
#include <cmath>

using namespace splat;

void Engine::init(int width, int height, int surfaceKind, float pxPerMM)
{
    W = width;
    H = height;
    U = SplatUniforms{};
    U.canvasSize = simd_int2{W, H};
    U.surfaceKind = surfaceKind;
    U.pxPerMM = pxPerMM;
    U.surface = SplatDefaultSurface(surfaceKind);
    float3 L = normalize(f3(-0.45f, -0.55f, 0.70f));
    U.light = f4(L, 0.0f);
    for (Tex4* t : {&paper, &base, &surf, &oil, &inkA, &inkB, &moistA, &moistB, &stain}) t->init(W, H);
    brushA.init(SPLAT_BRUSH_RES, SPLAT_BRUSH_RES);
    brushB.init(SPLAT_BRUSH_RES, SPLAT_BRUSH_RES);
    wet = Rect{};
    paperInit();
}

// k_paperInit
void Engine::paperInit()
{
    #pragma omp parallel for schedule(dynamic, 8)
    for (int y = 0; y < H; ++y) {
        for (int x = 0; x < W; ++x) {
            float2 p = f2(float(x) + 0.5f, float(y) + 0.5f);
            PaperSample s = paperSample(U.surfaceKind, p, U.pxPerMM);
            paper.write(f4(s.height, s.absorb, 0.0f, 0.0f), x, y);
            base.write(f4(s.albedo, 1.0f), x, y);
            float4 z = float4(0.0f);
            surf.write(z, x, y); oil.write(z, x, y);
            inkA.write(z, x, y); inkB.write(z, x, y);
            moistA.write(z, x, y); moistB.write(z, x, y);
            stain.write(z, x, y);
        }
    }
}

Rect Engine::dabRect(const std::vector<SplatDab>& dabs, float reach) const
{
    Rect r{W, H, 0, 0};
    for (const SplatDab& d : dabs) {
        r.x0 = std::min(r.x0, int(std::floor(d.pos.x - reach)));
        r.y0 = std::min(r.y0, int(std::floor(d.pos.y - reach)));
        r.x1 = std::max(r.x1, int(std::ceil(d.pos.x + reach)) + 1);
        r.y1 = std::max(r.y1, int(std::ceil(d.pos.y + reach)) + 1);
    }
    r.x0 = std::max(r.x0, 0); r.y0 = std::max(r.y0, 0);
    r.x1 = std::min(r.x1, W); r.y1 = std::min(r.y1, H);
    return r;
}

// k_pencil
void Engine::pencil(const std::vector<SplatDab>& dabs)
{
    if (dabs.empty()) return;
    float reach = U.tool.radius * 1.1f * 4.2f + 2.0f;
    Rect r = dabRect(dabs, reach);
    #pragma omp parallel for schedule(dynamic, 4)
    for (int y = r.y0; y < r.y1; ++y) {
        for (int xx = r.x0; xx < r.x1; ++xx) {
            float2 x = f2(float(xx) + 0.5f, float(y) + 0.5f);
            float4 sf = surf.read(xx, y);
            float4 pa = paper.read(xx, y);
            float4 ol = oil.read(xx, y);
            float cover = paintCoverAt(sf, ol);
            float kSum = 0.0f, bSum = 0.0f;
            for (const SplatDab& d : dabs) {
                float2 rel = x - d.pos;
                if (dot(rel, rel) > reach * reach) continue;
                PencilOut o = pencilDab(x, d, U.tool, pa.x, sf.y, cover, U.surface);
                kSum += o.k;
                bSum += o.burnish;
            }
            if (kSum <= 0.0f && bSum <= 0.0f) continue;
            float2 gb = pencilAccumulate(sf.x, sf.y, kSum, bSum);
            surf.write(f4(gb.x, gb.y, sf.z, sf.w), xx, y);
        }
    }
}

// k_inkDeposit
void Engine::inkDeposit(const std::vector<SplatDab>& dabs)
{
    if (dabs.empty()) return;
    float reach = U.tool.radius * 1.5f + 2.0f;
    Rect r = dabRect(dabs, reach);
    #pragma omp parallel for schedule(dynamic, 4)
    for (int y = r.y0; y < r.y1; ++y) {
        for (int xx = r.x0; xx < r.x1; ++xx) {
            float2 x = f2(float(xx) + 0.5f, float(y) + 0.5f);
            float4 w4 = inkA.read(xx, y);
            float paperH = paper.read(xx, y).x;
            float water = w4.w;
            float3 pig = w4.xyz;
            bool touched = false;
            for (const SplatDab& d : dabs) {
                float2 rel = x - d.pos;
                if (dot(rel, rel) > reach * reach) continue;
                InkDeposit dep = inkBrushDeposit(x, d, U.tool, paperH, water, U.surface);
                if (dep.water > 0.0f) {
                    water += dep.water;
                    pig += dep.pigment;
                    touched = true;
                }
            }
            if (touched) inkA.write(f4(pig, water), xx, y);
        }
    }
    // grow the simulated region
    Rect g = r;
    if (wet.empty()) wet = g;
    else {
        wet.x0 = std::min(wet.x0, g.x0); wet.y0 = std::min(wet.y0, g.y0);
        wet.x1 = std::max(wet.x1, g.x1); wet.y1 = std::max(wet.y1, g.y1);
    }
}

// k_inkSim. The harness simulates the wet bounding box (plus a margin)
// instead of a tile list, and copies B back to A so A stays authoritative.
void Engine::inkSimStep(float dt)
{
    if (wet.empty()) return;
    Rect r{std::max(wet.x0 - 3, 0), std::max(wet.y0 - 3, 0), std::min(wet.x1 + 3, W), std::min(wet.y1 + 3, H)};
    const SplatSurfaceParams S = U.surface;

    auto cellAt = [&](int x, int y, const InkCell& centre) -> InkCell {
        if (!inside(x, y)) return centre;
        return inkCellMake(inkA.read(x, y), moistA.read(x, y).x, paper.read(x, y), surf.read(x, y), oil.read(x, y), S);
    };

    int nx0 = W, ny0 = H, nx1 = 0, ny1 = 0;
    #pragma omp parallel for schedule(dynamic, 4) reduction(min:nx0,ny0) reduction(max:nx1,ny1)
    for (int y = r.y0; y < r.y1; ++y) {
        for (int x = r.x0; x < r.x1; ++x) {
            float4 pa = paper.read(x, y);
            InkCell me = inkCellMake(inkA.read(x, y), moistA.read(x, y).x, pa, surf.read(x, y), oil.read(x, y), S);
            InkCell nl = cellAt(x - 1, y, me);
            InkCell nr = cellAt(x + 1, y, me);
            InkCell nu = cellAt(x, y - 1, me);
            InkCell nd = cellAt(x, y + 1, me);
            auto wetAt = [&](int qx, int qy) -> float {
                if (!inside(qx, qy)) return 1.0f;
                return inkA.read(qx, qy).w > INK_HWET ? 1.0f : 0.0f;
            };
            float farWet = 0.25f * (wetAt(x - 2, y - 2) + wetAt(x + 2, y - 2) + wetAt(x - 2, y + 2) + wetAt(x + 2, y + 2));
            InkStepOut o = inkStep(me, nl, nr, nu, nd, farWet, pa.x, pa.y, S, dt);
            inkB.write(f4(o.p, o.h), x, y);
            moistB.write(f4(o.m, 0.0f, 0.0f, 0.0f), x, y);
            if (o.stainAdd.x + o.stainAdd.y + o.stainAdd.z > 0.0f) {
                float4 st = stain.read(x, y);
                stain.write(f4(st.xyz + o.stainAdd, st.w), x, y);
            }
            if (o.h > 0.0f || o.m > 0.0f) {
                nx0 = std::min(nx0, x); ny0 = std::min(ny0, y);
                nx1 = std::max(nx1, x + 1); ny1 = std::max(ny1, y + 1);
            }
        }
    }
    for (int y = r.y0; y < r.y1; ++y) {
        for (int x = r.x0; x < r.x1; ++x) {
            inkA.write(inkB.read(x, y), x, y);
            moistA.write(moistB.read(x, y), x, y);
        }
    }
    wet = (nx1 > nx0) ? Rect{nx0, ny0, nx1, ny1} : Rect{};
}

// k_oilBrushLoad
void Engine::oilBrushLoad(const SplatDab& first)
{
    for (int y = 0; y < SPLAT_BRUSH_RES; ++y) {
        for (int x = 0; x < SPLAT_BRUSH_RES; ++x) {
            float2 uv = (f2(float(x), float(y)) + 0.5f) / float(SPLAT_BRUSH_RES) * 2.0f - 1.0f;
            brushA.write(oilBrushLoadTexel(uv, U.tool, first.seed), x, y);
        }
    }
}

static OilSide sampleBrush(const Tex4& brush, float2 uv)
{
    float res = float(SPLAT_BRUSH_RES);
    float2 tc = (uv * 0.5f + 0.5f) * res - 0.5f;
    float2 f0 = floor(tc);
    float2 f = tc - f0;
    int2 i0 = toI2(f0);
    float4 acc = float4(0.0f);
    float wsum = 0.0f;
    for (int j = 0; j < 2; ++j) {
        for (int i = 0; i < 2; ++i) {
            int qx = clamp(i0.x + i, 0, SPLAT_BRUSH_RES - 1);
            int qy = clamp(i0.y + j, 0, SPLAT_BRUSH_RES - 1);
            float w = (i == 0 ? 1.0f - f.x : f.x) * (j == 0 ? 1.0f - f.y : f.y);
            float4 t = brush.read(qx, qy);
            acc += f4(t.xyz * t.w, t.w) * w;
            wsum += w;
        }
    }
    OilSide s;
    s.v = acc.w / max(wsum, 1e-6f);
    s.c = acc.w > 1e-6f ? acc.xyz / acc.w : float3(0.0f);
    return s;
}

// k_oilBrush followed by k_oilCanvas, then swap brush buffers.
void Engine::oilDab(const SplatDab& dab)
{
    U.dab = dab;
    const float R = U.tool.radius;
    const float pr = saturate(dab.pressure);

    // --- brush side (reads old canvas, old brush) ---
    #pragma omp parallel for schedule(dynamic, 4)
    for (int gy = 0; gy < SPLAT_BRUSH_RES; ++gy) {
        for (int gx = 0; gx < SPLAT_BRUSH_RES; ++gx) {
            float2 uv = (f2(float(gx), float(gy)) + 0.5f) / float(SPLAT_BRUSH_RES) * 2.0f - 1.0f;
            float4 b = brushA.read(gx, gy);
            OilSide brush; brush.c = b.xyz; brush.v = b.w;
            float2 q = uv / oilFootprint(pr);
            float2 x = oilCanvasPoint(uv, dab, R);
            int2 p = toI2(floor(x));
            if (inside(p.x, p.y)) {
                float4 pa = paper.read(p.x, p.y);
                float4 sf = surf.read(p.x, p.y);
                float4 ol = oil.read(p.x, p.y);
                float k = oilContact(uv, dab, U.tool, pa.x, ol.w + sf.z, brush.v, U.surface);
                if (k > 0.002f) {
                    float4 wt = inkA.read(p.x, p.y);
                    float4 st = stain.read(p.x, p.y);
                    OilBakeOut bk = oilBake(base.read(p.x, p.y).xyz, ol.xyz, st.xyz + wt.xyz, 0.0f);
                    OilSide canvas = oilCanvasForPickup(bk.oil, ol.w, sf.x);
                    brush = oilBrushExchange(k, q, pr, canvas, brush);
                }
            }
            float bristle = oilBristles(uv, U.tool.bristles, dab.seed, 1.0f);
            brush = oilRefill(brush, U.tool.color.xyz, dab.reservoir, bristle);
            brushB.write(f4(brush.c, brush.v), gx, gy);
        }
    }

    // --- canvas side (reads old brush) ---
    float reach = R * 1.42f + 2.0f;
    std::vector<SplatDab> one{dab};
    Rect r = dabRect(one, reach);
    #pragma omp parallel for schedule(dynamic, 4)
    for (int y = r.y0; y < r.y1; ++y) {
        for (int xx = r.x0; xx < r.x1; ++xx) {
            float2 x = f2(float(xx) + 0.5f, float(y) + 0.5f);
            float2 uv = oilLocal(x, dab, R);
            if (abs(uv.x) >= 1.0f || abs(uv.y) >= 1.0f) continue;
            OilSide brush = sampleBrush(brushA, uv);
            float4 pa = paper.read(xx, y);
            float4 sf = surf.read(xx, y);
            float4 ol = oil.read(xx, y);
            float k = oilContact(uv, dab, U.tool, pa.x, ol.w + sf.z, brush.v, U.surface);
            if (k <= 0.002f) continue;
            float2 q = uv / oilFootprint(pr);
            float4 wt = inkA.read(xx, y);
            float4 st = stain.read(xx, y);
            OilBakeOut bk = oilBake(base.read(xx, y).xyz, ol.xyz, st.xyz + wt.xyz, sf.x);
            OilSide canvas; canvas.c = bk.oil; canvas.v = ol.w;
            canvas = oilCanvasExchange(k, q, pr, canvas, brush);
            base.write(f4(bk.base, 1.0f), xx, y);
            oil.write(f4(canvas.c, canvas.v), xx, y);
            surf.write(f4(0.0f, sf.y, sf.z, sf.w), xx, y);
            stain.write(float4(0.0f), xx, y);
            inkA.write(float4(0.0f), xx, y);
        }
    }
    std::swap(brushA, brushB);
}

// k_dryAll
void Engine::dryAll()
{
    #pragma omp parallel for
    for (int y = 0; y < H; ++y) {
        for (int x = 0; x < W; ++x) {
            float4 ol = oil.read(x, y);
            float4 wt = inkA.read(x, y);
            float4 z = float4(0.0f);
            if (ol.w > 0.0f) {
                float4 b = base.read(x, y);
                float4 sf = surf.read(x, y);
                base.write(f4(lerp(b.xyz, ol.xyz, oilCoverage(ol.w)), 1.0f), x, y);
                surf.write(f4(sf.x, sf.y, sf.z + ol.w, sf.w), x, y);
                oil.write(z, x, y);
            }
            if (wt.x + wt.y + wt.z > 0.0f) {
                float4 st = stain.read(x, y);
                stain.write(f4(st.xyz + wt.xyz, st.w), x, y);
            }
            inkA.write(z, x, y); inkB.write(z, x, y);
            moistA.write(z, x, y); moistB.write(z, x, y);
        }
    }
    wet = Rect{};
}

// k_composite (whole canvas)
void Engine::composite(std::vector<uint8_t>& rgb) const
{
    rgb.assign(size_t(W) * H * 3, 0);
    const SplatSurfaceParams S = U.surface;
    auto heights = [&](int x, int y, float& h, float& w) {
        x = clamp(x, 0, W - 1); y = clamp(y, 0, H - 1);
        float4 pa = paper.read(x, y), sf = surf.read(x, y), ol = oil.read(x, y);
        h = heightAt(pa, sf, ol, S);
        w = waterSurfaceAt(pa, sf, ol, inkA.read(x, y), S);
    };
    #pragma omp parallel for schedule(dynamic, 8)
    for (int y = 0; y < H; ++y) {
        for (int x = 0; x < W; ++x) {
            float4 pa = paper.read(x, y), sf = surf.read(x, y), ol = oil.read(x, y), wt = inkA.read(x, y);
            CompositeIn ci;
            ci.base = base.read(x, y).xyz;
            ci.oilC = ol.xyz;
            ci.oilV = ol.w;
            ci.dryH = sf.z;
            ci.graphite = sf.x;
            ci.burnish = sf.y;
            ci.stain = stain.read(x, y).xyz;
            ci.susp = wt.xyz;
            ci.water = wt.w;
            ci.moist = moistA.read(x, y).x;
            ci.paperH = pa.x;
            ci.wc = waterSurfaceAt(pa, sf, ol, wt, S);
            heights(x - 1, y, ci.hl, ci.wl);
            heights(x + 1, y, ci.hr, ci.wr);
            heights(x, y - 1, ci.hu, ci.wu);
            heights(x, y + 1, ci.hd, ci.wd);
            float3 lin = splat::composite(ci, S, U.light.xyz);
            float3 s = linearToSrgb(lin);
            uint h = hash2i(x, y, 7u);
            float dither = (h01(h) + h01(hashU(h)) - 1.0f) / 255.0f;
            s = clamp(s + float3(dither), float3(0.0f), float3(1.0f));
            uint8_t* px = &rgb[(size_t(y) * W + x) * 3];
            px[0] = uint8_t(s.x * 255.0f + 0.5f);
            px[1] = uint8_t(s.y * 255.0f + 0.5f);
            px[2] = uint8_t(s.z * 255.0f + 0.5f);
        }
    }
}
