// engine.cpp - CPU mirror of Kernels.metal. Keep in step with that file.

#include "engine.h"
#include <cstdlib>
#include <algorithm>
#include <cmath>

using namespace splat;

// ---------------------------------------------------------------------------
// Storage emulation and sampling
// ---------------------------------------------------------------------------

static float4 toHalf(float4 v)
{
    return f4(float(_Float16(v.x)), float(_Float16(v.y)), float(_Float16(v.z)), float(_Float16(v.w)));
}

float4 Engine::store16(float4 v, int x, int y, uint32_t salt) const
{
    return toHalf(halfDither(v, hash2i(x, y, frameSeed) + salt));
}

float4 Tex4::sample(float2 uv) const
{
    float2 t = uv * f2(float(w), float(h)) - 0.5f;
    float2 f0 = floor(t);
    float2 f = t - f0;
    int x0 = int(f0.x), y0 = int(f0.y);
    auto at = [&](int x, int y) { return read(clamp(x, 0, w - 1), clamp(y, 0, h - 1)); };
    float4 a = lerp(at(x0, y0), at(x0 + 1, y0), f.x);
    float4 b = lerp(at(x0, y0 + 1), at(x0 + 1, y0 + 1), f.x);
    return lerp(a, b, f.y);
}

static float4 coarseAt(const Tex4& field, int x, int y, int CW, int CH)
{
    float2 uv = (f2(float(x), float(y)) + 0.5f) / (float(SPLAT_INK_COARSE) * f2(float(CW), float(CH)));
    return field.sample(uv);
}

float Engine::moistureAt(int x, int y) const { return saturate(coarseAt(cField, x, y, CW, CH).z); }

// ---------------------------------------------------------------------------
// Setup
// ---------------------------------------------------------------------------

void Engine::init(int width, int height, int surfaceKind, float pxPerMM, float resScale)
{
    W = width;
    H = height;
    CW = (W + SPLAT_INK_COARSE - 1) / SPLAT_INK_COARSE;
    CH = (H + SPLAT_INK_COARSE - 1) / SPLAT_INK_COARSE;
    TX = (W + SPLAT_TILE_SIZE - 1) / SPLAT_TILE_SIZE;
    TY = (H + SPLAT_TILE_SIZE - 1) / SPLAT_TILE_SIZE;
    U = SplatUniforms{};
    U.canvasSize = simd_int2{W, H};
    // The app's pencil: 4B (PencilGrade.defaultHardness). -1 draws the
    // pencil before grades.
    U.tool.hardness = getenv("SPLAT_PENCIL_HARDNESS") ? float(atof(getenv("SPLAT_PENCIL_HARDNESS"))) : 4.0f / 15.0f;
    U.coarseW = CW;
    U.coarseH = CH;
    U.surfaceKind = surfaceKind;
    U.pxPerMM = pxPerMM;
    U.surface = SplatDefaultSurface(surfaceKind);
    U.surface.resScale = resScale;
    float3 L = normalize(f3(-0.45f, -0.55f, 0.70f));
    U.light = f4(L, 0.0f);
    U.tool.paintDensity = 0.5f;
    for (Tex4* t : {&paper, &base, &surf, &oil, &ink, &inkNext, &stain, &lead, &soluble}) t->init(W, H);
    for (Tex4* t : {&cWater, &cPaper, &cField, &cFieldNext}) t->init(CW, CH);
    for (Tex4* t : {&brushA, &brushB, &brushInkA, &brushInkB, &brushLeadA, &brushLeadB}) t->init(SPLAT_BRUSH_RES, SPLAT_BRUSH_RES);
    int n = TX * TY;
    tileState.assign(n, 0);
    freshUntil.assign(n, 0);
    lastStep.assign(n, 0);
    tileDt.assign(n, 0);
    lastSlow = -1e9;
    paperInit();
    canvasClear();
}

// k_canvasClear + k_coarseClear
void Engine::canvasClear()
{
    float4 z = float4(0.0f);
    for (Tex4* t : {&surf, &oil, &ink, &inkNext, &stain, &lead, &soluble}) std::fill(t->d.begin(), t->d.end(), z);
    std::fill(base.d.begin(), base.d.end(), float4(1.0f));
    for (Tex4* t : {&cWater, &cField, &cFieldNext}) std::fill(t->d.begin(), t->d.end(), z);
    std::fill(tileState.begin(), tileState.end(), 0);
    std::fill(freshUntil.begin(), freshUntil.end(), 0.0);
}

// Change the paper under the existing layers (Renderer .surface).
void Engine::setSurface(int surfaceKind)
{
    float scale = U.surface.resScale;
    U.surfaceKind = surfaceKind;
    U.surface = SplatDefaultSurface(surfaceKind);
    U.surface.resScale = scale;
    paperInit();
}

// k_paperInit + k_coarsePaper
void Engine::paperInit()
{
    #pragma omp parallel for schedule(dynamic, 8)
    for (int y = 0; y < H; ++y) {
        for (int x = 0; x < W; ++x) {
            float2 p = f2(float(x) + 0.5f, float(y) + 0.5f) + U.paperOrigin;
            PaperSample s = paperSample(U.surfaceKind, p, U.pxPerMM);
            paper.write(toHalf(f4(s.height, s.absorb, s.shade, s.line)), x, y);
        }
    }
    for (int cy = 0; cy < CH; ++cy) {
        for (int cx = 0; cx < CW; ++cx) {
            float2 sum = float2(0.0f);
            float n = 0.0f;
            for (int j = 0; j < SPLAT_INK_COARSE; ++j) {
                for (int i = 0; i < SPLAT_INK_COARSE; ++i) {
                    int x = cx * SPLAT_INK_COARSE + i, y = cy * SPLAT_INK_COARSE + j;
                    if (!inside(x, y)) continue;
                    sum += paper.read(x, y).xy;
                    n += 1.0f;
                }
            }
            float2 centre = (f2(float(cx), float(cy)) + 0.5f) * float(SPLAT_INK_COARSE) + U.paperOrigin;
            float sizing = paperSizing(U.surfaceKind, centre, U.pxPerMM);
            cPaper.write(toHalf(f4(sum / max(n, 1.0f), sizing, 0.0f)), cx, cy);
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
    // As CanvasTiles.contact: a graded lead is wider under pressure, its
    // edge wanders and soft leads drop crumbs past it.
    float reach = pencilGraded(U.tool) && U.tool.erase <= 0.5f
        ? U.tool.radius * 1.22f * (5.05f * (1.0f + PENCIL_EDGE_WANDER) * sqrt(PENCIL_CRUMB_Q)) + 3.0f
        : U.tool.radius * 5.05f + 2.0f;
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
            if (U.tool.erase > 0.5f) {
                // As k_pencil: the eraser end.
                if (kSum > 0.0f && sf.x > 0.0f)
                    surf.write(toHalf(f4(pencilErase(sf.x, sf.y, kSum, pa.x), sf.y, sf.z, sf.w)), xx, y);
                continue;
            }
            if (kSum <= 0.0f && bSum <= 0.0f) continue;
            float2 gb = pencilAccumulate(sf.x, sf.y, kSum, bSum, pencilCap(U.tool));
            surf.write(toHalf(f4(gb.x, gb.y, sf.z, sf.w)), xx, y);
            float added = gb.x - max(sf.x, 0.0f);
            if (added > 0.0f) {
                lead.write(toHalf(f4(leadMix(lead.read(xx, y).xyz, sf.x, leadDensity(U.tool.color.xyz), added), 0.0f)), xx, y);
                float old = soluble.read(xx, y).x;
                float mixed = solubleMix(old, sf.x, added, U.tool.water > 0.5f ? 1.0f : 0.0f);
                if (mixed != old) soluble.write(toHalf(float4(mixed)), xx, y);
            }
        }
    }
}

// k_inkDeposit
void Engine::inkDeposit(const std::vector<SplatDab>& dabs, double now)
{
    if (dabs.empty()) return;
    ++frameSeed;
    float3 density = inkDensity(U.tool.color.xyz);
    bool sponge = U.tool.kind == SPLAT_TOOL_SPONGE;
    float reach = sponge ? U.tool.radius + 2.0f : U.tool.radius * 1.5f + 2.0f;
    Rect r = dabRect(dabs, reach);
    #pragma omp parallel for schedule(dynamic, 4)
    for (int y = r.y0; y < r.y1; ++y) {
        for (int xx = r.x0; xx < r.x1; ++xx) {
            float2 x = f2(float(xx) + 0.5f, float(y) + 0.5f);
            float4 w4 = ink.read(xx, y);
            if (U.tool.erase > 0.5f && !sponge) {
                // As k_inkDeposit: the brush eraser.
                float keep = 1.0f;
                for (const SplatDab& d : dabs) {
                    float2 rel = x - d.pos;
                    if (dot(rel, rel) > reach * reach) continue;
                    keep *= inkEraseKeep(x, d, U.tool, U.surface);
                }
                if (keep >= 1.0f) continue;
                float4 st = stain.read(xx, y);
                if (st.x + st.y + st.z + st.w > 0.0f) stain.write(store16(st * keep, xx, y, 7), xx, y);
                if (w4.w > 0.0f || w4.x + w4.y + w4.z > 0.0f) ink.write(store16(w4 * keep, xx, y, 0), xx, y);
                continue;
            }
            if (sponge) {
                // As k_inkDeposit: the sponge lifts wet ink out of the
                // paper into the film, then drinks.
                // On the mixing tray it takes nothing.
                if (U.surface.tray > 0.5f || w4.w <= INK_SPONGE_WALL) continue;
                float4 left = w4;
                float4 st = stain.read(xx, y);
                bool lifted = false;
                for (const SplatDab& d : dabs) {
                    float lift = spongeScrub(x, d, U.tool, U.surface, left.w);
                    if (lift > 0.0f) {
                        float3 up = max(st.xyz, float3(0.0f)) * lift;
                        st = f4(st.xyz - up, st.w * (1.0f - lift));
                        left = f4(left.xyz + up, left.w);
                        lifted = true;
                    }
                    left = inkSponge(x, d, U.tool, U.surface, left);
                }
                if (lifted) stain.write(store16(st, xx, y, 7), xx, y);
                if (lifted || left.w < w4.w) ink.write(store16(left, xx, y, 0), xx, y);
                continue;
            }
            if (inkLiquid(U.tool) <= 0.0f) {
                // As k_inkDeposit: an empty, dry ink brush blots.
                float4 left = w4;
                for (const SplatDab& d : dabs) left = inkBlot(inkBrushContact(x, d, U.tool, U.surface), d.dt, left);
                if (left.w < w4.w) ink.write(store16(left, xx, y, 0), xx, y);
                continue;
            }
            float paperH = paper.read(xx, y).x;
            float water = w4.w;
            float addedPigment = 0.0f, pressed = 0.0f;
            for (const SplatDab& d : dabs) {
                float2 rel = x - d.pos;
                if (dot(rel, rel) > reach * reach) continue;
                InkDeposit dep = inkBrushDeposit(x, d, U.tool, paperH, water, U.surface);
                water += dep.water;
                addedPigment += dep.pigment;
                pressed += dep.stain;
            }
            // As k_inkDeposit: on the mixing tray a full pool overflows.
            float keep = U.surface.tray > 0.5f ? inkTrayKeep(water, U.tool.water) : 1.0f;
            if (addedPigment > 0.0f || water > w4.w) {
                ink.write(store16(f4((w4.xyz + density * addedPigment) * keep, water * keep), xx, y, 0), xx, y);
            }
            // As k_inkDeposit: ink poured into standing water stirs the
            // puddle, but not a stroke's own trail on paper it wetted itself.
            bool mayStir = !stirTiles.empty() && stirTiles[size_t(tileOf(xx, y))];
            if (mayStir && inkStirs(w4, water - w4.w, addedPigment)) {
                int qx = xx / SPLAT_INK_COARSE, qy = y / SPLAT_INK_COARSE;
                float4 f = cField.read(qx, qy);
                if (f.w < 1.0f) cField.write(f4(f.xyz, 1.0f), qx, qy);
            }
            float body = inkScatter(U.tool.color.xyz) * (addedPigment + pressed);
            if (pressed > 0.0f || body > 0.0f) {
                float4 st = stain.read(xx, y);
                float3 add = density * pressed;
                stain.write(store16(f4(st.xyz + add, (st.w + body) * keep), xx, y, 7), xx, y);
                // As k_inkDeposit: pressed marks are fixed.
                float4 ld = lead.read(xx, y);
                if (ld.w > 0.0f) {
                    float before = st.x + st.y + st.z, after = before + add.x + add.y + add.z;
                    lead.write(toHalf(f4(ld.xyz, after > 0.0f ? ld.w * before / after : 0.0f)), xx, y);
                }
            }
        }
    }
    for (int ty = r.y0 / SPLAT_TILE_SIZE; ty <= (r.y1 - 1) / SPLAT_TILE_SIZE && !r.empty(); ++ty)
        for (int tx = r.x0 / SPLAT_TILE_SIZE; tx <= (r.x1 - 1) / SPLAT_TILE_SIZE; ++tx)
            markFresh(ty * TX + tx, now);
}

// ---------------------------------------------------------------------------
// Ink passes (k_inkFine + k_inkCopy, k_inkCoarse + k_coarseCopy)
// ---------------------------------------------------------------------------

void Engine::inkFine(const std::vector<int>& tiles, std::vector<uint8_t>& flags)
{
    ++frameSeed;
    flags.assign(tiles.size(), 0);
    const SplatSurfaceParams S = U.surface;
    constexpr int side = SPLAT_TILE_SIZE + 2;
    #pragma omp parallel for schedule(dynamic, 1)
    for (int ti = 0; ti < int(tiles.size()); ++ti) {
        int tile = tiles[size_t(ti)];
        int ox = (tile % TX) * SPLAT_TILE_SIZE, oy = (tile / TX) * SPLAT_TILE_SIZE;
        InkFine cells[side * side];
        for (int i = 0; i < side * side; ++i) {
            int qx = ox + i % side - 1, qy = oy + i / side - 1;
            bool in = inside(qx, qy);
            int rx = clamp(qx, 0, W - 1), ry = clamp(qy, 0, H - 1);
            float dt = in ? tileDt[size_t(tileOf(rx, ry))] : 0.0f;
            float fib = inkFibre(f2(float(rx), float(ry)) + U.paperOrigin, S.resScale);
            cells[i] = inkFineMake(ink.read(rx, ry), paper.read(rx, ry), surf.read(rx, ry), oil.read(rx, ry),
                                   coarseAt(cField, rx, ry, CW, CH), dt, fib, S);
        }
        // As k_inkFine: eddy stream function at each cache cell's bottom-right corner.
        constexpr int cside = side - 1;
        float corner[cside * cside];
        for (int k = 0; k < cside * cside; ++k) {
            int cx = k % cside, cy = k / cside, j = cy * side + cx;
            float2 x = f2(float(ox + cx), float(oy + cy)) + U.paperOrigin;
            corner[k] = inkSwirlCorner(x, cells[j], cells[j + 1],
                                       cells[j + side], cells[j + side + 1], U.time, S);
        }
        uint8_t bits = 0;
        float4 reduced[side * side];
        for (int i = 0; i < side * side; ++i) reduced[i] = float4(0.0f);
        for (int ly = 0; ly < SPLAT_TILE_SIZE; ++ly) {
            for (int lx = 0; lx < SPLAT_TILE_SIZE; ++lx) {
                int x = ox + lx, y = oy + ly;
                if (!inside(x, y)) continue;
                int i = (ly + 1) * side + lx + 1;
                InkFine me = cells[i], l = cells[i - 1], r = cells[i + 1], up = cells[i - side], dn = cells[i + side];
                int k = (ly + 1) * cside + lx + 1;
                me.sw = f2(corner[k] - corner[k - cside], corner[k - 1] - corner[k]);
                l.sw.x = corner[k - 1] - corner[k - 1 - cside];
                up.sw.y = corner[k - cside - 1] - corner[k - cside];
                InkFlux fl = inkFaceFlux(me, l, f2(-1.0f, 0.0f), S);
                InkFlux fr = inkFaceFlux(me, r, f2(1.0f, 0.0f), S);
                InkFlux fu = inkFaceFlux(me, up, f2(0.0f, -1.0f), S);
                InkFlux fd = inkFaceFlux(me, dn, f2(0.0f, 1.0f), S);
                // As k_inkFine: the wet front also crosses the diagonals
                // (SPLAT_DIAGONAL overrides their weight, for tuning).
                static const float diagonal = getenv("SPLAT_DIAGONAL") ? float(atof(getenv("SPLAT_DIAGONAL"))) : INK_DIAGONAL;
                InkFlux g0 = inkDiagonalFlux(me, cells[i - side - 1], diagonal, S);
                InkFlux g1 = inkDiagonalFlux(me, cells[i - side + 1], diagonal, S);
                InkFlux g2 = inkDiagonalFlux(me, cells[i + side - 1], diagonal, S);
                InkFlux g3 = inkDiagonalFlux(me, cells[i + side + 1], diagonal, S);
                float moved = std::abs(fl.w) + std::abs(fr.w) + std::abs(fu.w) + std::abs(fd.w)
                            + std::abs(g0.w) + std::abs(g1.w) + std::abs(g2.w) + std::abs(g3.w);
                float h = me.h - (fl.w + fr.w + fu.w + fd.w) - (g0.w + g1.w + g2.w + g3.w);
                float3 pig = me.p - (fl.p + fr.p + fu.p + fd.p) - (g0.p + g1.p + g2.p + g3.p);
                float shallow = min(min(l.h, r.h), min(up.h, dn.h));
                float sizing = coarseAt(cPaper, x, y, CW, CH).z;
                float4 st = h > 0.0f ? stain.read(x, y) : float4(0.0f);
                float4 ld = h > 0.0f ? lead.read(x, y) : float4(0.0f);
                InkLocalOut o = inkLocal(h, pig, st.xyz, ld.w, shallow, me.grain, me.pore, me.m, sizing, S, me.dt);
                float4 ol = oil.read(x, y);
                float4 sf = surf.read(x, y);
                if (o.h > INK_HWET && sf.x > 0.0f) {
                    float share = soluble.read(x, y).x;
                    if (share > 0.0f) {
                        float3 colour = h > 0.0f ? ld.xyz : lead.read(x, y).xyz;
                        SolubleOut so = pencilDissolve(sf.x, share, colour, o.h, paintCoverAt(sf, ol), me.dt);
                        if (so.g != sf.x) {
                            o.p += so.pigment;
                            sf.x = so.g;
                            surf.write(toHalf(sf), x, y);
                            soluble.write(toHalf(float4(so.share)), x, y);
                        }
                    }
                }
                if (ol.w > 0.0f && o.h > 0.0f) {
                    InkIntoPaint ip = inkIntoPaint(ol.xyz, ol.w, o.p, me.dt);
                    o.p = ip.p;
                    oil.write(f4(ip.paint, ol.w), x, y);
                }
                inkNext.write(store16(f4(o.p, o.h), x, y, 0), x, y);
                if (o.stainAdd.x != 0.0f || o.stainAdd.y != 0.0f || o.stainAdd.z != 0.0f) {
                    if (h <= 0.0f) st = stain.read(x, y);
                    stain.write(store16(f4(max(st.xyz + o.stainAdd, float3(0.0f)), st.w), x, y, 7), x, y);
                }
                if (h > 0.0f && o.open != ld.w) lead.write(toHalf(f4(ld.xyz, o.open)), x, y);
                if (o.h > 0.0f) bits |= SPLAT_TILE_WET | SPLAT_TILE_CHANGED;
                bool carried = me.h > 0.0f && length(me.u) > INK_FLOWING * S.resScale;
                bool advanced = me.h <= INK_HWET && o.h > INK_HWET;
                bool stirred = inkStirred(me, l, r, up, dn, S) || inkUnlevel(me, l, r, up, dn);
                if (carried || advanced || stirred) bits |= SPLAT_TILE_FLOWING;
                if (me.h > 0.0f || moved > 0.0f) bits |= SPLAT_TILE_CHANGED;
                reduced[i] = f4(o.h, o.h > 0.0f ? 1.0f : 0.0f, o.absorbed, ol.w + sf.z);
            }
        }
        constexpr int blocks = SPLAT_TILE_SIZE / SPLAT_INK_COARSE;
        for (int by = 0; by < blocks; ++by) {
            for (int bx = 0; bx < blocks; ++bx) {
                float4 sum = float4(0.0f);
                for (int y = 0; y < SPLAT_INK_COARSE; ++y)
                    for (int x = 0; x < SPLAT_INK_COARSE; ++x)
                        sum += reduced[(by * SPLAT_INK_COARSE + y + 1) * side + bx * SPLAT_INK_COARSE + x + 1];
                int cx = ox / SPLAT_INK_COARSE + bx, cy = oy / SPLAT_INK_COARSE + by;
                if (cx < CW && cy < CH)
                    cWater.write(toHalf(sum / float(SPLAT_INK_COARSE * SPLAT_INK_COARSE)), cx, cy);
            }
        }
        flags[size_t(ti)] = bits;
    }
    // k_inkCopy
    for (int tile : tiles) {
        int ox = (tile % TX) * SPLAT_TILE_SIZE, oy = (tile / TX) * SPLAT_TILE_SIZE;
        for (int y = oy; y < std::min(oy + SPLAT_TILE_SIZE, H); ++y)
            for (int x = ox; x < std::min(ox + SPLAT_TILE_SIZE, W); ++x)
                ink.write(inkNext.read(x, y), x, y);
    }
    fineTileSteps += long(tiles.size());
}

void Engine::inkCoarse(const std::vector<int>& tiles, const std::vector<bool>& fineRan, std::vector<uint8_t>& flags)
{
    ++frameSeed;
    flags.assign(tiles.size(), 0);
    const SplatSurfaceParams S = U.surface;
    auto cell = [&](int qx, int qy) {
        InkCoarse c; c.h = 0; c.frac = 0; c.head = 0;
        if (qx < 0 || qy < 0 || qx >= CW || qy >= CH) return c;
        int fx = clamp(qx * SPLAT_INK_COARSE, 0, W - 1), fy = clamp(qy * SPLAT_INK_COARSE, 0, H - 1);
        if (tileDt[size_t(tileOf(fx, fy))] <= 0.0f) return c;
        return inkCoarseMake(cWater.read(qx, qy), cPaper.read(qx, qy), S);
    };
    auto moistAt = [&](int qx, int qy, float fallback) {
        if (qx < 0 || qy < 0 || qx >= CW || qy >= CH) return fallback;
        return cField.read(qx, qy).z;
    };
    constexpr int blocks = SPLAT_TILE_SIZE / SPLAT_INK_COARSE;
    for (size_t ti = 0; ti < tiles.size(); ++ti) {
        int tile = tiles[ti];
        int ox = (tile % TX) * SPLAT_TILE_SIZE, oy = (tile / TX) * SPLAT_TILE_SIZE;
        float dt = tileDt[size_t(tile)];
        for (int by = 0; by < blocks; ++by) {
            for (int bx = 0; bx < blocks; ++bx) {
                int qx = ox / SPLAT_INK_COARSE + bx, qy = oy / SPLAT_INK_COARSE + by;
                if (qx >= CW || qy >= CH) continue;
                float4 w = cWater.read(qx, qy);
                float4 cp = cPaper.read(qx, qy);
                InkCoarse me = inkCoarseMake(w, cp, S);
                float vl = inkCoarseFace(cell(qx - 1, qy), me, S);
                float vr = inkCoarseFace(me, cell(qx + 1, qy), S);
                float vu = inkCoarseFace(cell(qx, qy - 1), me, S);
                float vd = inkCoarseFace(me, cell(qx, qy + 1), S);
                float2 u = me.frac > 0.0f ? f2(0.5f * (vl + vr), 0.5f * (vu + vd)) : float2(0.0f);
                float m = cField.read(qx, qy).z;
                float m2 = inkMoisture(m, moistAt(qx - 1, qy, m), moistAt(qx + 1, qy, m), moistAt(qx, qy - 1, m),
                                       moistAt(qx, qy + 1, m), fineRan[ti] ? w.z : 0.0f, me.frac > 0.0f, cp.y, S, dt);
                auto stirAt = [&](int ax, int ay) {
                    return (ax < 0 || ay < 0 || ax >= CW || ay >= CH) ? 0.0f : cField.read(ax, ay).w;
                };
                float stir = inkStirNext(cField.read(qx, qy).w, stirAt(qx - 1, qy), stirAt(qx + 1, qy),
                                         stirAt(qx, qy - 1), stirAt(qx, qy + 1), me.frac > 0.0f, me.h, dt);
                cFieldNext.write(toHalf(halfDither(f4(u, m2, stir), hash2i(qx, qy, frameSeed + 11U))), qx, qy);
                if (m2 > 0.0f) flags[ti] = SPLAT_TILE_MOIST;
            }
        }
    }
    // k_coarseCopy
    for (int tile : tiles) {
        int ox = (tile % TX) * SPLAT_TILE_SIZE, oy = (tile / TX) * SPLAT_TILE_SIZE;
        for (int by = 0; by < blocks; ++by)
            for (int bx = 0; bx < blocks; ++bx) {
                int qx = ox / SPLAT_INK_COARSE + bx, qy = oy / SPLAT_INK_COARSE + by;
                if (qx < CW && qy < CH) cField.write(cFieldNext.read(qx, qy), qx, qy);
            }
    }
    coarseTileSteps += long(tiles.size());
}

// ---------------------------------------------------------------------------
// Scheduling (mirror of InkScheduler, without feedback latency)
// ---------------------------------------------------------------------------

void Engine::markFresh(int tile, double now)
{
    freshUntil[size_t(tile)] = std::max(freshUntil[size_t(tile)], now + 0.45);
}

bool Engine::inkActive() const
{
    for (size_t t = 0; t < tileState.size(); ++t)
        if (tileState[t] != 0 || freshUntil[t] > 0) return true;
    return false;
}

static void halo(const Engine& e, int t, std::vector<uint8_t>& set)
{
    int x = t % e.TX, y = t / e.TX;
    for (int j = std::max(0, y - 1); j <= std::min(e.TY - 1, y + 1); ++j)
        for (int i = std::max(0, x - 1); i <= std::min(e.TX - 1, x + 1); ++i) set[size_t(j * e.TX + i)] = 1;
}

std::vector<uint8_t> Engine::trackedWithHalo(double now) const
{
    std::vector<uint8_t> set(tileState.size(), 0);
    for (size_t t = 0; t < tileState.size(); ++t)
        if (tileState[t] != 0 || now < freshUntil[t]) halo(*this, int(t), set);
    return set;
}

void Engine::inkFrame(double now)
{
    U.time = float(now);   // as Renderer: document seconds (eddies turn over with it)
    const double slowInterval = 0.1, maxFast = 1.0 / 30, maxSlow = 0.25;
    size_t n = tileState.size();
    std::vector<uint8_t> fast(n, 0), wet(n, 0);
    std::vector<int> damp;
    for (size_t t = 0; t < n; ++t) {
        bool fresh = now < freshUntil[t];
        if (fresh || (tileState[t] & SPLAT_TILE_FLOWING)) halo(*this, int(t), fast);
        if (fresh || (tileState[t] & SPLAT_TILE_WET)) halo(*this, int(t), wet);
        if (tileState[t] & SPLAT_TILE_MOIST) damp.push_back(int(t));
    }
    bool fastDue = now - lastFast >= 1.0 / 60 - 0.001;
    if (fastDue) lastFast = now;
    else std::fill(fast.begin(), fast.end(), 0);
    bool slowDue = fastDue && now - lastSlow >= slowInterval;
    std::vector<int> fine, coarseOnly;
    std::fill(tileDt.begin(), tileDt.end(), 0.0f);
    auto dtFor = [&](size_t t, double cap) {
        double step = lastStep[t] > 0 ? std::min(std::max(now - lastStep[t], 0.0), cap) : 1.0 / 60;
        lastStep[t] = now;
        return float(step);
    };
    for (size_t t = 0; t < n; ++t) if (fast[t]) { fine.push_back(int(t)); tileDt[t] = dtFor(t, maxFast); }
    if (slowDue) {
        lastSlow = now;
        for (size_t t = 0; t < n; ++t)
            if (wet[t] && !fast[t]) { fine.push_back(int(t)); tileDt[t] = dtFor(t, maxSlow); }
        for (int t : damp)
            if (!wet[size_t(t)] && !fast[size_t(t)]) { coarseOnly.push_back(t); tileDt[size_t(t)] = dtFor(size_t(t), maxSlow); }
    }
    // Work proxy: the previous solver stepped (and recomposited) every tile
    // holding water, moisture or fresh ink, plus a halo, 60 times a second.
    if (proxyClock < 0) proxyClock = now;
    while (proxyClock + 1.0 / 60 <= now + 1e-9) {
        proxyClock += 1.0 / 60;
        std::vector<uint8_t> old(n, 0);
        for (size_t t = 0; t < n; ++t)
            if (tileState[t] != 0 || now < freshUntil[t]) halo(*this, int(t), old);
        for (uint8_t v : old) oldSolverTiles += v;
    }
    // Composites, as Renderer schedules them: tiles stepped fast are
    // recomposited on every other fast step (the union of both steps' sets),
    // settled tiles once per slow step. Direct dab edits are not counted.
    long fastCount = long(std::count(fast.begin(), fast.end(), uint8_t(1)));
    if (compositeLater.size() != n) compositeLater.assign(n, 0);
    if (fastCount > 0) compositeDue = !compositeDue;
    if (compositeDue) {
        for (size_t t = 0; t < n; ++t) {
            if (fast[t] || compositeLater[t]) ++compositeTiles;
            compositeLater[t] = 0;
        }
    } else {
        for (size_t t = 0; t < n; ++t) if (fast[t]) compositeLater[t] = 1;
    }
    if (slowDue) compositeTiles += long(fine.size() + coarseOnly.size()) - fastCount;
    if (fine.empty() && coarseOnly.empty()) return;
    std::vector<uint8_t> fineFlags, coarseFlags;
    if (!fine.empty()) inkFine(fine, fineFlags);
    std::vector<int> coarse = fine;
    coarse.insert(coarse.end(), coarseOnly.begin(), coarseOnly.end());
    std::vector<bool> ran(coarse.size(), false);
    for (size_t i = 0; i < fine.size(); ++i) ran[i] = true;
    inkCoarse(coarse, ran, coarseFlags);
    const uint8_t surfaceBits = SPLAT_TILE_WET | SPLAT_TILE_FLOWING;
    for (size_t i = 0; i < fine.size(); ++i) {
        size_t t = size_t(fine[i]);
        tileState[t] = uint8_t((tileState[t] & ~surfaceBits) | (fineFlags[i] & surfaceBits));
    }
    for (size_t i = 0; i < coarse.size(); ++i) {
        size_t t = size_t(coarse[i]);
        tileState[t] = uint8_t((tileState[t] & ~SPLAT_TILE_MOIST) | (coarseFlags[i] & SPLAT_TILE_MOIST));
    }
    for (size_t t = 0; t < n; ++t) if (freshUntil[t] > 0 && freshUntil[t] <= now) freshUntil[t] = 0;
}

void Engine::inkSimStep(float dt)
{
    size_t n = tileState.size();
    std::vector<uint8_t> set(n, 0);
    for (size_t t = 0; t < n; ++t)
        if (tileState[t] != 0 || freshUntil[t] > 0) halo(*this, int(t), set);
    std::vector<int> tiles;
    std::fill(tileDt.begin(), tileDt.end(), 0.0f);
    for (size_t t = 0; t < n; ++t) if (set[t]) { tiles.push_back(int(t)); tileDt[t] = dt; }
    if (tiles.empty()) return;
    std::vector<uint8_t> fineFlags, coarseFlags;
    inkFine(tiles, fineFlags);
    inkCoarse(tiles, std::vector<bool>(tiles.size(), true), coarseFlags);
    for (size_t i = 0; i < tiles.size(); ++i) {
        size_t t = size_t(tiles[i]);
        tileState[t] = uint8_t((fineFlags[i] & (SPLAT_TILE_WET | SPLAT_TILE_FLOWING)) | (coarseFlags[i] & SPLAT_TILE_MOIST));
        freshUntil[t] = 0;   // the reference mode treats every listed tile alike
    }
}

// ---------------------------------------------------------------------------
// Brushes that trade paint (and wet ink) with the canvas
// ---------------------------------------------------------------------------

// k_oilBrushLoad. Ink mode: no paint, the tip full of the brush's own liquid.
void Engine::oilBrushLoad(const SplatDab& first, float load, int mode)
{
    SplatToolParams T = U.tool;
    T.load = load;
    for (int y = 0; y < SPLAT_BRUSH_RES; ++y) {
        for (int x = 0; x < SPLAT_BRUSH_RES; ++x) {
            float2 uv = (f2(float(x), float(y)) + 0.5f) / float(SPLAT_BRUSH_RES) * 2.0f - 1.0f;
            brushLeadA.write(float4(0.0f), x, y);
            if (mode == SPLAT_EXCHANGE_SPONGE) {
                brushA.write(float4(0.0f), x, y);
                brushInkA.write(float4(0.0f), x, y);
            } else if (mode == SPLAT_EXCHANGE_INK) {
                brushA.write(float4(0.0f), x, y);
                brushInkA.write(toHalf(inkBrushLoadTexel(U.tool, first.reservoir)), x, y);
            } else {
                brushA.write(oilBrushLoadTexel(uv, T, first.seed), x, y);
                brushInkA.write(float4(0.0f), x, y);
            }
        }
    }
    oilCarriesInk = false;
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

static float4 sampleBrushInk(const Tex4& brush, float2 uv)
{
    float res = float(SPLAT_BRUSH_RES);
    float2 tc = (uv * 0.5f + 0.5f) * res - 0.5f;
    float2 f0 = floor(tc);
    float2 f = tc - f0;
    int2 i0 = toI2(f0);
    float4 acc = float4(0.0f);
    for (int j = 0; j < 2; ++j) {
        for (int i = 0; i < 2; ++i) {
            int qx = clamp(i0.x + i, 0, SPLAT_BRUSH_RES - 1);
            int qy = clamp(i0.y + j, 0, SPLAT_BRUSH_RES - 1);
            float w = (i == 0 ? 1.0f - f.x : f.x) * (j == 0 ? 1.0f - f.y : f.y);
            acc += brush.read(qx, qy) * w;
        }
    }
    return acc;
}

// k_oilBrush followed by k_oilCanvas, then swap brush buffers.
// k_solvent
void Engine::solventDab(const SplatDab& dab)
{
    U.dab = dab;
    const float R = U.tool.radius;
    Rect r = dabRect({dab}, R * 1.42f + 3.0f);
    #pragma omp parallel for schedule(dynamic, 4)
    for (int y = r.y0; y < r.y1; ++y) {
        for (int xx = r.x0; xx < r.x1; ++xx) {
            float2 x = f2(float(xx) + 0.5f, float(y) + 0.5f);
            float2 uv = oilLocal(x, dab, R);
            if (std::abs(uv.x) >= 1.0f || std::abs(uv.y) >= 1.0f) continue;
            float4 sf = surf.read(xx, y);
            float4 ol = oil.read(xx, y);
            float4 bs = base.read(xx, y);
            if (ol.w <= 0.0f && sf.z <= 0.0f && bs.w >= 1.0f) continue;
            float w = solventWork(x, uv, dab, U.tool, paper.read(xx, y).x, ol.w + sf.z, U.surface);
            if (w <= 0.0f) continue;
            SolventOut o = solventLift(w, bs, ol, sf.z);
            base.write(toHalf(o.base), xx, y);
            oil.write(o.oil, xx, y);
            surf.write(toHalf(f4(sf.x, sf.y, o.dryH, sf.w)), xx, y);
        }
    }
}

void Engine::brushDab(const SplatDab& dab, int mode, double now)
{
    ++frameSeed;
    U.dab = dab;
    const bool oilMode = mode == SPLAT_EXCHANGE_OIL;
    const bool spongeMode = mode == SPLAT_EXCHANGE_SPONGE;
    const float R = U.tool.radius;
    const float pr = saturate(dab.pressure);

    // --- brush side (reads old canvas, old brush) ---
    #pragma omp parallel for schedule(dynamic, 4)
    for (int gy = 0; gy < SPLAT_BRUSH_RES; ++gy) {
        for (int gx = 0; gx < SPLAT_BRUSH_RES; ++gx) {
            float2 uv = (f2(float(gx), float(gy)) + 0.5f) / float(SPLAT_BRUSH_RES) * 2.0f - 1.0f;
            float4 b = brushA.read(gx, gy);
            OilSide brush; brush.c = b.xyz; brush.v = b.w;
            float4 carried = brushInkA.read(gx, gy);
            float4 carriedLead = brushLeadA.read(gx, gy);
            float2 q = uv / oilFootprint(pr);
            float2 x = oilCanvasPoint(uv, dab, R);
            int2 p = toI2(floor(x));
            if (spongeMode) {
                // As k_oilBrush: the sponge smears and smudges, no refill.
                if (inside(p.x, p.y)) {
                    float bear = spongeBear(x, dab, U.tool);
                    float k = bear > 0.0f ? bear * spongeFace(x, dab, U.tool, U.surface) : 0.0f;
                    if (bear > 0.002f) {
                        float4 ol = oil.read(p.x, p.y);
                        if (k > 0.002f && (ol.w > 0.0f || brush.v > 0.0f)) {
                            OilBakeOut bk = oilBake(base.read(p.x, p.y), ol.xyz, stain.read(p.x, p.y), 0.0f, float3(0.0f));
                            OilSide canvas = oilCanvasForPickup(bk.oil, ol.w, 0.0f, float3(0.0f));
                            float2 qs = uv * (R / inkSpongeRadius(pr, U.tool));
                            brush = oilBrushExchange(k * SPONGE_OIL_WORK, qs, pr, canvas, brush);
                        }
                        carried = spongeInkWork(k, ink.read(p.x, p.y), carried).brush;
                        if (ol.w <= 0.0f) {
                            float4 ld = lead.read(p.x, p.y);
                            carriedLead = spongeLeadWork(spongeLeadContact(bear, k),
                                                         f4(ld.xyz, surf.read(p.x, p.y).x), carriedLead).brush;
                        }
                    }
                }
                brushB.write(f4(brush.c, brush.v), gx, gy);
                brushInkB.write(toHalf(carried), gx, gy);
                brushLeadB.write(toHalf(carriedLead), gx, gy);
                continue;
            }
            if (inside(p.x, p.y)) {
                float4 pa = paper.read(p.x, p.y);
                float4 sf = surf.read(p.x, p.y);
                float4 ol = oil.read(p.x, p.y);
                float k = oilMode ? oilContact(uv, dab, U.tool, pa.x, ol.w + sf.z, brush.v, U.surface)
                                  : inkBrushContact(x, dab, U.tool, U.surface);
                float body = oilMode ? 0.0f : inkBrushBody(x, dab, U.tool, U.surface);
                if (max(k, body) > 0.002f) {
                    if (k > 0.002f && (oilMode || ol.w > 0.0f || brush.v > 0.0f)) {
                        OilBakeOut bk = oilBake(base.read(p.x, p.y), ol.xyz, stain.read(p.x, p.y), 0.0f, float3(0.0f));
                        OilSide canvas = oilCanvasForPickup(bk.oil, ol.w, sf.x, lead.read(p.x, p.y).xyz);
                        brush = oilBrushExchange(k, q, pr, canvas, brush);
                    }
                    if (oilMode) {
                        carried = brushInkExchange(k, ink.read(p.x, p.y), carried).brush;
                        if (brush.v > 0.0f) {
                            float share = saturate(k * 0.12f);
                            brush.c = inkTint(brush.c, brush.v, carried.xyz * share);
                            carried = f4(carried.xyz * (1.0f - share), carried.w);
                        }
                    } else {
                        // As k_oilBrush: soluble pencil dissolves into the film the brush works.
                        float4 here = ink.read(p.x, p.y);
                        float work = 1.0f;
                        if (sf.x > 0.0f) {
                            float share = soluble.read(p.x, p.y).x;
                            SolubleOut so = pencilBrushDissolve(max(k, body), sf.x, share,
                                                                lead.read(p.x, p.y).xyz, U.tool, paintCoverAt(sf, ol));
                            here = f4(here.xyz + so.pigment, here.w);
                            work = solubleBrushWork(share, U.tool);
                        }
                        carried = inkBrushWork(k * work, body * work, here, carried, U.tool).brush;
                    }
                }
            }
            if (oilMode) {
                float bristle = oilBristles(uv, U.tool.bristles, dab.seed, 1.0f, dab.travel / max(U.tool.radius, 1.0f));
                brush = oilRefill(brush, U.tool.color.xyz, dab.reservoir, bristle);
            } else {
                carried = inkBrushFlush(carried, U.tool, dab.reservoir);
            }
            brushB.write(f4(brush.c, brush.v), gx, gy);
            brushInkB.write(toHalf(carried), gx, gy);
            brushLeadB.write(toHalf(carriedLead), gx, gy);
        }
    }

    // --- canvas side (reads old brush) ---
    float reach = R * 1.42f + 3.0f;
    std::vector<SplatDab> one{dab};
    Rect r = dabRect(one, reach);
    bool touchedWet = false;
    #pragma omp parallel for schedule(dynamic, 4) reduction(||:touchedWet)
    for (int y = r.y0; y < r.y1; ++y) {
        for (int xx = r.x0; xx < r.x1; ++xx) {
            float2 x = f2(float(xx) + 0.5f, float(y) + 0.5f);
            float2 uv = oilLocal(x, dab, R);
            if (abs(uv.x) >= 1.0f || abs(uv.y) >= 1.0f) continue;
            OilSide brush = sampleBrush(brushA, uv);
            float4 pa = paper.read(xx, y);
            float4 sf = surf.read(xx, y);
            float4 ol = oil.read(xx, y);
            float bear = spongeMode ? spongeBear(x, dab, U.tool) : 0.0f;
            float k = spongeMode ? (bear > 0.0f ? bear * spongeFace(x, dab, U.tool, U.surface) : 0.0f)
                    : oilMode ? oilContact(uv, dab, U.tool, pa.x, ol.w + sf.z, brush.v, U.surface)
                              : inkBrushContact(x, dab, U.tool, U.surface);
            float body = oilMode || spongeMode ? 0.0f : inkBrushBody(x, dab, U.tool, U.surface);
            if (max(max(k, body), bear) <= 0.002f) continue;
            float2 q = spongeMode ? uv * (R / inkSpongeRadius(pr, U.tool)) : uv / oilFootprint(pr);
            float4 wet = ink.read(xx, y);
            float4 st = stain.read(xx, y);
            float4 ld = lead.read(xx, y);
            if (wet.w > 0.0f) touchedWet = true;
            if (spongeMode) {
                wet = spongeInkWork(k, wet, sampleBrushInk(brushInkA, uv)).canvas;
                bool smudged = false;
                if (ol.w <= 0.0f) {
                    float4 carriedLead = sampleBrushInk(brushLeadA, uv);
                    if (sf.x > 0.0f || carriedLead.w > 0.0f) {
                        LeadPair lp = spongeLeadWork(spongeLeadContact(bear, k), f4(ld.xyz, sf.x), carriedLead);
                        sf.x = lp.canvas.w;
                        ld = f4(lp.canvas.xyz, ld.w);
                        smudged = true;
                    }
                }
                if (ol.w <= 0.0f && brush.v <= 0.0f) {
                    if (smudged) {
                        surf.write(sf, xx, y);
                        lead.write(toHalf(ld), xx, y);
                    }
                    ink.write(store16(wet, xx, y, 0), xx, y);
                    continue;
                }
            } else if (!oilMode) {
                // As k_oilCanvas: soluble pencil under the brush dissolves at once.
                float work = 1.0f;
                if (sf.x > 0.0f) {
                    float old = soluble.read(xx, y).x;
                    work = solubleBrushWork(old, U.tool);
                    SolubleOut so = pencilBrushDissolve(max(k, body), sf.x, old, ld.xyz, U.tool, paintCoverAt(sf, ol));
                    if (so.g != sf.x) {
                        wet = f4(wet.xyz + so.pigment, wet.w);
                        sf.x = so.g;
                        surf.write(toHalf(sf), xx, y);
                        soluble.write(toHalf(float4(so.share)), xx, y);
                    }
                }
                float share = inkLiftShare(k, moistureAt(xx, y), wet.w, U.tool, U.surface);
                float3 lifted = max(st.xyz, float3(0.0f)) * share;
                bool lift = share > 0.0f && lifted.x + lifted.y + lifted.z + st.w > 0.0f;
                if (lift) {
                    st = f4(st.xyz - lifted, st.w * (1.0f - share));
                    wet = f4(wet.xyz + lifted, wet.w);
                }
                wet = inkBrushWork(k * work, body * work, wet, sampleBrushInk(brushInkA, uv), U.tool).canvas;
                if ((ol.w <= 0.0f && brush.v <= 0.0f) || k <= 0.002f) {
                    if (lift) stain.write(store16(st, xx, y, 7), xx, y);
                    ink.write(store16(wet, xx, y, 0), xx, y);
                    continue;
                }
            }
            OilBakeOut bk = oilBake(base.read(xx, y), ol.xyz, st, sf.x, ld.xyz);
            OilSide canvas; canvas.c = bk.oil; canvas.v = ol.w;
            float before = canvas.v;
            canvas = oilCanvasExchange(spongeMode ? k * SPONGE_OIL_WORK : k, q, pr, canvas, brush);
            if (oilMode) wet = brushInkExchange(k, wet, sampleBrushInk(brushInkA, uv)).canvas;
            float laid = max(canvas.v - before, 0.0f);
            if (canvas.v > 0.0f && wet.x + wet.y + wet.z > 0.0f) {
                float share = saturate(laid * 3.0f);
                canvas.c = inkTint(canvas.c, canvas.v, wet.xyz * share);
                wet = wet * (1.0f - share);
            }
            float relief = oilMode ? oilReliefMix(sf.w, oilReliefOf(U.tool.paintDensity), laid, canvas.v + sf.z)
                                   : sf.w;
            base.write(toHalf(bk.base), xx, y);
            oil.write(f4(canvas.c, canvas.v), xx, y);
            surf.write(f4(0.0f, sf.y, sf.z, relief), xx, y);
            stain.write(float4(0.0f), xx, y);
            ink.write(store16(wet, xx, y, 0), xx, y);
        }
    }
    std::swap(brushA, brushB);
    std::swap(brushInkA, brushInkB);
    std::swap(brushLeadA, brushLeadB);
    // Mirror of Renderer: a paint stroke that has touched wet ink keeps the
    // ink passes running where it goes; an ink brush always does.
    if (touchedWet) oilCarriesInk = true;
    if ((oilCarriesInk || !oilMode) && !r.empty())
        for (int ty = r.y0 / SPLAT_TILE_SIZE; ty <= (r.y1 - 1) / SPLAT_TILE_SIZE; ++ty)
            for (int tx = r.x0 / SPLAT_TILE_SIZE; tx <= (r.x1 - 1) / SPLAT_TILE_SIZE; ++tx)
                markFresh(ty * TX + tx, now);
}

// k_dryAll + k_coarseClear
void Engine::dryAll(bool inkOnly)
{
    #pragma omp parallel for
    for (int y = 0; y < H; ++y) {
        for (int x = 0; x < W; ++x) {
            float4 ol = oil.read(x, y);
            float4 wt = ink.read(x, y);
            float4 z = float4(0.0f);
            if (ol.w > 0.0f && !inkOnly) {
                float4 b = base.read(x, y);
                float4 sf = surf.read(x, y);
                float cov = oilCoverage(ol.w);
                base.write(toHalf(f4(lerp(b.xyz, ol.xyz, cov), b.w * (1.0f - cov))), x, y);
                surf.write(f4(sf.x, sf.y, sf.z + ol.w, sf.w), x, y);
                oil.write(z, x, y);
            }
            if (wt.x + wt.y + wt.z > 0.0f) {
                float4 st = stain.read(x, y);
                stain.write(toHalf(f4(st.xyz + wt.xyz, st.w)), x, y);
            }
            ink.write(z, x, y); inkNext.write(z, x, y);
            float4 ld = lead.read(x, y);
            if (ld.w != 0.0f) lead.write(f4(ld.xyz, 0.0f), x, y);
        }
    }
    for (Tex4* t : {&cWater, &cField, &cFieldNext}) std::fill(t->d.begin(), t->d.end(), float4(0.0f));
    std::fill(tileState.begin(), tileState.end(), 0);
    std::fill(freshUntil.begin(), freshUntil.end(), 0.0);
}

// k_composite over the whole canvas. clear = SPLAT_COMPOSITE_CLEAR,
// paperOnly = SPLAT_COMPOSITE_PAPER (every layer read as just cleared).
void Engine::compositeRGBA(std::vector<uint8_t>& rgba, bool clear, bool paperOnly) const
{
    rgba.assign(size_t(W) * H * 4, 0);
    const SplatSurfaceParams S = U.surface;
    const float4 zero(0.0f);
    auto heights = [&](int x, int y, float& h, float& w) {
        x = clamp(x, 0, W - 1); y = clamp(y, 0, H - 1);
        float4 pa = paper.read(x, y);
        float4 sf = paperOnly ? zero : surf.read(x, y), ol = paperOnly ? zero : oil.read(x, y);
        if (clear) pa.x = 0.5f;
        h = heightAt(pa, sf, ol, S);
        w = waterSurfaceAt(pa, sf, ol, paperOnly ? zero : ink.read(x, y), S);
    };
    #pragma omp parallel for schedule(dynamic, 8)
    for (int y = 0; y < H; ++y) {
        for (int x = 0; x < W; ++x) {
            float4 pa = paper.read(x, y);
            float4 sf = paperOnly ? zero : surf.read(x, y), ol = paperOnly ? zero : oil.read(x, y);
            float4 wt = paperOnly ? zero : ink.read(x, y);
            if (clear) pa.x = 0.5f;
            CompositeIn ci;
            ci.base = paperOnly ? float4(1.0f) : base.read(x, y);
            ci.paper = clear ? float3(1.0f) : paperAlbedo(U.surfaceKind, pa.z, pa.w);
            ci.lead = paperOnly ? float3(0.0f) : lead.read(x, y).xyz;
            ci.oilC = ol.xyz;
            ci.oilV = ol.w;
            ci.dryH = sf.z;
            ci.graphite = sf.x;
            ci.burnish = sf.y;
            float4 inkStain = paperOnly ? zero : stain.read(x, y);
            ci.stain = inkStain.xyz;
            ci.body = inkStain.w;
            ci.susp = wt.xyz;
            ci.water = wt.w;
            ci.moist = paperOnly ? 0.0f : moistureAt(x, y);
            ci.paperH = pa.x;
            ci.wc = waterSurfaceAt(pa, sf, ol, wt, S);
            heights(x - 1, y, ci.hl, ci.wl);
            heights(x + 1, y, ci.hr, ci.wr);
            heights(x, y - 1, ci.hu, ci.wu);
            heights(x, y + 1, ci.hd, ci.wd);
            float4 lit = splat::composite(ci, S, U.light.xyz);
            float3 s = linearToSrgb(lit.xyz);
            uint h = hash2i(x, y, 7u);
            float dither = clear ? 0.0f : (h01(h) + h01(hashU(h)) - 1.0f) / 255.0f;
            s = clamp(s + float3(dither), float3(0.0f), float3(1.0f));
            uint8_t* px = &rgba[(size_t(y) * W + x) * 4];
            px[0] = uint8_t(s.x * 255.0f + 0.5f);
            px[1] = uint8_t(s.y * 255.0f + 0.5f);
            px[2] = uint8_t(s.z * 255.0f + 0.5f);
            px[3] = uint8_t((clear ? saturate(lit.w) : 1.0f) * 255.0f + 0.5f);
        }
    }
}

void Engine::moveMarks(int dx, int dy)
{
    dryAll();
    struct Layer { Tex4* t; float4 cleared; };
    for (Layer l : {Layer{&base, float4(1.0f)}, Layer{&surf, float4(0.0f)}, Layer{&stain, float4(0.0f)},
                    Layer{&lead, float4(0.0f)}, Layer{&soluble, float4(0.0f)}}) {
        Tex4 copy = *l.t;
        for (int y = 0; y < H; ++y)
            for (int x = 0; x < W; ++x) {
                int qx = x - dx, qy = y - dy;
                bool inside = qx >= 0 && qy >= 0 && qx < W && qy < H;
                l.t->write(inside ? copy.read(qx, qy) : l.cleared, x, y);
            }
    }
}

// Bilinear fetch, zero past the edges (address::clamp_to_zero).
static float4 sampleZero(const Tex4& t, float2 uv)
{
    float2 q = uv * f2(float(t.w), float(t.h)) - 0.5f;
    float2 f0 = floor(q);
    float2 f = q - f0;
    int x0 = int(f0.x), y0 = int(f0.y);
    auto at = [&](int x, int y) { return x < 0 || y < 0 || x >= t.w || y >= t.h ? float4(0.0f) : t.read(x, y); };
    float4 a = lerp(at(x0, y0), at(x0 + 1, y0), f.x);
    float4 b = lerp(at(x0, y0 + 1), at(x0 + 1, y0 + 1), f.x);
    return lerp(a, b, f.y);
}

int Engine::liftPiece(const Tex4& mask, int x0, int y0, PieceTex& piece, bool wetPaint)
{
    dryAll(wetPaint);
    int w = mask.w, h = mask.h, count = 0;
    for (Tex4* t : {&piece.base, &piece.surf, &piece.stain, &piece.lead, &piece.oil}) t->init(w, h);
    piece.P.origin.x = x0; piece.P.origin.y = y0;
    piece.P.size = f2(float(w), float(h));
    piece.P.image = 0;
    for (int j = 0; j < h; ++j)
        for (int i = 0; i < w; ++i) {
            int x = x0 + i, y = y0 + j;
            float m = inside(x, y) ? saturate(mask.read(i, j).x) : 0.0f;
            if (m <= 0.0f) continue;
            float4 b = base.read(x, y), sf = surf.read(x, y), st = stain.read(x, y), ld = lead.read(x, y);
            float4 ol = oil.read(x, y);
            float sol = soluble.read(x, y).x;
            splat::Piece p = splat::pieceLift(b, sf, st, ld, sol, ol, m);
            piece.base.write(p.base, i, j);
            piece.surf.write(p.surf, i, j);
            piece.stain.write(p.stain, i, j);
            piece.lead.write(p.lead, i, j);
            piece.oil.write(p.oil, i, j);
            if (m > 0.5f && splat::pieceHides(p) > 0.02f) ++count;
            float k = 1.0f - m;
            base.write(f4(lerp(b.xyz, float3(1.0f), m), b.w + (1.0f - b.w) * m), x, y);
            surf.write(sf * k, x, y);
            stain.write(st * k, x, y);
            lead.write(ld * k, x, y);
            soluble.write(f4(sol * k, 0.0f, 0.0f, 0.0f), x, y);
            if (ol.w > 0.0f) oil.write(f4(ol.xyz, ol.w * k), x, y);
        }
    return count;
}

void Engine::pieceFromImage(const Tex4& rgba, PieceTex& piece) const
{
    for (Tex4* t : {&piece.base, &piece.surf, &piece.stain, &piece.lead, &piece.oil}) t->init(rgba.w, rgba.h);
    piece.P.size = f2(float(rgba.w), float(rgba.h));
    piece.P.image = 1;
    for (int j = 0; j < rgba.h; ++j)
        for (int i = 0; i < rgba.w; ++i) piece.base.write(splat::pieceImageBase(rgba.read(i, j)), i, j);
}

void Engine::pieceMapping(PieceTex& piece, float2 center, float scale, float rotation)
{
    float c = std::cos(rotation) / scale, s = std::sin(rotation) / scale;
    piece.P.center = center;
    piece.P.axisX = f2(c, s);
    piece.P.axisY = f2(-s, c);
    piece.P.taps = std::min(4, std::max(1, int(std::ceil(1.0f / scale - 0.01f))));
}

void Engine::placePiece(const PieceTex& piece, bool wetPaint)
{
    dryAll(wetPaint);
    const SplatPieceUniforms& P = piece.P;
    int n = std::min(std::max(P.taps, 1), 4);
    float margin = 0.5f * splat::length(P.axisX) + 1.5f;
    for (int y = 0; y < H; ++y)
        for (int x = 0; x < W; ++x) {
            float2 cp = f2(float(x), float(y)) + 0.5f;
            float2 dc = cp - P.center;
            float2 qc = f2(splat::dot(P.axisX, dc), splat::dot(P.axisY, dc)) + P.size * 0.5f;
            splat::PieceCopies copies = splat::pieceCopiesAt(qc, P.size, P.stepX, P.stepY, P.grid,
                                                             margin + P.warp + P.jitterReach);
            bool read = false;
            splat::PieceCanvas o{};
            for (int ky = copies.lo.y; ky <= copies.hi.y; ++ky)
                for (int kx = copies.lo.x; kx <= copies.hi.x; ++kx) {
                    float2 woff = P.warp > 0.0f ? piece.W.offset[splat::pieceCopyIndex(kx, ky, P.grid)] : f2(0.0f, 0.0f);
                    float2 shift = splat::pieceCopyShift(kx, ky, P.stepX, P.stepY, woff);
                    float3 jit = splat::pieceCopyJitter(kx, ky, P.jitter);
                    float2 qk = splat::pieceCopyLocal(qc - shift, P.size, jit);
                    float reach = margin / jit.z;
                    if (qk.x < -reach || qk.y < -reach || qk.x > P.size.x + reach || qk.y > P.size.y + reach) continue;
                    splat::Piece acc{};
                    for (int j = 0; j < n; ++j)
                        for (int i = 0; i < n; ++i) {
                            float2 off = (f2(float(i), float(j)) + 0.5f) / float(n) - 0.5f;
                            float2 d = cp + off - P.center;
                            float2 q = f2(splat::dot(P.axisX, d), splat::dot(P.axisY, d)) + P.size * 0.5f - shift;
                            q = splat::pieceCopyLocal(q, P.size, jit);
                            float2 uv = q / P.size;
                            acc.base += sampleZero(piece.base, uv);
                            if (P.image == 0) {
                                acc.surf += sampleZero(piece.surf, uv);
                                acc.stain += sampleZero(piece.stain, uv);
                                acc.lead += sampleZero(piece.lead, uv);
                                acc.oil += sampleZero(piece.oil, uv);
                            }
                        }
                    float k = 1.0f / float(n * n);
                    acc.base *= k; acc.surf *= k; acc.stain *= k; acc.lead *= k; acc.oil *= k;
                    acc = splat::pieceAdjusted(acc, P.hue, P.tint);
                    if (splat::pieceIsEmpty(acc)) continue;
                    if (!read) {
                        o = splat::PieceCanvas{base.read(x, y), surf.read(x, y), stain.read(x, y), lead.read(x, y),
                                               soluble.read(x, y).x, oil.read(x, y)};
                        read = true;
                    }
                    o = splat::piecePlace(o, acc);
                }
            if (!read) continue;
            base.write(o.base, x, y);
            surf.write(o.surf, x, y);
            stain.write(o.stain, x, y);
            lead.write(o.lead, x, y);
            soluble.write(f4(o.soluble, 0.0f, 0.0f, 0.0f), x, y);
            oil.write(o.oil, x, y);
        }
}

void Engine::movePreview(int dx, int dy, std::vector<uint8_t>& rgb) const
{
    std::vector<uint8_t> under, marks;
    compositeRGBA(under, false, true);
    compositeRGBA(marks, true);
    rgb.assign(size_t(W) * H * 3, 0);
    for (int y = 0; y < H; ++y)
        for (int x = 0; x < W; ++x) {
            const uint8_t* u = &under[(size_t(y) * W + x) * 4];
            uint8_t* o = &rgb[(size_t(y) * W + x) * 3];
            int qx = x - dx, qy = y - dy;
            if (qx < 0 || qy < 0 || qx >= W || qy >= H) { for (int c = 0; c < 3; ++c) o[c] = u[c]; continue; }
            const uint8_t* m = &marks[(size_t(qy) * W + qx) * 4];
            float a = m[3] / 255.0f;
            for (int c = 0; c < 3; ++c) {
                float uu = u[c] / 255.0f, mm = m[c] / 255.0f;
                float v = uu * mm + (mm - uu * mm) * a;
                o[c] = uint8_t(std::min(std::max(v, 0.0f), 1.0f) * 255.0f + 0.5f);
            }
        }
}

void Engine::composite(std::vector<uint8_t>& rgb) const
{
    std::vector<uint8_t> rgba;
    compositeRGBA(rgba, false);
    rgb.resize(size_t(W) * H * 3);
    for (size_t i = 0; i < size_t(W) * H; ++i)
        for (int c = 0; c < 3; ++c) rgb[i * 3 + c] = rgba[i * 4 + c];
}

// Same conversion as ImageExport.whiteToAlpha (Swift).
void Engine::compositeClear(std::vector<uint8_t>& rgba) const
{
    compositeRGBA(rgba, true);
    for (size_t i = 0; i < size_t(W) * H; ++i) {
        uint8_t* px = &rgba[i * 4];
        int a = std::max(int(px[3]), 255 - std::min(int(px[0]), std::min(int(px[1]), int(px[2]))));
        int lift = 255 - a;
        for (int c = 0; c < 3; ++c) px[c] = uint8_t(std::max(int(px[c]) - lift, 0));
        px[3] = uint8_t(a);
    }
}

// k_stamp. The face is sampled as Metal's clamp_to_zero sampler does.
void Engine::stamp(const Tex4& face, const SplatStampUniforms& S)
{
    auto sampleZero = [&](float2 uv) {
        float2 t = uv * f2(float(face.w), float(face.h)) - 0.5f;
        float2 f0 = floor(t);
        float2 f = t - f0;
        int x0 = int(f0.x), y0 = int(f0.y);
        auto at = [&](int x, int y) { return (x < 0 || y < 0 || x >= face.w || y >= face.h) ? 0.0f : face.read(x, y).x; };
        float a = at(x0, y0) + (at(x0 + 1, y0) - at(x0, y0)) * f.x;
        float b = at(x0, y0 + 1) + (at(x0 + 1, y0 + 1) - at(x0, y0 + 1)) * f.x;
        return a + (b - a) * f.y;
    };
    #pragma omp parallel for schedule(dynamic, 8)
    for (int y = 0; y < H; ++y)
        for (int x = 0; x < W; ++x) {
            float2 cp = f2(float(x), float(y)) + 0.5f;
            float2 d = cp - S.center;
            float2 q = f2(splat::dot(S.axisX, d), splat::dot(S.axisY, d)) + S.size * 0.5f;
            float reach = 3.0f * S.faceScale;
            if (q.x < -reach || q.y < -reach || q.x > S.size.x + reach || q.y > S.size.y + reach) continue;
            float2 uv = q / S.size;
            float2 px = f2(splat::length(S.axisX), splat::length(S.axisY)) / S.size * 0.25f;
            float fc = 0.25f * (sampleZero(uv + f2(-px.x, -px.y)) + sampleZero(uv + f2(px.x, -px.y))
                              + sampleZero(uv + f2(-px.x, px.y)) + sampleZero(uv + f2(px.x, px.y)));
            float2 r = f2(2.5f, 2.5f) * S.faceScale / S.size;
            float nearF = 0.0f;
            for (int k = 0; k < 8; ++k) {
                float a = float(k) * 0.785398f;
                nearF += sampleZero(uv + f2(std::cos(a) * r.x, std::sin(a) * r.y));
            }
            nearF = 0.5f * fc + 0.5f * nearF / 8.0f;
            if (fc <= 0.0f && nearF <= 0.0f) continue;
            float4 pa = paper.read(x, y);
            splat::StampInk ink = splat::stampPrint(fc, nearF, uv, cp / S.refScale, pa.x, U.surface.tooth,
                                                    S.ink, S.tilt, S.seed);
            if (ink.cover <= 0.0f) continue;
            float k = ink.cover * ink.strength;
            float4 st = stain.read(x, y);
            stain.write(splat::roundHalf(f4(st.x + S.density.x * k, st.y + S.density.y * k,
                                            st.z + S.density.z * k, st.w + S.density.w * k)), x, y);
        }
}
