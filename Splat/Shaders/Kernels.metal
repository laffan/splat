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

static inline int2 tilePixel(uint packed, uint2 tid)
{
    int tx = int(packed & 0x7FFFu);
    int ty = int((packed >> 16) & 0x7FFFu);
    return splat::i2(tx * SPLAT_TILE_SIZE + int(tid.x), ty * SPLAT_TILE_SIZE + int(tid.y));
}

static inline uint tileIndexOf(int2 p, constant SplatUniforms& U)
{
    int tilesX = (U.canvasSize.x + SPLAT_TILE_SIZE - 1) / SPLAT_TILE_SIZE;
    return uint((p.y / SPLAT_TILE_SIZE) * tilesX + p.x / SPLAT_TILE_SIZE);
}

// Coarse ink field at a fine pixel centre, bilinear (normalised coordinates).
static inline float4 coarseAt(texture2d<float, access::sample> field, int2 p, constant SplatUniforms& U)
{
    constexpr sampler bilinear(filter::linear, address::clamp_to_edge);
    float2 uv = (splat::toF2(p) + 0.5f) / (float(SPLAT_INK_COARSE) * splat::toF2(splat::i2(U.coarseW, U.coarseH)));
    return field.sample(bilinear, uv);
}

// Per-pixel random stream for unbiased half-float rounding.
static inline uint ditherSeed(int2 p, constant SplatUniforms& U)
{
    return splat::hash2i(p.x, p.y, uint(U.seed * 16777216.0f));
}

// ---------------------------------------------------------------------------
// Generate the paper. The other layers are independent of it, so the
// surface can change under existing work. Dispatched over the whole canvas.
// ---------------------------------------------------------------------------
kernel void k_paperInit(constant SplatUniforms& U          [[buffer(BUF_UNIFORMS)]],
                        texture2d<float, access::write> paper  [[texture(TEX_PAPER)]],
                        uint2 gid [[thread_position_in_grid]])
{
    int2 p = splat::toI2(gid);
    if (!insideCanvas(p, U)) return;
    // Paper is generated in sheet coordinates, so a cropped or rescaled
    // canvas shows the same fibres and sizing at the same physical size.
    float2 x = splat::toF2(p) + 0.5f + U.paperOrigin;
    splat::PaperSample s = splat::paperSample(U.surfaceKind, x, U.pxPerMM);
    // The settings' pattern opacity.
    s.line *= 1.0f - saturate(U.patternFade);
    paper.write(splat::f4(s.height, s.absorb, s.shade, s.line), gid);
}

// New canvas: clear every layer above the paper. Whole canvas.
kernel void k_canvasClear(constant SplatUniforms& U          [[buffer(BUF_UNIFORMS)]],
                          texture2d<float, access::write> base   [[texture(TEX_BASE)]],
                          texture2d<float, access::write> surf   [[texture(TEX_SURF)]],
                          texture2d<float, access::write> oil    [[texture(TEX_OIL)]],
                          texture2d<float, access::write> inkA   [[texture(TEX_INK)]],
                          texture2d<float, access::write> inkB   [[texture(TEX_INK_NEXT)]],
                          texture2d<float, access::write> stain  [[texture(TEX_STAIN)]],
                          texture2d<float, access::write> lead   [[texture(TEX_LEAD)]],
                          texture2d<float, access::write> soluble [[texture(TEX_SOLUBLE)]],
                          uint2 gid [[thread_position_in_grid]])
{
    if (!insideCanvas(splat::toI2(gid), U)) return;
    float4 zero = float4(0.0f);
    soluble.write(zero, gid);
    base.write(float4(1.0f), gid);
    surf.write(zero, gid);
    oil.write(zero, gid);
    inkA.write(zero, gid);
    inkB.write(zero, gid);
    stain.write(zero, gid);
    lead.write(zero, gid);
}

// ---------------------------------------------------------------------------
// Coarse ink grid: paper means and sizing. Dispatched over the coarse grid
// after k_paperInit.
// ---------------------------------------------------------------------------
kernel void k_coarsePaper(constant SplatUniforms& U                [[buffer(BUF_UNIFORMS)]],
                          texture2d<float, access::read> paper      [[texture(TEX_PAPER)]],
                          texture2d<float, access::write> cpaper    [[texture(TEX_CPAPER)]],
                          uint2 gid [[thread_position_in_grid]])
{
    if (int(gid.x) >= U.coarseW || int(gid.y) >= U.coarseH) return;
    float2 sum = float2(0.0f);
    float n = 0.0f;
    for (int j = 0; j < SPLAT_INK_COARSE; ++j) {
        for (int i = 0; i < SPLAT_INK_COARSE; ++i) {
            int2 q = splat::toI2(gid) * SPLAT_INK_COARSE + splat::i2(i, j);
            if (!insideCanvas(q, U)) continue;
            sum += paper.read(splat::toU2(q)).xy;
            n += 1.0f;
        }
    }
    float2 centre = (splat::toF2(gid) + 0.5f) * float(SPLAT_INK_COARSE) + U.paperOrigin;
    float sizing = splat::paperSizing(U.surfaceKind, centre, U.pxPerMM);
    cpaper.write(splat::f4(sum / max(n, 1.0f), sizing, 0.0f), gid);
}

// New canvas or Dry: empty the coarse fields (fibre moisture and flow).
kernel void k_coarseClear(constant SplatUniforms& U                [[buffer(BUF_UNIFORMS)]],
                          texture2d<float, access::write> cwater    [[texture(TEX_CWATER)]],
                          texture2d<float, access::write> field     [[texture(TEX_CFIELD)]],
                          texture2d<float, access::write> fieldNext [[texture(TEX_CFIELD_NEXT)]],
                          uint2 gid [[thread_position_in_grid]])
{
    if (int(gid.x) >= U.coarseW || int(gid.y) >= U.coarseH) return;
    float4 zero = float4(0.0f);
    cwater.write(zero, gid);
    field.write(zero, gid);
    fieldNext.write(zero, gid);
}

// ---------------------------------------------------------------------------
// Graphite: one threadgroup per touched tile. Each tile carries a bit
// mask selecting the dabs whose contact bounds overlap that tile.
// ---------------------------------------------------------------------------
kernel void k_pencil(constant SplatUniforms& U               [[buffer(BUF_UNIFORMS)]],
                     device const SplatDab* dabs              [[buffer(BUF_DABS)]],
                     device const uint2* bins                 [[buffer(BUF_TILES)]],
                     texture2d<float, access::read> paper     [[texture(TEX_PAPER)]],
                     texture2d<float, access::read> oil       [[texture(TEX_OIL)]],
                     texture2d<float, access::read_write> surf [[texture(TEX_SURF)]],
                     texture2d<float, access::read_write> lead [[texture(TEX_LEAD)]],
                     texture2d<float, access::read_write> soluble [[texture(TEX_SOLUBLE)]],
                     uint2 tg [[threadgroup_position_in_grid]],
                     uint2 tid [[thread_position_in_threadgroup]])
{
    uint2 bin = bins[tg.x];
    int2 p = tilePixel(bin.x, tid);
    if (!insideCanvas(p, U)) return;
    uint2 c = splat::toU2(p);
    float2 x = splat::toF2(p) + 0.5f;

    float4 sf = surf.read(c);
    float4 pa = paper.read(c);
    float4 ol = oil.read(c);
    float cover = splat::paintCoverAt(sf, ol);

    float kSum = 0.0f;
    float bSum = 0.0f;
    for (uint mask = bin.y; mask != 0; mask &= mask - 1u) {
        SplatDab d = dabs[ctz(mask)];
        splat::PencilOut o = splat::pencilDab(x, d, U.tool, pa.x, sf.y, cover, U.surface);
        kSum += o.k;
        bSum += o.burnish;
    }
    if (U.tool.erase > 0.5f) {
        // The eraser end: takes graphite in the lead's own grain.
        if (kSum <= 0.0f || sf.x <= 0.0f) return;
        surf.write(splat::f4(splat::pencilErase(sf.x, sf.y, kSum, pa.x), sf.y, sf.z, sf.w), c);
        return;
    }
    if (kSum <= 0.0f && bSum <= 0.0f) return;
    float2 gb = splat::pencilAccumulate(sf.x, sf.y, kSum, bSum, splat::pencilCap(U.tool));
    surf.write(splat::f4(gb.x, gb.y, sf.z, sf.w), c);
    float added = gb.x - max(sf.x, 0.0f);
    if (added > 0.0f) {
        float3 d = splat::leadMix(lead.read(c).xyz, sf.x, splat::leadDensity(U.tool.color.xyz), added);
        lead.write(splat::f4(d, 0.0f), c);
        // Water-soluble leads (tool.water = 1) mark their share as soluble;
        // ordinary ones dilute what is there.
        float old = soluble.read(c).x;
        float mixed = splat::solubleMix(old, sf.x, added, U.tool.water > 0.5f ? 1.0f : 0.0f);
        if (mixed != old) soluble.write(float4(mixed), c);
    }
}

// ---------------------------------------------------------------------------
// Ink brush: accumulate each tile's dabs in stroke order into the
// current wet film, including film laid by previous dabs in this batch.
// ---------------------------------------------------------------------------
kernel void k_inkDeposit(constant SplatUniforms& U                [[buffer(BUF_UNIFORMS)]],
                         device const SplatDab* dabs               [[buffer(BUF_DABS)]],
                         device const uint2* bins                  [[buffer(BUF_TILES)]],
                         texture2d<float, access::read> paper      [[texture(TEX_PAPER)]],
                         texture2d<float, access::read_write> ink  [[texture(TEX_INK)]],
                         texture2d<float, access::read_write> stain [[texture(TEX_STAIN)]],
                         texture2d<float, access::read_write> lead [[texture(TEX_LEAD)]],
                         texture2d<float, access::read_write> field [[texture(TEX_CFIELD)]],
                         uint2 tg [[threadgroup_position_in_grid]],
                         uint2 tid [[thread_position_in_threadgroup]])
{
    uint2 bin = bins[tg.x];
    int2 p = tilePixel(bin.x, tid);
    if (!insideCanvas(p, U)) return;
    uint2 c = splat::toU2(p);
    float2 x = splat::toF2(p) + 0.5f;

    float4 wet = ink.read(c);
    if (U.tool.erase > 0.5f) {
        // The brush eraser: takes dried and wet ink under its nib.
        float keep = 1.0f;
        for (uint mask = bin.y; mask != 0; mask &= mask - 1u) {
            keep *= splat::inkEraseKeep(x, dabs[ctz(mask)], U.tool, U.surface);
        }
        if (keep >= 1.0f) return;
        float4 st = stain.read(c);
        if (st.x + st.y + st.z + st.w > 0.0f) stain.write(splat::halfDither(st * keep, ditherSeed(p, U) + 7U), c);
        if (wet.w > 0.0f || wet.x + wet.y + wet.z > 0.0f) ink.write(splat::halfDither(wet * keep, ditherSeed(p, U)), c);
        return;
    }
    if (U.tool.kind == SPLAT_TOOL_SPONGE) {
        // The sponge only takes: its walls lift wet ink out of the paper
        // into the film, and it drinks the water and the pigment in it.
        // On the mixing tray it takes nothing: it only smears and mixes
        // (the exchange that follows).
        if (U.surface.tray > 0.5f || wet.w <= splat::INK_SPONGE_WALL) return;
        float4 left = wet;
        float4 st = stain.read(c);
        bool lifted = false;
        for (uint mask = bin.y; mask != 0; mask &= mask - 1u) {
            SplatDab d = dabs[ctz(mask)];
            float lift = splat::spongeScrub(x, d, U.tool, U.surface, left.w);
            if (lift > 0.0f) {
                float3 up = max(st.xyz, float3(0.0f)) * lift;
                st = splat::f4(st.xyz - up, st.w * (1.0f - lift));
                left = splat::f4(left.xyz + up, left.w);
                lifted = true;
            }
            left = splat::inkSponge(x, d, U.tool, U.surface, left);
        }
        if (lifted) stain.write(splat::halfDither(st, ditherSeed(p, U) + 7U), c);
        if (lifted || left.w < wet.w) ink.write(splat::halfDither(left, ditherSeed(p, U)), c);
        return;
    }
    if (splat::inkLiquid(U.tool) <= 0.0f) {
        // An empty, dry ink brush blots: it takes up wet ink under its nib.
        float4 left = wet;
        for (uint mask = bin.y; mask != 0; mask &= mask - 1u) {
            SplatDab d = dabs[ctz(mask)];
            left = splat::inkBlot(splat::inkBrushContact(x, d, U.tool, U.surface), d.dt, left);
        }
        if (left.w < wet.w) ink.write(splat::halfDither(left, ditherSeed(p, U)), c);
        return;
    }
    float paperH = paper.read(c).x;
    float water = wet.w;
    float addedPigment = 0.0f;
    float pressed = 0.0f;
    for (uint mask = bin.y; mask != 0; mask &= mask - 1u) {
        SplatDab d = dabs[ctz(mask)];
        splat::InkDeposit dep = splat::inkBrushDeposit(x, d, U.tool, paperH, water, U.surface);
        water += dep.water;
        addedPigment += dep.pigment;
        pressed += dep.stain;
    }
    float3 density = splat::inkDensity(U.tool.color.xyz);
    // A light ink's scattering pigment stays where the brush lays it.
    float body = splat::inkScatter(U.tool.color.xyz) * (addedPigment + pressed);
    uint seed = ditherSeed(p, U);
    // On the mixing tray a full pool overflows, mix and all.
    float keep = U.surface.tray > 0.5f ? splat::inkTrayKeep(water, U.tool.water) : 1.0f;
    if (addedPigment > 0.0f || water > wet.w) {
        float3 pigment = (wet.xyz + density * addedPigment) * keep;
        ink.write(splat::halfDither(splat::f4(pigment, water * keep), seed), c);
    }
    // Ink poured into standing water stirs the puddle (every pixel of a
    // coarse cell that writes, writes the same value), but only in tiles
    // that were wet when the stroke began (bit 31 of the packed tile): a
    // stroke does not stir its own trail on paper it wetted itself.
    if ((bin.x & 0x80000000u) != 0u && splat::inkStirs(wet, water - wet.w, addedPigment)) {
        uint2 cq = c / uint(SPLAT_INK_COARSE);
        float4 f = field.read(cq);
        if (f.w < 1.0f) field.write(splat::f4(f.xyz, 1.0f), cq);
    }
    if (pressed > 0.0f || body > 0.0f) {
        float4 st = stain.read(c);
        float3 add = density * pressed;
        stain.write(splat::halfDither(splat::f4(st.xyz + add, (st.w + body) * keep), seed + 7U), c);
        // Hairs press their marks into the fibres: fixed, unlike a drying edge.
        float4 ld = lead.read(c);
        if (ld.w > 0.0f) {
            float before = st.x + st.y + st.z;
            float after = before + add.x + add.y + add.z;
            lead.write(splat::f4(ld.xyz, after > 0.0f ? ld.w * before / after : 0.0f), c);
        }
    }
}

// ---------------------------------------------------------------------------
// Ink, fine pass: transport + local drying for one 16 x 16 tile per
// threadgroup, reading TEX_INK and writing TEX_INK_NEXT (copied back by
// k_inkCopy). Cells in tiles with tileDt == 0 are walls this pass.
// Also reduces each 4 x 4 block to the coarse grid and flags the tile.
// List entries: tile xy packed (bit 31 unused here).
// ---------------------------------------------------------------------------
kernel void k_inkFine(constant SplatUniforms& U                     [[buffer(BUF_UNIFORMS)]],
                      device const uint* tiles                       [[buffer(BUF_TILES)]],
                      device uchar* flags                            [[buffer(BUF_WET_FLAGS)]],
                      device const float* tileDt                     [[buffer(BUF_TILE_DT)]],
                      texture2d<float, access::read> paper           [[texture(TEX_PAPER)]],
                      texture2d<float, access::read_write> surf      [[texture(TEX_SURF)]],
                      texture2d<float, access::read_write> oil       [[texture(TEX_OIL)]],
                      texture2d<float, access::read> ink             [[texture(TEX_INK)]],
                      texture2d<float, access::write> inkNext        [[texture(TEX_INK_NEXT)]],
                      texture2d<float, access::sample> field         [[texture(TEX_CFIELD)]],
                      texture2d<float, access::write> cwater         [[texture(TEX_CWATER)]],
                      texture2d<float, access::read_write> stain     [[texture(TEX_STAIN)]],
                      texture2d<float, access::sample> cpaper        [[texture(TEX_CPAPER)]],
                      texture2d<float, access::read_write> lead      [[texture(TEX_LEAD)]],
                      texture2d<float, access::read_write> soluble   [[texture(TEX_SOLUBLE)]],
                      uint2 tg  [[threadgroup_position_in_grid]],
                      uint2 tid [[thread_position_in_threadgroup]])
{
    constexpr uint side = SPLAT_TILE_SIZE + 2;
    threadgroup splat::InkFine cells[side * side];
    threadgroup atomic_uint tileFlags;
    uint lane = tid.y * SPLAT_TILE_SIZE + tid.x;
    if (lane == 0) atomic_store_explicit(&tileFlags, 0u, memory_order_relaxed);
    uint packed = tiles[tg.x];
    int2 origin = tilePixel(packed, uint2(0));
    for (uint i = lane; i < side * side; i += SPLAT_TILE_SIZE * SPLAT_TILE_SIZE) {
        int2 q = origin + splat::i2(int(i % side) - 1, int(i / side) - 1);
        bool in = insideCanvas(q, U);
        int2 r = clampToCanvas(q, U);
        uint2 c = splat::toU2(r);
        float dt = in ? tileDt[tileIndexOf(r, U)] : 0.0f;
        float fib = splat::inkFibre(splat::toF2(r) + U.paperOrigin, U.surface.resScale);
        cells[i] = splat::inkFineMake(ink.read(c), paper.read(c), surf.read(c), oil.read(c),
                                      coarseAt(field, r, U), dt, fib, U.surface);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Eddy stream function at the bottom-right corner of each cache cell
    // but the last row and column (walls count as dry).
    constexpr uint cside = side - 1;
    threadgroup float corner[cside * cside];
    for (uint k = lane; k < cside * cside; k += SPLAT_TILE_SIZE * SPLAT_TILE_SIZE) {
        uint cx = k % cside, cy = k / cside, j = cy * side + cx;
        float2 x = splat::toF2(origin + splat::i2(int(cx), int(cy))) + U.paperOrigin;
        corner[k] = splat::inkSwirlCorner(x, cells[j], cells[j + 1],
                                          cells[j + side], cells[j + side + 1],
                                          U.time, U.surface);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    int2 p = origin + splat::toI2(tid);
    uint i = (tid.y + 1) * side + tid.x + 1;
    float4 reduced = float4(0.0f);   // (water, wet, absorbed, paint)
    if (insideCanvas(p, U)) {
        uint2 c = splat::toU2(p);
        splat::InkFine me = cells[i];
        splat::InkFine l = cells[i - 1];
        splat::InkFine r = cells[i + 1];
        splat::InkFine up = cells[i - side];
        splat::InkFine dn = cells[i + side];
        // Eddy flow out through the right and bottom faces: differences of
        // the stream function at the face's two corners.
        uint k = (tid.y + 1) * cside + tid.x + 1;
        me.sw = splat::f2(corner[k] - corner[k - cside], corner[k - 1] - corner[k]);
        l.sw.x = corner[k - 1] - corner[k - 1 - cside];
        up.sw.y = corner[k - cside - 1] - corner[k - cside];
        splat::InkFlux fl = splat::inkFaceFlux(me, l, splat::f2(-1.0f, 0.0f), U.surface);
        splat::InkFlux fr = splat::inkFaceFlux(me, r, splat::f2(1.0f, 0.0f), U.surface);
        splat::InkFlux fu = splat::inkFaceFlux(me, up, splat::f2(0.0f, -1.0f), U.surface);
        splat::InkFlux fd = splat::inkFaceFlux(me, dn, splat::f2(0.0f, 1.0f), U.surface);
        // The wet front also crosses the diagonals (round edges, not stairs).
        splat::InkFlux g0 = splat::inkDiagonalFlux(me, cells[i - side - 1], splat::INK_DIAGONAL, U.surface);
        splat::InkFlux g1 = splat::inkDiagonalFlux(me, cells[i - side + 1], splat::INK_DIAGONAL, U.surface);
        splat::InkFlux g2 = splat::inkDiagonalFlux(me, cells[i + side - 1], splat::INK_DIAGONAL, U.surface);
        splat::InkFlux g3 = splat::inkDiagonalFlux(me, cells[i + side + 1], splat::INK_DIAGONAL, U.surface);
        float moved = abs(fl.w) + abs(fr.w) + abs(fu.w) + abs(fd.w)
                    + abs(g0.w) + abs(g1.w) + abs(g2.w) + abs(g3.w);
        float h = me.h - (fl.w + fr.w + fu.w + fd.w) - (g0.w + g1.w + g2.w + g3.w);
        float3 pig = me.p - (fl.p + fr.p + fu.p + fd.p) - (g0.p + g1.p + g2.p + g3.p);
        float shallow = min(min(l.h, r.h), min(up.h, dn.h));
        float sizing = coarseAt(cpaper, p, U).z;
        // Lodged pigment and its unfixed share (lead.a), read only under water.
        float4 st = h > 0.0f ? stain.read(c) : float4(0.0f);
        float4 ld = h > 0.0f ? lead.read(c) : float4(0.0f);
        splat::InkLocalOut o = splat::inkLocal(h, pig, st.xyz, ld.w, shallow, me.grain, me.pore, me.m, sizing,
                                               U.surface, me.dt);

        float4 ol = oil.read(c);
        float4 sf = surf.read(c);
        // Water over a water-soluble lead's marks takes their colour up.
        if (o.h > splat::INK_HWET && sf.x > 0.0f) {
            float share = soluble.read(c).x;
            if (share > 0.0f) {
                float3 colour = h > 0.0f ? ld.xyz : lead.read(c).xyz;
                splat::SolubleOut so = splat::pencilDissolve(sf.x, share, colour, o.h,
                                                             splat::paintCoverAt(sf, ol), me.dt);
                if (so.g != sf.x) {
                    o.p += so.pigment;
                    sf.x = so.g;
                    surf.write(sf, c);
                    soluble.write(float4(so.share), c);
                }
            }
        }
        if (ol.w > 0.0f && o.h > 0.0f) {
            splat::InkIntoPaint ip = splat::inkIntoPaint(ol.xyz, ol.w, o.p, me.dt);
            o.p = ip.p;
            oil.write(splat::f4(ip.paint, ol.w), c);
        }
        uint seed = ditherSeed(p, U);
        inkNext.write(splat::halfDither(splat::f4(o.p, o.h), seed), c);
        if (o.stainAdd.x != 0.0f || o.stainAdd.y != 0.0f || o.stainAdd.z != 0.0f) {
            if (h <= 0.0f) st = stain.read(c);
            stain.write(splat::halfDither(splat::f4(max(st.xyz + o.stainAdd, float3(0.0f)), st.w), seed + 7U), c);
        }
        if (h > 0.0f && o.open != ld.w) lead.write(splat::f4(ld.xyz, o.open), c);
        // Full-rate steps only for visible transport: the coarse flow is
        // moving this water, or the wet front just advanced. Slow leveling
        // and rim flow in a drying film are fine at the settled rate.
        uint bits = 0u;
        if (o.h > 0.0f) bits |= uint(SPLAT_TILE_WET) | uint(SPLAT_TILE_CHANGED);
        bool carried = me.h > 0.0f && length(me.u) > splat::INK_FLOWING * U.surface.resScale;
        bool advanced = me.h <= splat::INK_HWET && o.h > splat::INK_HWET;
        bool stirred = splat::inkStirred(me, l, r, up, dn, U.surface) || splat::inkUnlevel(me, l, r, up, dn);
        if (carried || advanced || stirred) bits |= uint(SPLAT_TILE_FLOWING);
        // A cell that just dried still needs its final stain composited.
        if (me.h > 0.0f || moved > 0.0f) bits |= uint(SPLAT_TILE_CHANGED);
        if (bits != 0u) atomic_fetch_or_explicit(&tileFlags, bits, memory_order_relaxed);
        reduced = splat::f4(o.h, o.h > 0.0f ? 1.0f : 0.0f, o.absorbed, ol.w + sf.z);
    }

    // Reduce 4 x 4 blocks to the coarse grid, reusing the cell cache.
    threadgroup_barrier(mem_flags::mem_threadgroup);
    cells[i].p = reduced.xyz;
    cells[i].h = reduced.w;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    constexpr uint blocks = SPLAT_TILE_SIZE / SPLAT_INK_COARSE;
    if (lane < blocks * blocks) {
        uint bx = lane % blocks, by = lane / blocks;
        float4 sum = float4(0.0f);
        for (uint y = 0; y < uint(SPLAT_INK_COARSE); ++y) {
            for (uint x = 0; x < uint(SPLAT_INK_COARSE); ++x) {
                uint k = (by * SPLAT_INK_COARSE + y + 1) * side + bx * SPLAT_INK_COARSE + x + 1;
                sum += splat::f4(cells[k].p, cells[k].h);
            }
        }
        int2 cc = origin / SPLAT_INK_COARSE + splat::i2(int(bx), int(by));
        if (cc.x < U.coarseW && cc.y < U.coarseH) {
            cwater.write(sum / float(SPLAT_INK_COARSE * SPLAT_INK_COARSE), splat::toU2(cc));
        }
    }
    if (lane == 0) {
        flags[tg.x] = uchar(atomic_load_explicit(&tileFlags, memory_order_relaxed));
    }
}

// Copy the fine pass result back for the tiles it covered.
kernel void k_inkCopy(constant SplatUniforms& U                [[buffer(BUF_UNIFORMS)]],
                      device const uint* tiles                  [[buffer(BUF_TILES)]],
                      texture2d<float, access::read> inkNext    [[texture(TEX_INK_NEXT)]],
                      texture2d<float, access::write> ink       [[texture(TEX_INK)]],
                      uint2 tg  [[threadgroup_position_in_grid]],
                      uint2 tid [[thread_position_in_threadgroup]])
{
    int2 p = tilePixel(tiles[tg.x], tid);
    if (!insideCanvas(p, U)) return;
    uint2 c = splat::toU2(p);
    ink.write(inkNext.read(c), c);
}

// ---------------------------------------------------------------------------
// Ink, coarse pass: flow velocity and fibre moisture for the 4 x 4 coarse
// cells of each listed tile (one 4 x 4 threadgroup per tile). Bit 31 of a
// list entry says the fine pass ran on that tile this frame, so its mean
// absorbed water is fresh and must be added to the fibres exactly once.
// ---------------------------------------------------------------------------
static inline splat::InkCoarse coarseCell(int2 q, constant SplatUniforms& U, device const float* tileDt,
                                          texture2d<float, access::read> cwater,
                                          texture2d<float, access::read> cpaper)
{
    splat::InkCoarse c;
    c.h = 0.0f; c.frac = 0.0f; c.head = 0.0f;
    if (q.x < 0 || q.y < 0 || q.x >= U.coarseW || q.y >= U.coarseH) return c;
    int2 fine = clampToCanvas(q * SPLAT_INK_COARSE, U);
    if (tileDt[tileIndexOf(fine, U)] <= 0.0f) return c;
    uint2 cq = splat::toU2(q);
    return splat::inkCoarseMake(cwater.read(cq), cpaper.read(cq), U.surface);
}

static inline float coarseMoisture(int2 q, float fallback, constant SplatUniforms& U,
                                   texture2d<float, access::read> field)
{
    if (q.x < 0 || q.y < 0 || q.x >= U.coarseW || q.y >= U.coarseH) return fallback;
    return field.read(splat::toU2(q)).z;
}

static inline float coarseStir(int2 q, constant SplatUniforms& U, texture2d<float, access::read> field)
{
    if (q.x < 0 || q.y < 0 || q.x >= U.coarseW || q.y >= U.coarseH) return 0.0f;
    return field.read(splat::toU2(q)).w;
}

kernel void k_inkCoarse(constant SplatUniforms& U                  [[buffer(BUF_UNIFORMS)]],
                        device const uint* tiles                    [[buffer(BUF_TILES)]],
                        device uchar* flags                         [[buffer(BUF_WET_FLAGS)]],
                        device const float* tileDt                  [[buffer(BUF_TILE_DT)]],
                        texture2d<float, access::read> cwater       [[texture(TEX_CWATER)]],
                        texture2d<float, access::read> cpaper       [[texture(TEX_CPAPER)]],
                        texture2d<float, access::read> field        [[texture(TEX_CFIELD)]],
                        texture2d<float, access::write> fieldNext   [[texture(TEX_CFIELD_NEXT)]],
                        uint2 tg  [[threadgroup_position_in_grid]],
                        uint2 tid [[thread_position_in_threadgroup]])
{
    threadgroup atomic_uint moist;
    uint lane = tid.y * SPLAT_INK_COARSE + tid.x;
    if (lane == 0) atomic_store_explicit(&moist, 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint packed = tiles[tg.x];
    bool fineRan = (packed & 0x80000000u) != 0u;
    int2 origin = tilePixel(packed, uint2(0));
    int2 q = origin / SPLAT_INK_COARSE + splat::toI2(tid);
    if (q.x < U.coarseW && q.y < U.coarseH) {
        float dt = tileDt[tileIndexOf(clampToCanvas(origin, U), U)];
        uint2 cq = splat::toU2(q);
        float4 w = cwater.read(cq);
        float4 cp = cpaper.read(cq);
        splat::InkCoarse me = splat::inkCoarseMake(w, cp, U.surface);
        float vl = splat::inkCoarseFace(coarseCell(q + splat::i2(-1, 0), U, tileDt, cwater, cpaper), me, U.surface);
        float vr = splat::inkCoarseFace(me, coarseCell(q + splat::i2(1, 0), U, tileDt, cwater, cpaper), U.surface);
        float vu = splat::inkCoarseFace(coarseCell(q + splat::i2(0, -1), U, tileDt, cwater, cpaper), me, U.surface);
        float vd = splat::inkCoarseFace(me, coarseCell(q + splat::i2(0, 1), U, tileDt, cwater, cpaper), U.surface);
        float2 u = me.frac > 0.0f ? splat::f2(0.5f * (vl + vr), 0.5f * (vu + vd)) : float2(0.0f);

        float m = field.read(cq).z;
        float m2 = splat::inkMoisture(m,
                                      coarseMoisture(q + splat::i2(-1, 0), m, U, field),
                                      coarseMoisture(q + splat::i2(1, 0), m, U, field),
                                      coarseMoisture(q + splat::i2(0, -1), m, U, field),
                                      coarseMoisture(q + splat::i2(0, 1), m, U, field),
                                      fineRan ? w.z : 0.0f, me.frac > 0.0f, cp.y, U.surface, dt);
        float stir = splat::inkStirNext(field.read(cq).w, coarseStir(q + splat::i2(-1, 0), U, field),
                                        coarseStir(q + splat::i2(1, 0), U, field),
                                        coarseStir(q + splat::i2(0, -1), U, field),
                                        coarseStir(q + splat::i2(0, 1), U, field), me.frac > 0.0f, me.h, dt);
        uint seed = splat::hash2i(q.x, q.y, uint(U.seed * 16777216.0f) + 11U);
        fieldNext.write(splat::halfDither(splat::f4(u, m2, stir), seed), cq);
        if (m2 > 0.0f) atomic_store_explicit(&moist, uint(SPLAT_TILE_MOIST), memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane == 0) flags[tg.x] = uchar(atomic_load_explicit(&moist, memory_order_relaxed));
}

// Copy the coarse pass result back for the tiles it covered.
kernel void k_coarseCopy(constant SplatUniforms& U                [[buffer(BUF_UNIFORMS)]],
                         device const uint* tiles                  [[buffer(BUF_TILES)]],
                         texture2d<float, access::read> fieldNext  [[texture(TEX_CFIELD_NEXT)]],
                         texture2d<float, access::write> field     [[texture(TEX_CFIELD)]],
                         uint2 tg  [[threadgroup_position_in_grid]],
                         uint2 tid [[thread_position_in_threadgroup]])
{
    int2 q = tilePixel(tiles[tg.x], uint2(0)) / SPLAT_INK_COARSE + splat::toI2(tid);
    if (q.x >= U.coarseW || q.y >= U.coarseH) return;
    uint2 cq = splat::toU2(q);
    field.write(fieldNext.read(cq), cq);
}

// ---------------------------------------------------------------------------
// Oil brush: load fresh paint. Dispatched over SPLAT_BRUSH_RES^2.
// ---------------------------------------------------------------------------
kernel void k_oilBrushLoad(constant SplatUniforms& U                   [[buffer(BUF_UNIFORMS)]],
                           texture2d<float, access::write> brushOut     [[texture(TEX_BRUSH_OUT)]],
                           texture2d<float, access::write> brushInkOut  [[texture(TEX_BRUSH_INK_OUT)]],
                           texture2d<float, access::write> brushLeadOut [[texture(TEX_BRUSH_LEAD_OUT)]],
                           uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= uint(SPLAT_BRUSH_RES) || gid.y >= uint(SPLAT_BRUSH_RES)) return;
    float2 uv = (splat::toF2(gid) + 0.5f) / float(SPLAT_BRUSH_RES) * 2.0f - 1.0f;
    brushLeadOut.write(float4(0.0f), gid);
    if (U.flags == SPLAT_EXCHANGE_SPONGE) {
        // A clean sponge: it carries nothing until it touches the canvas.
        brushOut.write(float4(0.0f), gid);
        brushInkOut.write(float4(0.0f), gid);
    } else if (U.flags == SPLAT_EXCHANGE_INK) {
        // Ink brush: no paint, its tip full of its own ink or water.
        brushOut.write(float4(0.0f), gid);
        brushInkOut.write(splat::inkBrushLoadTexel(U.tool, U.dab.reservoir), gid);
    } else {
        brushOut.write(splat::oilBrushLoadTexel(uv, U.tool, U.dab.seed), gid);
        brushInkOut.write(float4(0.0f), gid);
    }
}

// Bilinear read of the ink carried by the brush at brush-space uv.
static inline float4 sampleBrushInk(texture2d<float, access::read> brush, float2 uv)
{
    float res = float(SPLAT_BRUSH_RES);
    float2 tc = (uv * 0.5f + 0.5f) * res - 0.5f;
    float2 f0 = floor(tc);
    float2 f = tc - f0;
    int2 i0 = splat::toI2(f0);
    float4 acc = float4(0.0f);
    for (int j = 0; j < 2; ++j) {
        for (int i = 0; i < 2; ++i) {
            int2 q = splat::i2(clamp(i0.x + i, 0, SPLAT_BRUSH_RES - 1), clamp(i0.y + j, 0, SPLAT_BRUSH_RES - 1));
            float w = (i == 0 ? 1.0f - f.x : f.x) * (j == 0 ? 1.0f - f.y : f.y);
            acc += brush.read(splat::toU2(q)) * w;
        }
    }
    return acc;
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
// Brush dab, brush side: every brush texel trades paint and wet ink with
// the canvas point beneath it, then the brush is topped up from its belly.
// U.flags selects SPLAT_EXCHANGE_OIL (oil brush: refills paint, carries
// ink) or SPLAT_EXCHANGE_INK (ink brush: its tip liquid mixes with wet ink
// and it drags wet paint; its own fresh ink is laid by k_inkDeposit). Run
// before k_oilCanvas for the same dab; both read the same old state.
// ---------------------------------------------------------------------------
kernel void k_oilBrush(constant SplatUniforms& U                     [[buffer(BUF_UNIFORMS)]],
                       texture2d<float, access::read> paper           [[texture(TEX_PAPER)]],
                       texture2d<float, access::read> base            [[texture(TEX_BASE)]],
                       texture2d<float, access::read> surf            [[texture(TEX_SURF)]],
                       texture2d<float, access::read> oil             [[texture(TEX_OIL)]],
                       texture2d<float, access::read> ink             [[texture(TEX_INK)]],
                       texture2d<float, access::read> stain           [[texture(TEX_STAIN)]],
                       texture2d<float, access::read> brushIn         [[texture(TEX_BRUSH_IN)]],
                       texture2d<float, access::write> brushOut       [[texture(TEX_BRUSH_OUT)]],
                       texture2d<float, access::read> brushInkIn      [[texture(TEX_BRUSH_INK_IN)]],
                       texture2d<float, access::write> brushInkOut    [[texture(TEX_BRUSH_INK_OUT)]],
                       texture2d<float, access::read> lead            [[texture(TEX_LEAD)]],
                       texture2d<float, access::read> brushLeadIn     [[texture(TEX_BRUSH_LEAD_IN)]],
                       texture2d<float, access::write> brushLeadOut   [[texture(TEX_BRUSH_LEAD_OUT)]],
                       texture2d<float, access::read> soluble         [[texture(TEX_SOLUBLE)]],
                       uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= uint(SPLAT_BRUSH_RES) || gid.y >= uint(SPLAT_BRUSH_RES)) return;
    bool oilMode = U.flags == SPLAT_EXCHANGE_OIL;
    float2 uv = (splat::toF2(gid) + 0.5f) / float(SPLAT_BRUSH_RES) * 2.0f - 1.0f;
    float4 b = brushIn.read(gid);
    splat::OilSide brush;
    brush.c = b.xyz;
    brush.v = b.w;
    float4 carried = brushInkIn.read(gid);
    float4 carriedLead = brushLeadIn.read(gid);

    float R = U.tool.radius;
    float pr = saturate(U.dab.pressure);
    float2 q = uv / splat::oilFootprint(pr);
    float2 x = splat::oilCanvasPoint(uv, U.dab, R);
    int2 p = splat::toI2(floor(x));
    if (U.flags == SPLAT_EXCHANGE_SPONGE) {
        // Sponge: works wet paint as an empty oil brush does, smears wet
        // ink, smudges pencil; no refill.
        if (insideCanvas(p, U)) {
            uint2 c = splat::toU2(p);
            float bear = splat::spongeBear(x, U.dab, U.tool);
            float k = bear > 0.0f ? bear * splat::spongeFace(x, U.dab, U.tool, U.surface) : 0.0f;
            if (bear > 0.002f) {
                float4 ol = oil.read(c);
                if (k > 0.002f && (ol.w > 0.0f || brush.v > 0.0f)) {
                    splat::OilBakeOut bk = splat::oilBake(base.read(c), ol.xyz, stain.read(c), 0.0f, float3(0.0f));
                    splat::OilSide canvas = splat::oilCanvasForPickup(bk.oil, ol.w, 0.0f, float3(0.0f));
                    float2 qs = uv * (R / splat::inkSpongeRadius(pr, U.tool));
                    brush = splat::oilBrushExchange(k * splat::SPONGE_OIL_WORK, qs, pr, canvas, brush);
                }
                carried = splat::spongeInkWork(k, ink.read(c), carried).brush;
                // Graphite under wet paint is out of reach.
                if (ol.w <= 0.0f) {
                    float4 ld = lead.read(c);
                    carriedLead = splat::spongeLeadWork(splat::spongeLeadContact(bear, k),
                                                        splat::f4(ld.xyz, surf.read(c).x), carriedLead).brush;
                }
            }
        }
        brushOut.write(splat::f4(brush.c, brush.v), gid);
        brushInkOut.write(carried, gid);
        brushLeadOut.write(carriedLead, gid);
        return;
    }
    if (insideCanvas(p, U)) {
        uint2 c = splat::toU2(p);
        float4 pa = paper.read(c);
        float4 sf = surf.read(c);
        float4 ol = oil.read(c);
        float k = oilMode ? splat::oilContact(uv, U.dab, U.tool, pa.x, ol.w + sf.z, brush.v, U.surface)
                          : splat::inkBrushContact(x, U.dab, U.tool, U.surface);
        float body = oilMode ? 0.0f : splat::inkBrushBody(x, U.dab, U.tool, U.surface);
        if (max(k, body) > 0.002f) {
            if (k > 0.002f && (oilMode || ol.w > 0.0f || brush.v > 0.0f)) {
                // Dry ink and pencil under the paint, as the canvas side bakes them.
                splat::OilBakeOut bk = splat::oilBake(base.read(c), ol.xyz, stain.read(c), 0.0f, float3(0.0f));
                splat::OilSide canvas = splat::oilCanvasForPickup(bk.oil, ol.w, sf.x, lead.read(c).xyz);
                brush = splat::oilBrushExchange(k, q, pr, canvas, brush);
            }
            if (oilMode) {
                carried = splat::brushInkExchange(k, ink.read(c), carried).brush;
                // Ink in the bristles works into the paint they hold.
                if (brush.v > 0.0f) {
                    float share = saturate(k * 0.12f);
                    brush.c = splat::inkTint(brush.c, brush.v, carried.xyz * share);
                    carried = splat::f4(carried.xyz * (1.0f - share), carried.w);
                }
            } else {
                // A soluble lead under the brush dissolves into the film
                // it works (as k_oilCanvas does), so the sweep carries it.
                float4 here = ink.read(c);
                float work = 1.0f;
                if (sf.x > 0.0f) {
                    float share = soluble.read(c).x;
                    splat::SolubleOut so = splat::pencilBrushDissolve(max(k, body), sf.x, share,
                                                                      lead.read(c).xyz, U.tool,
                                                                      splat::paintCoverAt(sf, ol));
                    here = splat::f4(here.xyz + so.pigment, here.w);
                    work = splat::solubleBrushWork(share, U.tool);
                }
                carried = splat::inkBrushWork(k * work, body * work, here, carried, U.tool).brush;
            }
        }
    }
    if (oilMode) {
        float bristle = splat::oilBristles(uv, U.tool.bristles, U.dab.seed, 1.0f,
                                           U.dab.travel / max(U.tool.radius, 1.0f));
        brush = splat::oilRefill(brush, U.tool.color.xyz, U.dab.reservoir, bristle);
    } else {
        carried = splat::inkBrushFlush(carried, U.tool, U.dab.reservoir);
    }
    brushOut.write(splat::f4(brush.c, brush.v), gid);
    brushInkOut.write(carried, gid);
    brushLeadOut.write(carriedLead, gid);
}

// ---------------------------------------------------------------------------
// Brush dab, canvas side. Dispatched over the dab's bounding rectangle.
// Dry ink and pencil end up under fresh paint. Wet ink is dragged by the
// oil brush and worked into the paint where much paint is laid; under the
// ink brush it mixes with the liquid in the tip.
// ---------------------------------------------------------------------------
kernel void k_oilCanvas(constant SplatUniforms& U                     [[buffer(BUF_UNIFORMS)]],
                        texture2d<float, access::read> paper           [[texture(TEX_PAPER)]],
                        texture2d<float, access::read_write> base      [[texture(TEX_BASE)]],
                        texture2d<float, access::read_write> surf      [[texture(TEX_SURF)]],
                        texture2d<float, access::read_write> oil       [[texture(TEX_OIL)]],
                        texture2d<float, access::read_write> ink       [[texture(TEX_INK)]],
                        texture2d<float, access::read_write> stain     [[texture(TEX_STAIN)]],
                        texture2d<float, access::read> brushIn         [[texture(TEX_BRUSH_IN)]],
                        texture2d<float, access::read> brushInkIn      [[texture(TEX_BRUSH_INK_IN)]],
                        texture2d<float, access::read_write> lead      [[texture(TEX_LEAD)]],
                        texture2d<float, access::sample> field         [[texture(TEX_CFIELD)]],
                        texture2d<float, access::read> brushLeadIn     [[texture(TEX_BRUSH_LEAD_IN)]],
                        texture2d<float, access::read_write> soluble   [[texture(TEX_SOLUBLE)]],
                        uint2 gid [[thread_position_in_grid]])
{
    if (int(gid.x) >= U.rectSize.x || int(gid.y) >= U.rectSize.y) return;
    int2 p = U.rectOrigin + splat::toI2(gid);
    if (!insideCanvas(p, U)) return;
    uint2 c = splat::toU2(p);
    float2 x = splat::toF2(p) + 0.5f;
    bool oilMode = U.flags == SPLAT_EXCHANGE_OIL;
    bool spongeMode = U.flags == SPLAT_EXCHANGE_SPONGE;

    float R = U.tool.radius;
    float2 uv = splat::oilLocal(x, U.dab, R);
    if (abs(uv.x) >= 1.0f || abs(uv.y) >= 1.0f) return;

    splat::OilSide brush = sampleBrush(brushIn, uv);
    float4 pa = paper.read(c);
    float4 sf = surf.read(c);
    float4 ol = oil.read(c);
    float bear = spongeMode ? splat::spongeBear(x, U.dab, U.tool) : 0.0f;
    float k = spongeMode ? (bear > 0.0f ? bear * splat::spongeFace(x, U.dab, U.tool, U.surface) : 0.0f)
            : oilMode ? splat::oilContact(uv, U.dab, U.tool, pa.x, ol.w + sf.z, brush.v, U.surface)
                      : splat::inkBrushContact(x, U.dab, U.tool, U.surface);
    float body = oilMode || spongeMode ? 0.0f : splat::inkBrushBody(x, U.dab, U.tool, U.surface);
    if (max(max(k, body), bear) <= 0.002f) return;

    float pr = saturate(U.dab.pressure);
    float2 q = spongeMode ? uv * (R / splat::inkSpongeRadius(pr, U.tool)) : uv / splat::oilFootprint(pr);
    float4 wet = ink.read(c);
    float4 st = stain.read(c);
    float4 ld = lead.read(c);
    uint seed = ditherSeed(p, U);
    if (spongeMode) {
        // Wet ink is smeared along; graphite (not under wet paint) smudged.
        wet = splat::spongeInkWork(k, wet, sampleBrushInk(brushInkIn, uv)).canvas;
        bool smudged = false;
        if (ol.w <= 0.0f) {
            float4 carriedLead = sampleBrushInk(brushLeadIn, uv);
            if (sf.x > 0.0f || carriedLead.w > 0.0f) {
                splat::LeadPair lp = splat::spongeLeadWork(splat::spongeLeadContact(bear, k),
                                                           splat::f4(ld.xyz, sf.x), carriedLead);
                sf.x = lp.canvas.w;
                ld = splat::f4(lp.canvas.xyz, ld.w);
                smudged = true;
            }
        }
        if (ol.w <= 0.0f && brush.v <= 0.0f) {
            if (smudged) {
                surf.write(sf, c);
                lead.write(ld, c);
            }
            ink.write(splat::halfDither(wet, seed), c);
            return;
        }
    } else if (!oilMode) {
        // A soluble lead under the brush dissolves at once into the film,
        // which the brush then works (as k_oilBrush sees it).
        float work = 1.0f;
        if (sf.x > 0.0f) {
            float old = soluble.read(c).x;
            work = splat::solubleBrushWork(old, U.tool);
            splat::SolubleOut so = splat::pencilBrushDissolve(max(k, body), sf.x, old, ld.xyz, U.tool,
                                                              splat::paintCoverAt(sf, ol));
            if (so.g != sf.x) {
                wet = splat::f4(wet.xyz + so.pigment, wet.w);
                sf.x = so.g;
                surf.write(sf, c);
                soluble.write(float4(so.share), c);
            }
        }
        float share = splat::inkLiftShare(k, coarseAt(field, p, U).z, wet.w, U.tool, U.surface);
        float3 lifted = max(st.xyz, float3(0.0f)) * share;
        bool lift = share > 0.0f && lifted.x + lifted.y + lifted.z + st.w > 0.0f;
        if (lift) {
            st = splat::f4(st.xyz - lifted, st.w * (1.0f - share));
            wet = splat::f4(wet.xyz + lifted, wet.w);
        }
        wet = splat::inkBrushWork(k * work, body * work, wet, sampleBrushInk(brushInkIn, uv), U.tool).canvas;
        if ((ol.w <= 0.0f && brush.v <= 0.0f) || k <= 0.002f) {
            if (lift) stain.write(splat::halfDither(st, seed + 7U), c);
            ink.write(splat::halfDither(wet, seed), c);
            return;
        }
    }

    float4 bs = base.read(c);
    splat::OilBakeOut bk = splat::oilBake(bs, ol.xyz, st, sf.x, ld.xyz);
    splat::OilSide canvas;
    canvas.c = bk.oil;
    canvas.v = ol.w;
    float before = canvas.v;
    canvas = splat::oilCanvasExchange(spongeMode ? k * splat::SPONGE_OIL_WORK : k, q, pr, canvas, brush);
    if (oilMode) wet = splat::brushInkExchange(k, wet, sampleBrushInk(brushInkIn, uv)).canvas;
    // Ink under a thick new layer of wet acrylic is worked into it; a brush
    // laying little paint leaves the ink on top, dragged along.
    float laid = max(canvas.v - before, 0.0f);
    if (canvas.v > 0.0f && wet.x + wet.y + wet.z > 0.0f) {
        float share = saturate(laid * 3.0f);
        canvas.c = splat::inkTint(canvas.c, canvas.v, wet.xyz * share);
        wet = wet * (1.0f - share);
    }

    float relief = oilMode ? splat::oilReliefMix(sf.w, splat::oilReliefOf(U.tool.paintDensity), laid,
                                                 canvas.v + sf.z)
                           : sf.w;
    base.write(bk.base, c);
    oil.write(splat::f4(canvas.c, canvas.v), c);
    surf.write(splat::f4(0.0f, sf.y, sf.z, relief), c);
    stain.write(float4(0.0f), c);
    ink.write(splat::halfDither(wet, seed), c);
}

// ---------------------------------------------------------------------------
// The oil brush loaded with solvent: one dab over its rectangle. It lifts
// wet and dried paint unevenly (splat::solventLift) and trades nothing
// with the brush.
// ---------------------------------------------------------------------------
kernel void k_solvent(constant SplatUniforms& U                [[buffer(BUF_UNIFORMS)]],
                      texture2d<float, access::read> paper      [[texture(TEX_PAPER)]],
                      texture2d<float, access::read_write> base [[texture(TEX_BASE)]],
                      texture2d<float, access::read_write> surf [[texture(TEX_SURF)]],
                      texture2d<float, access::read_write> oil  [[texture(TEX_OIL)]],
                      uint2 gid [[thread_position_in_grid]])
{
    if (int(gid.x) >= U.rectSize.x || int(gid.y) >= U.rectSize.y) return;
    int2 p = U.rectOrigin + splat::toI2(gid);
    if (!insideCanvas(p, U)) return;
    uint2 c = splat::toU2(p);
    float2 x = splat::toF2(p) + 0.5f;
    float2 uv = splat::oilLocal(x, U.dab, U.tool.radius);
    if (abs(uv.x) >= 1.0f || abs(uv.y) >= 1.0f) return;

    float4 sf = surf.read(c);
    float4 ol = oil.read(c);
    float4 bs = base.read(c);
    if (ol.w <= 0.0f && sf.z <= 0.0f && bs.w >= 1.0f) return;
    float w = splat::solventWork(x, uv, U.dab, U.tool, paper.read(c).x, ol.w + sf.z, U.surface);
    if (w <= 0.0f) return;
    splat::SolventOut o = splat::solventLift(w, bs, ol, sf.z);
    base.write(o.base, c);
    oil.write(o.oil, c);
    surf.write(splat::f4(sf.x, sf.y, o.dryH, sf.w), c);
}

// ---------------------------------------------------------------------------
// Dry everything now: wet paint becomes part of the base and its relief,
// suspended ink settles (SPLAT_DRY_INK_ONLY: only the ink). Dispatched
// over candidate wet tiles.
// ---------------------------------------------------------------------------
kernel void k_dryAll(constant SplatUniforms& U                   [[buffer(BUF_UNIFORMS)]],
                     device const uint* tiles                     [[buffer(BUF_TILES)]],
                     texture2d<float, access::read_write> base    [[texture(TEX_BASE)]],
                     texture2d<float, access::read_write> surf    [[texture(TEX_SURF)]],
                     texture2d<float, access::read_write> oil     [[texture(TEX_OIL)]],
                     texture2d<float, access::read_write> inkA    [[texture(TEX_INK)]],
                     texture2d<float, access::write> inkB         [[texture(TEX_INK_NEXT)]],
                     texture2d<float, access::read_write> stain   [[texture(TEX_STAIN)]],
                     texture2d<float, access::read_write> lead    [[texture(TEX_LEAD)]],
                     uint2 tg [[threadgroup_position_in_grid]],
                     uint2 tid [[thread_position_in_threadgroup]])
{
    int2 p = tilePixel(tiles[tg.x], tid);
    if (!insideCanvas(p, U)) return;
    uint2 gid = splat::toU2(p);
    float4 ol = oil.read(gid);
    float4 wet = inkA.read(gid);
    float4 zero = float4(0.0f);
    if (ol.w > 0.0f && U.flags != SPLAT_DRY_INK_ONLY) {
        float4 b = base.read(gid);
        float4 sf = surf.read(gid);
        float cov = splat::oilCoverage(ol.w);
        base.write(splat::f4(splat::lerp(b.xyz, ol.xyz, cov), b.w * (1.0f - cov)), gid);
        surf.write(splat::f4(sf.x, sf.y, sf.z + ol.w, sf.w), gid);
        oil.write(zero, gid);
    }
    if (wet.x + wet.y + wet.z > 0.0f) {
        float4 st = stain.read(gid);
        stain.write(splat::roundHalf(splat::f4(st.xyz + wet.xyz, st.w)), gid);
    }
    // Everything is dry now: no edge can be lifted again.
    float4 ld = lead.read(gid);
    if (ld.w != 0.0f) lead.write(splat::f4(ld.xyz, 0.0f), gid);
    inkA.write(zero, gid);
    inkB.write(zero, gid);
}

// ---------------------------------------------------------------------------
// Move: one layer slides by U.rectOrigin canvas pixels. TEX_SHIFT_SRC holds
// the layer as it was; pixels the move uncovers take U.tool.color, the
// layer's cleared value (see k_canvasClear). Over a tile list.
// ---------------------------------------------------------------------------
kernel void k_shiftLayer(constant SplatUniforms& U                [[buffer(BUF_UNIFORMS)]],
                         device const uint* tiles                  [[buffer(BUF_TILES)]],
                         texture2d<float, access::read> src        [[texture(TEX_SHIFT_SRC)]],
                         texture2d<float, access::write> dst       [[texture(TEX_SHIFT_DST)]],
                         uint2 tg [[threadgroup_position_in_grid]],
                         uint2 tid [[thread_position_in_threadgroup]])
{
    int2 p = tilePixel(tiles[tg.x], tid);
    if (!insideCanvas(p, U)) return;
    int2 q = p - U.rectOrigin;
    float4 v = insideCanvas(q, U) ? src.read(splat::toU2(q)) : U.tool.color;
    dst.write(v, splat::toU2(p));
}

// ---------------------------------------------------------------------------
// Pieces (the scissors, pasted images). See splat::Piece.
// ---------------------------------------------------------------------------

// The scissors: the marks inside the drawn outline leave the canvas for
// the piece; the canvas keeps what lies outside it. Counts the lifted
// pixels that hold marks. Dispatched over the piece's pixels.
kernel void k_liftPiece(constant SplatUniforms& U                   [[buffer(BUF_UNIFORMS)]],
                        constant SplatPieceUniforms& P              [[buffer(BUF_PIECE)]],
                        device atomic_uint* count                   [[buffer(BUF_COUNT)]],
                        texture2d<float, access::read> mask          [[texture(TEX_PIECE_MASK)]],
                        texture2d<float, access::read_write> base    [[texture(TEX_BASE)]],
                        texture2d<float, access::read_write> surf    [[texture(TEX_SURF)]],
                        texture2d<float, access::read_write> stain   [[texture(TEX_STAIN)]],
                        texture2d<float, access::read_write> lead    [[texture(TEX_LEAD)]],
                        texture2d<float, access::read_write> soluble [[texture(TEX_SOLUBLE)]],
                        texture2d<float, access::read_write> oil     [[texture(TEX_OIL)]],
                        texture2d<float, access::write> pBase        [[texture(TEX_PIECE_BASE)]],
                        texture2d<float, access::write> pSurf        [[texture(TEX_PIECE_SURF)]],
                        texture2d<float, access::write> pStain       [[texture(TEX_PIECE_STAIN)]],
                        texture2d<float, access::write> pLead        [[texture(TEX_PIECE_LEAD)]],
                        texture2d<float, access::write> pOil         [[texture(TEX_PIECE_OIL)]],
                        uint2 gid [[thread_position_in_grid]])
{
    if (float(gid.x) >= P.size.x || float(gid.y) >= P.size.y) return;
    int2 p = P.origin + splat::toI2(gid);
    float m = insideCanvas(p, U) ? saturate(mask.read(gid).x) : 0.0f;
    float4 zero = float4(0.0f);
    if (m <= 0.0f) {
        pBase.write(zero, gid);
        pSurf.write(zero, gid);
        pStain.write(zero, gid);
        pLead.write(zero, gid);
        pOil.write(zero, gid);
        return;
    }
    uint2 c = splat::toU2(p);
    float4 b = base.read(c), sf = surf.read(c), st = stain.read(c), ld = lead.read(c), ol = oil.read(c);
    float sol = soluble.read(c).x;
    splat::Piece piece = splat::pieceLift(b, sf, st, ld, sol, ol, m);
    pBase.write(piece.base, gid);
    pSurf.write(piece.surf, gid);
    pStain.write(piece.stain, gid);
    pLead.write(piece.lead, gid);
    pOil.write(piece.oil, gid);
    if (m > 0.5f && splat::pieceHides(piece) > 0.02f) atomic_fetch_add_explicit(count, 1u, memory_order_relaxed);
    // What stays behind: the share outside the outline.
    float k = 1.0f - m;
    base.write(splat::f4(splat::lerp(b.xyz, float3(1.0f), m), b.w + (1.0f - b.w) * m), c);
    surf.write(sf * k, c);
    stain.write(st * k, c);
    lead.write(ld * k, c);
    soluble.write(splat::f4(sol * k, 0.0f, 0.0f, 0.0f), c);
    if (ol.w > 0.0f) oil.write(splat::f4(ol.xyz, ol.w * k), c);
}

// A pasted image becomes a piece's base. Over the image's pixels.
kernel void k_pieceFromImage(constant SplatPieceUniforms& P        [[buffer(BUF_PIECE)]],
                             texture2d<float, access::read> image   [[texture(TEX_PIECE_IMAGE)]],
                             texture2d<float, access::write> pBase  [[texture(TEX_PIECE_BASE)]],
                             uint2 gid [[thread_position_in_grid]])
{
    if (float(gid.x) >= P.size.x || float(gid.y) >= P.size.y) return;
    pBase.write(splat::pieceImageBase(image.read(gid)), gid);
}

// What a piece's crop leaves of piece pixel q (see SplatPieceUniforms.crop):
// 1 inside it, 0 outside (the other way round when `outside`); all of it
// when there is no crop.
static inline float pieceCropLeft(float2 q, float4 crop, float outside)
{
    if (crop.z <= crop.x) return 1.0f;
    float in = (q.x >= crop.x && q.x < crop.z && q.y >= crop.y && q.y < crop.w) ? 1.0f : 0.0f;
    return outside > 0.5f ? 1.0f - in : in;
}

// Cut marks as a picture (for a guide, see Renderer.makeGuide): each
// piece pixel as it looks over white, less what tearing took, as sRGB
// with premultiplied alpha (what k_pieceFromImage reads back). Over the
// piece's pixels.
kernel void k_pieceRaster(constant SplatPieceUniforms& P            [[buffer(BUF_PIECE)]],
                          texture2d<float, access::read> pBase       [[texture(TEX_PIECE_BASE)]],
                          texture2d<float, access::read> pSurf       [[texture(TEX_PIECE_SURF)]],
                          texture2d<float, access::read> pStain      [[texture(TEX_PIECE_STAIN)]],
                          texture2d<float, access::read> pLead       [[texture(TEX_PIECE_LEAD)]],
                          texture2d<float, access::read> pOil        [[texture(TEX_PIECE_OIL)]],
                          texture2d<float, access::sample> pTear     [[texture(TEX_PIECE_TEAR)]],
                          texture2d<float, access::write> image      [[texture(TEX_PIECE_IMAGE)]],
                          uint2 gid [[thread_position_in_grid]])
{
    if (float(gid.x) >= P.size.x || float(gid.y) >= P.size.y) return;
    // The tear may be the 1 x 1 untorn texture: sampled, not read.
    constexpr sampler e(filter::linear, address::clamp_to_edge);
    float left = pTear.sample(e, (splat::toF2(gid) + 0.5f) / P.size).x
               * pieceCropLeft(splat::toF2(gid) + 0.5f, P.crop, P.cropOutside);
    splat::Piece piece;
    piece.base = pBase.read(gid) * left;
    piece.surf = pSurf.read(gid) * left;
    piece.stain = pStain.read(gid) * left;
    piece.lead = pLead.read(gid) * left;
    piece.oil = pOil.read(gid) * left;
    piece = splat::pieceAdjusted(piece, P.hue, P.tint);
    float4 look = splat::pieceLook(piece);
    float a = saturate(1.0f - look.w);
    float3 rgb = a > 1e-4f ? splat::linearToSrgb(saturate(max(look.xyz, float3(0.0f)) / a)) * a : float3(0.0f);
    image.write(splat::f4(rgb, a), gid);
}

// The tear tool: one stretch of a pull taken out of a floating piece's
// tear, keeping the least of what was left and what it leaves. Over the
// piece pixels in its reach (T.rect).
kernel void k_tear(constant SplatTearUniforms& T                    [[buffer(BUF_TEAR)]],
                   texture2d<float, access::read_write> tear        [[texture(TEX_PIECE_TEAR)]],
                   uint2 gid [[thread_position_in_grid]])
{
    int x = T.rect.x + int(gid.x);
    int y = T.rect.y + int(gid.y);
    if (x >= T.rect.z || y >= T.rect.w) return;
    uint2 c = splat::toU2(splat::i2(x, y));
    float was = tear.read(c).x;
    if (was <= 0.0f) return;
    // The tear scale: the whole edge drawn at a larger or smaller size,
    // along the same path at the same width.
    float k = 1.0f / max(T.scale, 0.05f);
    float2 q = (splat::f2(float(x), float(y)) + 0.5f + T.origin) / T.unit;
    float left = splat::tearLeft(q * k, T.a.xyz * k, T.b.xyz * k);
    if (left < was) tear.write(float4(left), c);
}

// The piece at canvas pixel p: n x n bilinear taps over the pixel when
// the piece is shrunk (so it does not alias). Zero past its edges.
// `shift`: one of its copies (see splat::pieceCopyShift, piece pixels).
static inline splat::Piece samplePiece(float2 cp, float2 shift, constant SplatPieceUniforms& P,
                                       texture2d<float, access::sample> pBase,
                                       texture2d<float, access::sample> pSurf,
                                       texture2d<float, access::sample> pStain,
                                       texture2d<float, access::sample> pLead,
                                       texture2d<float, access::sample> pOil,
                                       texture2d<float, access::sample> pTear)
{
    constexpr sampler s(filter::linear, address::clamp_to_zero);
    // The tear is as large as the piece and only ever multiplies it, so
    // its edge pixels stand for past the edge (where the piece is zero).
    constexpr sampler e(filter::linear, address::clamp_to_edge);
    int n = clamp(P.taps, 1, 4);
    splat::Piece acc;
    acc.base = float4(0.0f); acc.surf = float4(0.0f); acc.stain = float4(0.0f); acc.lead = float4(0.0f);
    acc.oil = float4(0.0f);
    for (int j = 0; j < n; ++j) {
        for (int i = 0; i < n; ++i) {
            float2 o = (splat::f2(float(i), float(j)) + 0.5f) / float(n) - 0.5f;
            float2 d = cp + o - P.center;
            float2 q = splat::f2(dot(P.axisX, d), dot(P.axisY, d)) + P.size * 0.5f - shift;
            float2 uv = q / P.size;
            float left = pTear.sample(e, uv).x * pieceCropLeft(q, P.crop, P.cropOutside);
            acc.base += pBase.sample(s, uv) * left;
            if (P.image == 0) {
                acc.surf += pSurf.sample(s, uv) * left;
                acc.stain += pStain.sample(s, uv) * left;
                acc.lead += pLead.sample(s, uv) * left;
                acc.oil += pOil.sample(s, uv) * left;
            }
        }
    }
    float k = 1.0f / float(n * n);
    acc.base *= k; acc.surf *= k; acc.stain *= k; acc.lead *= k; acc.oil *= k;
    return splat::pieceAdjusted(acc, P.hue, P.tint);
}

// Places the piece where it has been moved, turned and scaled to. Over
// the tiles it covers.
kernel void k_placePiece(constant SplatUniforms& U                   [[buffer(BUF_UNIFORMS)]],
                         constant SplatPieceUniforms& P              [[buffer(BUF_PIECE)]],
                         constant SplatPieceWarp& W                  [[buffer(BUF_PIECE_WARP)]],
                         device const uint* tiles                    [[buffer(BUF_TILES)]],
                         texture2d<float, access::sample> pBase      [[texture(TEX_PIECE_BASE)]],
                         texture2d<float, access::sample> pSurf      [[texture(TEX_PIECE_SURF)]],
                         texture2d<float, access::sample> pStain     [[texture(TEX_PIECE_STAIN)]],
                         texture2d<float, access::sample> pLead      [[texture(TEX_PIECE_LEAD)]],
                         texture2d<float, access::sample> pOil       [[texture(TEX_PIECE_OIL)]],
                         texture2d<float, access::sample> pTear      [[texture(TEX_PIECE_TEAR)]],
                         texture2d<float, access::read_write> base    [[texture(TEX_BASE)]],
                         texture2d<float, access::read_write> surf    [[texture(TEX_SURF)]],
                         texture2d<float, access::read_write> stain   [[texture(TEX_STAIN)]],
                         texture2d<float, access::read_write> lead    [[texture(TEX_LEAD)]],
                         texture2d<float, access::read_write> soluble [[texture(TEX_SOLUBLE)]],
                         texture2d<float, access::read_write> oil     [[texture(TEX_OIL)]],
                         uint2 tg [[threadgroup_position_in_grid]],
                         uint2 tid [[thread_position_in_threadgroup]])
{
    int2 p = tilePixel(tiles[tg.x], tid);
    if (!insideCanvas(p, U)) return;
    float2 cp = splat::toF2(p) + 0.5f;
    float2 d = cp - P.center;
    float2 q = splat::f2(dot(P.axisX, d), dot(P.axisY, d)) + P.size * 0.5f;
    // The taps reach half a canvas pixel each way, and bilinear one more.
    float margin = 0.5f * length(P.axisX) + 1.5f;
    splat::PieceCopies copies = splat::pieceCopiesAt(q, P.size, P.stepX, P.stepY, P.grid, margin + P.warp);
    uint2 c = splat::toU2(p);
    splat::PieceCanvas o;
    bool read = false;
    for (int ky = copies.lo.y; ky <= copies.hi.y; ++ky) {
        for (int kx = copies.lo.x; kx <= copies.hi.x; ++kx) {
            float2 off = P.warp > 0.0f ? W.offset[splat::pieceCopyIndex(kx, ky, P.grid)] : float2(0.0f);
            float2 shift = splat::pieceCopyShift(kx, ky, P.stepX, P.stepY, off);
            float2 qk = q - shift;
            if (qk.x < -margin || qk.y < -margin || qk.x > P.size.x + margin || qk.y > P.size.y + margin) continue;
            splat::Piece piece = samplePiece(cp, shift, P, pBase, pSurf, pStain, pLead, pOil, pTear);
            if (splat::pieceIsEmpty(piece)) continue;
            if (!read) {
                o.base = base.read(c);
                o.surf = surf.read(c);
                o.stain = stain.read(c);
                o.lead = lead.read(c);
                o.soluble = soluble.read(c).x;
                o.oil = oil.read(c);
                read = true;
            }
            o = splat::piecePlace(o, piece);
        }
    }
    if (!read) return;
    base.write(o.base, c);
    surf.write(o.surf, c);
    stain.write(o.stain, c);
    lead.write(o.lead, c);
    soluble.write(splat::f4(o.soluble, 0.0f, 0.0f, 0.0f), c);
    oil.write(o.oil, c);
}

// ---------------------------------------------------------------------------
// Composite + lighting into the display texture, over a tile list.
// ---------------------------------------------------------------------------
// k_composite: the marks alone, on flat white, alpha = how much they hide
// the paper (a transparent export, or a layered scrap's open layer).
static inline bool marksAlone(constant SplatUniforms& U)
{
    int mode = SPLAT_COMPOSITE_MODE(U.flags);
    return mode == SPLAT_COMPOSITE_CLEAR || ((U.flags & SPLAT_COMPOSITE_LAYERS) != 0 && mode == SPLAT_COMPOSITE_VIEW);
}

static inline float2 heights(float4 pa, float4 sf, float4 ol, float4 wet, constant SplatUniforms& U)
{
    // A transparent export has no paper grain to light (nor a layer of a
    // layered scrap, which is shown as its export).
    if (marksAlone(U)) pa.x = 0.5f;
    return splat::f2(splat::heightAt(pa, sf, ol, U.surface),
                     splat::waterSurfaceAt(pa, sf, ol, wet, U.surface));
}

static inline float2 gatherHeights(int2 q, constant SplatUniforms& U,
                                   texture2d<float, access::read> paper,
                                   texture2d<float, access::read> surf,
                                   texture2d<float, access::read> oil,
                                   texture2d<float, access::read> ink)
{
    uint2 c = splat::toU2(clampToCanvas(q, U));
    if (SPLAT_COMPOSITE_MODE(U.flags) == SPLAT_COMPOSITE_PAPER) {
        return heights(paper.read(c), float4(0.0f), float4(0.0f), float4(0.0f), U);
    }
    return heights(paper.read(c), surf.read(c), oil.read(c), ink.read(c), U);
}

kernel void k_composite(constant SplatUniforms& U               [[buffer(BUF_UNIFORMS)]],
                        device const uint2* tiles                 [[buffer(BUF_TILES)]],
                        device const uchar* wetFlags              [[buffer(BUF_WET_FLAGS)]],
                        texture2d<float, access::read> paper     [[texture(TEX_PAPER)]],
                        texture2d<float, access::read> base      [[texture(TEX_BASE)]],
                        texture2d<float, access::read> surf      [[texture(TEX_SURF)]],
                        texture2d<float, access::read> oil       [[texture(TEX_OIL)]],
                        texture2d<float, access::read> ink       [[texture(TEX_INK)]],
                        texture2d<float, access::sample> field   [[texture(TEX_CFIELD)]],
                        texture2d<float, access::read> stain     [[texture(TEX_STAIN)]],
                        texture2d<float, access::read> lead      [[texture(TEX_LEAD)]],
                        texture2d<float, access::write> display  [[texture(TEX_DISPLAY)]],
                        texture2d<float, access::read> layersUnder [[texture(TEX_LAYERS_UNDER)]],
                        texture2d<float, access::read> layersOver  [[texture(TEX_LAYERS_OVER)]],
                        uint2 tg  [[threadgroup_position_in_grid]],
                        uint2 tid [[thread_position_in_threadgroup]])
{
    uint2 tile = tiles[tg.x];
    if (tile.y != 0 && wetFlags[tile.y - 1] == 0) return;
    int2 p = tilePixel(tile.x, tid);
    uint2 c = splat::toU2(clampToCanvas(p, U));

    // The paper alone (move preview): every layer reads as just cleared.
    bool paperOnly = SPLAT_COMPOSITE_MODE(U.flags) == SPLAT_COMPOSITE_PAPER;
    bool layered = (U.flags & SPLAT_COMPOSITE_LAYERS) != 0;
    float4 pa = paper.read(c);
    float4 sf = paperOnly ? float4(0.0f) : surf.read(c);
    float4 ol = paperOnly ? float4(0.0f) : oil.read(c);
    float4 wet = paperOnly ? float4(0.0f) : ink.read(c);

    // Read each interior surface/water height once for the four lighting
    // stencils that need it. Only the boundary lanes fetch a halo texel.
    constexpr uint side = SPLAT_TILE_SIZE + 2;
    threadgroup float2 height[side * side];
    uint i = (tid.y + 1) * side + tid.x + 1;
    height[i] = heights(pa, sf, ol, wet, U);
    if (tid.x == 0) height[i - 1] = gatherHeights(p + splat::i2(-1, 0), U, paper, surf, oil, ink);
    if (tid.x == SPLAT_TILE_SIZE - 1) height[i + 1] = gatherHeights(p + splat::i2(1, 0), U, paper, surf, oil, ink);
    if (tid.y == 0) height[i - side] = gatherHeights(p + splat::i2(0, -1), U, paper, surf, oil, ink);
    if (tid.y == SPLAT_TILE_SIZE - 1) height[i + side] = gatherHeights(p + splat::i2(0, 1), U, paper, surf, oil, ink);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (!insideCanvas(p, U)) return;

    bool clear = marksAlone(U);
    splat::CompositeIn ci;
    ci.base = paperOnly ? float4(1.0f) : base.read(c);
    ci.paper = clear ? float3(1.0f) : splat::paperAlbedo(U.surfaceKind, pa.z, pa.w);
    ci.lead = paperOnly ? float3(0.0f) : lead.read(c).xyz;
    ci.oilC = ol.xyz;
    ci.oilV = ol.w;
    ci.dryH = sf.z;
    ci.graphite = sf.x;
    ci.burnish = sf.y;
    float4 inkStain = paperOnly ? float4(0.0f) : stain.read(c);
    ci.stain = inkStain.xyz;
    ci.body = inkStain.w;
    ci.susp = wet.xyz;
    ci.water = wet.w;
    ci.moist = paperOnly ? 0.0f : saturate(coarseAt(field, p, U).z);
    ci.paperH = clear ? 0.5f : pa.x;
    ci.wc = height[i].y;
    ci.hl = height[i - 1].x;     ci.wl = height[i - 1].y;
    ci.hr = height[i + 1].x;     ci.wr = height[i + 1].y;
    ci.hu = height[i - side].x;  ci.wu = height[i - side].y;
    ci.hd = height[i + side].x;  ci.wd = height[i + side].y;

    float4 lit = splat::composite(ci, U.surface, U.light.xyz);
    float3 srgb = splat::linearToSrgb(lit.xyz);
    uint h = splat::hash2i(p.x, p.y, 7u);
    float noise = (splat::h01(h) + splat::h01(splat::hashU(h)) - 1.0f) / 255.0f;
    if (layered) {
        // A layered scrap: the paper's colour (no grain: the layers are
        // pictures, not paint on it), the layers under the open one, the
        // open one as its transparent export lays it, the layers over it.
        // All premultiplied, in sRGB, as a PSD's layers combine.
        float3 col = splat::linearToSrgb(splat::paperAlbedo(U.surfaceKind, pa.z, pa.w));
        float4 under = layersUnder.read(c);
        col = col * (1.0f - under.w) + under.xyz;
        if (!paperOnly) {
            float3 m = saturate(srgb);
            float a = max(saturate(lit.w), 1.0f - min(m.x, min(m.y, m.z)));
            float k = saturate(U.layerOpacity);
            col = max(m - float3(1.0f - a), float3(0.0f)) * k + (1.0f - a * k) * col;
            float4 over = layersOver.read(c);
            col = over.xyz + (1.0f - over.w) * col;
        }
        display.write(splat::f4(clamp(col + float3(noise), float3(0.0f), float3(1.0f)), 1.0f), c);
        return;
    }
    // Triangular dither so smooth washes do not band in 8 bits (not for a
    // transparent export, where untouched paper must stay exactly white).
    float dither = clear ? 0.0f : noise;
    // Alpha: opaque on screen; for an export, how much the paper is hidden.
    display.write(splat::f4(clamp(srgb + float3(dither), float3(0.0f), float3(1.0f)), clear ? lit.w : 1.0f), c);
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

// Bilinear taps averaged over a screen pixel's footprint (n x n).
static inline float4 displayTap(texture2d<float, access::sample> image, float2 cp, float2 size,
                                float footprint, int n)
{
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    if (n == 1) return image.sample(s, cp / size);
    float4 acc = float4(0.0f);
    for (int j = 0; j < n; ++j) {
        for (int i = 0; i < n; ++i) {
            float2 o = (splat::f2(float(i), float(j)) + 0.5f) / float(n) - 0.5f;
            acc += image.sample(s, (cp + o * footprint) / size);
        }
    }
    return acc / float(n * n);
}

fragment float4 f_display(DisplayVertexOut in                     [[stage_in]],
                          constant SplatDisplayUniforms& D        [[buffer(0)]],
                          constant SplatPieceWarp& W              [[buffer(1)]],
                          texture2d<float, access::sample> image  [[texture(0)]],
                          texture2d<float, access::sample> paperOnly [[texture(1)]],
                          texture2d<float, access::sample> marks  [[texture(2)]],
                          texture2d<float, access::sample> pBase  [[texture(3)]],
                          texture2d<float, access::sample> pSurf  [[texture(4)]],
                          texture2d<float, access::sample> pStain [[texture(5)]],
                          texture2d<float, access::sample> pLead  [[texture(6)]],
                          texture2d<float, access::sample> under  [[texture(7)]],
                          texture2d<float, access::sample> pTear  [[texture(8)]],
                          texture2d<float, access::sample> gBase  [[texture(9)]],
                          texture2d<float, access::sample> gTear  [[texture(10)]],
                          texture2d<float, access::sample> pOil   [[texture(11)]],
                          texture2d<float, access::sample> over   [[texture(12)]])
{
    const float4 gutter = splat::f4(0.17f, 0.17f, 0.18f, 1.0f);
    // The page may be turned on screen: everything below works on the
    // point as it would be with the page square to the screen.
    float2 pos = in.position.xy;
    if (D.turn.x != 0.0f || D.turn.y != 0.0f) {
        float2 d = pos - D.turnPivot;
        pos = D.turnPivot + splat::f2(D.turn.x * d.x + D.turn.y * d.y, -D.turn.y * d.x + D.turn.x * d.y);
    }
    float2 cp = (pos - D.offset) / D.scale;
    if (cp.x < 0.0f || cp.y < 0.0f || cp.x >= D.canvasSize.x || cp.y >= D.canvasSize.y) {
        return D.backdrop > 0.5f ? float4(0.0f) : gutter;
    }
    if (D.backdrop > 0.5f) {
        // The mixing tray: the marks (composited on white, alpha = how
        // much they hide what is under them) over the tray's picture, as
        // the move preview lays them over the paper. Transparent media
        // multiply, opaque paint covers; outside the tray (its alpha) is
        // clear, so the bar shows through. Premultiplied for the layer.
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float4 m = image.sample(s, cp / D.canvasSize);
        float4 t = under.sample(s, cp / D.canvasSize);
        if (D.wellRadius > 0.0f) {
            // Nothing shows on the rim, only in the well.
            float inside = 1.0f - smoothstep(-1.0f, 1.0f, splat::roundedBoxDistance(cp, D.well, D.wellRadius));
            m = splat::lerp(splat::f4(1.0f, 1.0f, 1.0f, 0.0f), m, inside);
        }
        float3 rgb = splat::lerp(t.xyz * m.xyz, m.xyz, saturate(m.w));
        return splat::f4(rgb * t.w, t.w);
    }
    // A canvas larger than the view is shown smaller than its pixels:
    // average an n x n grid of bilinear taps over the screen pixel's
    // footprint instead of skipping canvas pixels (which would alias).
    float footprint = 1.0f / max(D.scale, 1e-3f);
    int n = clamp(int(ceil(footprint - 0.01f)), 1, 4);
    float4 c;
    if (D.moving < 0.5f) {
        c = displayTap(image, cp, D.canvasSize, footprint, n);
    } else {
        // Dragging with the move tool: the marks (composited on white, alpha =
        // paint hiding the paper) slide over the paper, which stays put.
        // Transparent media multiply; opaque paint covers.
        c = displayTap(paperOnly, cp, D.canvasSize, footprint, n);
        float2 q = cp - D.shift;
        if (q.x >= 0.0f && q.y >= 0.0f && q.x < D.canvasSize.x && q.y < D.canvasSize.y) {
            float4 m = displayTap(marks, q, D.canvasSize, footprint, n);
            if (D.layers > 0.5f) {
                // A layered scrap: the open layer slides as k_composite
                // lays it (over the paper and the layers under it, which
                // stay put), the layers over it stay on top below.
                float a = max(saturate(m.w), 1.0f - min(m.x, min(m.y, m.z)));
                c = splat::f4(max(m.xyz - float3(1.0f - a), float3(0.0f)) + (1.0f - a) * c.xyz, 1.0f);
            } else {
                c = splat::f4(splat::lerp(c.xyz * m.xyz, m.xyz, saturate(m.w)), 1.0f);
            }
        }
        if (D.layers > 0.5f) {
            float4 o = displayTap(over, cp, D.canvasSize, footprint, n);
            c = splat::f4(o.xyz + (1.0f - o.w) * c.xyz, 1.0f);
        }
    }
    if (D.guide > 0.5f) {
        // The guide, over the canvas and under a floating piece: an image
        // laid at its opacity, its colours or (tinted) its darks in the
        // tint and its lights white. Shown only, never drawn into the
        // canvas or an export.
        constexpr sampler s(filter::linear, address::clamp_to_zero);
        constexpr sampler e(filter::linear, address::clamp_to_edge);
        float2 d = cp - D.guideCenter;
        float2 q = splat::f2(dot(D.guideAxisX, d), dot(D.guideAxisY, d)) + D.guideSize * 0.5f;
        if (q.x > -2.0f && q.y > -2.0f && q.x < D.guideSize.x + 2.0f && q.y < D.guideSize.y + 2.0f) {
            float2 uv = q / D.guideSize;
            float4 b = gBase.sample(s, uv) * gTear.sample(e, uv).x;
            float a = saturate(b.w) * saturate(D.guideOpacity);
            if (a > 0.0f) {
                float3 col = max(b.xyz, float3(0.0f)) / max(b.w, 1e-4f);
                if (D.guideTint.w > 0.5f) {
                    float L = saturate(dot(col, splat::f3(0.2126f, 0.7152f, 0.0722f)));
                    col = splat::lerp(D.guideTint.xyz, splat::f3(1.0f, 1.0f, 1.0f), L);
                }
                float3 under = splat::srgbToLinear(c.xyz);
                c = splat::f4(splat::linearToSrgb(splat::lerp(under, col, a)), c.w);
            }
        }
    }
    if (D.floating > 0.5f && D.pieceHome > 0.5f) {
        // Cut marks cropped: the part outside the crop, back where it was
        // lifted from (untorn and as it was), under the piece.
        constexpr sampler s(filter::linear, address::clamp_to_zero);
        float2 dh = cp - D.pieceHomeCenter;
        float2 q = splat::f2(dot(D.pieceHomeAxisX, dh), dot(D.pieceHomeAxisY, dh)) + D.pieceSize * 0.5f;
        float left = pieceCropLeft(q, D.pieceCrop, 1.0f);
        if (left > 0.0f && q.x > -2.0f && q.y > -2.0f && q.x < D.pieceSize.x + 2.0f && q.y < D.pieceSize.y + 2.0f) {
            float2 uv = q / D.pieceSize;
            splat::Piece piece;
            piece.base = pBase.sample(s, uv) * left;
            piece.surf = pSurf.sample(s, uv) * left;
            piece.stain = pStain.sample(s, uv) * left;
            piece.lead = pLead.sample(s, uv) * left;
            piece.oil = pOil.sample(s, uv) * left;
            if (!splat::pieceIsEmpty(piece)) {
                float4 look = splat::pieceLook(piece);
                float3 under = splat::srgbToLinear(c.xyz);
                float3 out = max(look.xyz + under * look.w, float3(0.0f));
                c = splat::f4(splat::linearToSrgb(out), c.w);
            }
        }
    }
    if (D.floating > 0.5f) {
        // A piece floating over the canvas (being placed): folded as it
        // will be where it lands on other marks, over what is shown here.
        constexpr sampler s(filter::linear, address::clamp_to_zero);
        float2 d = cp - D.pieceCenter;
        float2 q0 = splat::f2(dot(D.pieceAxisX, d), dot(D.pieceAxisY, d)) + D.pieceSize * 0.5f;
        // Each copy that may be here, in the order they are placed.
        splat::PieceCopies copies = splat::pieceCopiesAt(q0, D.pieceSize, D.pieceStepX, D.pieceStepY, D.pieceGrid,
                                                         2.0f + D.pieceWarp);
        for (int ky = copies.lo.y; ky <= copies.hi.y; ++ky)
        for (int kx = copies.lo.x; kx <= copies.hi.x; ++kx) {
            float2 off = D.pieceWarp > 0.0f ? W.offset[splat::pieceCopyIndex(kx, ky, D.pieceGrid)] : float2(0.0f);
            float2 q = q0 - splat::pieceCopyShift(kx, ky, D.pieceStepX, D.pieceStepY, off);
            if (q.x > -2.0f && q.y > -2.0f && q.x < D.pieceSize.x + 2.0f && q.y < D.pieceSize.y + 2.0f) {
                float2 uv = q / D.pieceSize;
                // What tearing has left of it (see samplePiece).
                constexpr sampler e(filter::linear, address::clamp_to_edge);
                float left = pTear.sample(e, uv).x * pieceCropLeft(q, D.pieceCrop, 0.0f);
                splat::Piece piece;
                piece.base = pBase.sample(s, uv) * left;
                piece.surf = pSurf.sample(s, uv) * left;
                piece.stain = pStain.sample(s, uv) * left;
                piece.lead = pLead.sample(s, uv) * left;
                piece.oil = pOil.sample(s, uv) * left;
                piece = splat::pieceAdjusted(piece, D.pieceHue, D.pieceTint);
                if (!splat::pieceIsEmpty(piece)) {
                    float4 look = splat::pieceLook(piece);
                    float3 under = splat::srgbToLinear(c.xyz);
                    float3 out = max(look.xyz + under * look.w, float3(0.0f));
                    c = splat::f4(splat::linearToSrgb(out), c.w);
                }
            }
        }
    }
    if (D.fold > 0.5f) {
        // A notebook page's fold: a gray line down the middle, about 2.5
        // drawable pixels (a little over 1 point) wide with soft edges.
        // Shown only, never drawn into the canvas or an export.
        float dx = abs(pos.x - (D.offset.x + 0.5f * D.canvasSize.x * D.scale));
        float a = 0.5f * saturate(1.75f - dx);
        c = splat::f4(mix(c.xyz, float3(0.45f), a), c.w);
    }
    // The canvas's edge: where it lies on screen, cut to D.frame when one
    // is given (the renderer gives the page's own place, so nothing is cut
    // and a zoomed page spreads under the bars). Outside is the gutter,
    // with rounded corners when asked (antialiased).
    float2 lo = D.offset, hi = D.offset + D.canvasSize * D.scale;
    if (D.frame.z > D.frame.x) {
        lo = max(lo, D.frame.xy);
        hi = min(hi, D.frame.zw);
    }
    {
        float2 halfSize = max(0.5f * (hi - lo), float2(0.0f));
        float2 centre = 0.5f * (lo + hi);
        float r = min(max(D.radius, 0.0f), min(halfSize.x, halfSize.y));
        float2 q = abs(pos - centre) - (halfSize - r);
        float d = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - r;
        c = mix(c, gutter, saturate(d + 0.5f));
    }
    return c;
}

// ---------------------------------------------------------------------------
// A rubber stamp pressed on the page (see splat::stampInk): its ink joins
// the dried ink (stain) on the tiles under it, as a coat of transparent
// ink does. The face is the stamp's picture (TEX_STAMP, r = raised).
// ---------------------------------------------------------------------------
kernel void k_stamp(constant SplatUniforms& U                   [[buffer(BUF_UNIFORMS)]],
                    constant SplatStampUniforms& S              [[buffer(BUF_STAMP)]],
                    device const uint* tiles                    [[buffer(BUF_TILES)]],
                    texture2d<float, access::sample> face       [[texture(TEX_STAMP)]],
                    texture2d<float, access::read> paper        [[texture(TEX_PAPER)]],
                    texture2d<float, access::read_write> stain  [[texture(TEX_STAIN)]],
                    uint2 tg [[threadgroup_position_in_grid]],
                    uint2 tid [[thread_position_in_threadgroup]])
{
    int2 p = tilePixel(tiles[tg.x], tid);
    if (!insideCanvas(p, U)) return;
    float2 cp = splat::toF2(p) + 0.5f;
    float2 d = cp - S.center;
    float2 q = splat::f2(dot(S.axisX, d), dot(S.axisY, d)) + S.size * 0.5f;
    // The cut's wander reaches a few pixels past the drawn shape.
    if (q.x < -4.0f || q.y < -4.0f || q.x > S.size.x + 4.0f || q.y > S.size.y + 4.0f) return;
    constexpr sampler bilinear(filter::linear, address::clamp_to_zero);
    float2 inv = 1.0f / S.size;
    float2 fq = splat::stampFacePoint(q, S);
    float m = face.sample(bilinear, fq * inv).x;
    if (m <= 0.002f) return;
    float ring = 0.0f;
    for (int k = 0; k < 8; ++k) {
        float a = float(k) * 0.78539816f;
        ring += face.sample(bilinear, (fq + splat::STAMP_RIM * splat::f2(cos(a), sin(a))) * inv).x;
    }
    ring *= 0.125f;
    uint2 c = splat::toU2(p);
    float amount = splat::stampInk(q, cp, m, ring, paper.read(c), U.surface.tooth, S);
    if (amount <= 0.0f) return;
    float4 st = stain.read(c);
    float3 density = splat::inkDensity(S.color.xyz);
    float body = splat::inkScatter(S.color.xyz) * amount;
    stain.write(splat::halfDither(splat::f4(st.xyz + density * amount, st.w + body), ditherSeed(p, U) + 7U), c);
}
