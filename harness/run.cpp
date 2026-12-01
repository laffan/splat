// run.cpp - replays a dab stream from strokegen through the CPU engine,
// frame by frame exactly as Renderer.swift schedules GPU work, and writes
// PPM snapshots.
//
// Usage: run <in.dabs> <surface 0-3, +16 dark> <out-prefix> [scale [density [x y w h]]]
//
// A canvas scale s renders the same strokes on an s-times denser canvas,
// as the app does at that resolution: positions, sizes and speeds of the
// dabs are scaled and the physics runs with resScale = s. A density other
// than s draws the strokes magnified on paper of that density (as a crop
// does); x y w h crops to that region (stream pixels) first.

#include "engine.h"
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include <algorithm>
#include <cstdlib>
#include <cmath>

static bool readAll(const char* path, std::vector<uint8_t>& out)
{
    FILE* f = fopen(path, "rb");
    if (!f) return false;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    out.resize(size_t(n));
    size_t got = fread(out.data(), 1, size_t(n), f);
    fclose(f);
    return got == size_t(n);
}

struct Reader {
    const std::vector<uint8_t>& b;
    size_t o = 0;
    bool more() const { return o < b.size(); }
    int32_t i32() { int32_t v; memcpy(&v, &b[o], 4); o += 4; return v; }
    float f32() { float v; memcpy(&v, &b[o], 4); o += 4; return v; }
};

static void writePPM(const std::string& path, int W, int H, const std::vector<uint8_t>& rgb)
{
    FILE* f = fopen(path.c_str(), "wb");
    fprintf(f, "P6 %d %d 255\n", W, H);
    fwrite(rgb.data(), 1, rgb.size(), f);
    fclose(f);
}

// Renderer.redrawDryingFactor (keep the two in step).
static float redrawDryingFactor(float density, float magnification)
{
    const float d = std::max(density, 0.01f);
    const float m = std::max(magnification, 1.0f);
    return powf(d, d >= 1.0f ? 0.2f : 0.12f) * powf(std::min(m, 4.0f), 0.6f);
}

int main(int argc, char** argv)
{
    if (argc < 4) { fprintf(stderr, "usage: run <in.dabs> <surface> <out-prefix> [scale [density [x y w h]]]\n"); return 1; }
    float scale = argc > 4 ? float(atof(argv[4])) : 1.0f;
    if (!(scale > 0.0f)) scale = 1.0f;
    float density = argc > 5 ? float(atof(argv[5])) : scale;
    if (!(density > 0.0f)) density = scale;
    bool cropped = argc > 9;
    float cropX = cropped ? float(atof(argv[6])) : 0.0f, cropY = cropped ? float(atof(argv[7])) : 0.0f;
    std::vector<uint8_t> buf;
    if (!readAll(argv[1], buf)) { fprintf(stderr, "cannot read %s\n", argv[1]); return 1; }
    int surface = atoi(argv[2]);
    std::string prefix = argv[3];

    Reader r{buf};
    if (memcmp(buf.data(), "SPLD", 4) != 0) { fprintf(stderr, "bad magic\n"); return 1; }
    r.o = 4;
    if (r.i32() != 3) { fprintf(stderr, "dab stream version 3 expected; rerun strokegen\n"); return 1; }
    int W = int(r.i32() * scale + 0.5f), H = int(r.i32() * scale + 0.5f);
    if (cropped) { W = int(float(atof(argv[8])) * scale + 0.5f); H = int(float(atof(argv[9])) * scale + 0.5f); }

    Engine e;
    e.init(W, H, surface, 264.0f / 25.4f * density, density);
    // Tuning: SPLAT_SWIRL overrides the strength of eddies in standing ink.
    if (getenv("SPLAT_SWIRL")) e.U.surface.swirl = float(atof(getenv("SPLAT_SWIRL")));
    if (getenv("SPLAT_FEATHER")) e.U.surface.feather = float(atof(getenv("SPLAT_FEATHER")));
    // SPLAT_DRY_K scales every drying rate (Renderer's dry-time slider);
    // as Renderer.redrawDryingFactor, drying is sped up on denser canvases
    // and magnified crops so ink stays wet as long as at 1x (SPLAT_RAW_DRY=1
    // leaves it out).
    float dryK = getenv("SPLAT_DRY_K") ? float(atof(getenv("SPLAT_DRY_K"))) : 1.0f;
    if (!getenv("SPLAT_RAW_DRY")) dryK *= redrawDryingFactor(density, scale / density);
    e.U.surface = SplatSurfaceDrying(e.U.surface, dryK);
    if (cropped) {
        e.U.paperOrigin = simd_float2{cropX, cropY} * density;
        e.paperInit();
    }

    int frames = 0;
    std::vector<SplatDab> dabs;
    bool inkMixes = false;
    std::vector<uint8_t> strokeOrigin;   // tiles wet or damp when the ink stroke began
    while (r.more()) {
        int32_t tag = r.i32();
        if (tag != 0x454D5246) { fprintf(stderr, "bad frame tag\n"); return 1; }
        double time = r.f32();
        int32_t flags = r.i32();
        int32_t tool = r.i32();
        float radius = r.f32(), load = r.f32(), water = r.f32(), presence = r.f32();
        float cr = r.f32(), cg = r.f32(), cb = r.f32();
        int32_t surfaceChange = r.i32();
        int32_t snap = r.i32();
        int32_t count = r.i32();
        dabs.resize(size_t(count));
        for (int i = 0; i < count; ++i) {
            SplatDab& d = dabs[size_t(i)];
            d.pos = simd_float2{r.f32(), r.f32()};
            d.dir = simd_float2{r.f32(), r.f32()};
            d.azimuth = simd_float2{r.f32(), r.f32()};
            d.pressure = r.f32(); d.altitude = r.f32(); d.dt = r.f32(); d.ds = r.f32();
            d.speed = r.f32(); d.reservoir = r.f32(); d.seed = r.f32(); d.strokeTime = r.f32();
            d.travel = r.f32(); d.pad1 = r.f32();
            d.pos = (d.pos - simd_float2{cropX, cropY}) * scale; d.ds *= scale; d.speed *= scale; d.travel *= scale;
        }

        e.U.tool.kind = tool;
        e.U.tool.radius = radius * scale;
        e.U.tool.load = load;
        e.U.tool.water = water;
        e.U.tool.presence = presence;
        // Not in the .dabs format: the app's default; a sponge's softness
        // travels in the presence field.
        e.U.tool.paintDensity = tool == SPLAT_TOOL_SPONGE ? presence : 0.5f;
        e.U.tool.color = simd_float4{cr, cg, cb, 1.0f};
        // Not in the .dabs format either: the sponge's outline.
        e.U.tool.shape = getenv("SPLAT_SPONGE_SHAPE") ? float(atof(getenv("SPLAT_SPONGE_SHAPE"))) : 0.0f;
        // Bristles follow the brush's size on the paper.
        e.U.tool.bristles = std::max(16.0f, std::min(radius * scale / density * 0.5f, 80.0f));

        if (flags & 4) e.dryAll();
        if (surfaceChange >= 0) {
            e.setSurface(surfaceChange);
            e.U.surface = SplatSurfaceDrying(e.U.surface, dryK);
        }

        if (tool == SPLAT_TOOL_PENCIL) {
            e.pencil(dabs);
        } else if (tool == SPLAT_TOOL_INK) {
            // As Renderer: the brush lays its own ink, and once it reaches
            // ink or paint that was there when the stroke began, or
            // water-soluble pencil, its tip mixes with wet ink and drags
            // paint for the rest of the stroke.
            if ((flags & 1) && !dabs.empty()) {
                e.oilBrushLoad(dabs[0], load, SPLAT_EXCHANGE_INK);
                inkMixes = false;
                strokeOrigin = e.trackedWithHalo(time);
                e.stirTiles = strokeOrigin;   // as Renderer: bit 31 of the tile bins
            }
            e.inkDeposit(dabs, time);
            for (const SplatDab& d : dabs) {
                Rect r = e.dabRect({d}, radius * scale * 1.42f + 3.0f);
                for (int y = r.y0; y < r.y1 && !inkMixes; y += 2)
                    for (int x = r.x0; x < r.x1 && !inkMixes; x += 2)
                        inkMixes = e.oil.read(x, y).w > 0.0f || strokeOrigin[size_t(e.tileOf(x, y))]
                                   || (e.soluble.read(x, y).x > 0.0f && e.surf.read(x, y).x > 0.0f);
                if (inkMixes) e.brushDab(d, SPLAT_EXCHANGE_INK, time);
            }
        } else if (tool == SPLAT_TOOL_SPONGE) {
            // As Renderer: the sponge drinks wet ink, then smears wet ink and
            // paint and smudges pencil, starting clean each stroke.
            if ((flags & 1) && !dabs.empty()) e.oilBrushLoad(dabs[0], load, SPLAT_EXCHANGE_SPONGE);
            e.inkDeposit(dabs, time);
            for (const SplatDab& d : dabs) e.brushDab(d, SPLAT_EXCHANGE_SPONGE, time);
        } else if (tool == SPLAT_TOOL_OIL) {
            // As Renderer: a stroke that resumes part-way loads what was left.
            if ((flags & 1) && !dabs.empty())
                e.oilBrushLoad(dabs[0], load * std::min(1.0f, dabs[0].reservoir / std::max(load, 0.05f)));
            for (const SplatDab& d : dabs) e.oilDab(d, time);
        }
        e.inkFrame(time);

        ++frames;
        if (getenv("SPLAT_STATS") && frames % 30 == 0) {
            float maxH = 0, sumH = 0, maxM = 0; long wetN = 0;
            for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) {
                float h = e.ink.read(x, y).w, m = e.moistureAt(x, y);
                if (h > 0) { wetN++; sumH += h; maxH = std::max(maxH, h); }
                maxM = std::max(maxM, m);
            }
            fprintf(stderr, "f%5d wet=%7ld meanH=%.3f maxH=%.3f maxM=%.3f fineTiles=%ld coarseTiles=%ld\n", frames, wetN,
                    wetN ? sumH / wetN : 0.0f, maxH, maxM, e.fineTileSteps, e.coarseTileSteps);
        }
        if (snap >= 0 && getenv("SPLAT_RAW")) {
            // Stain and suspended pigment sums, as greys, for tuning.
            std::vector<uint8_t> g(size_t(W) * H * 3);
            for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) {
                simd_float4 st = e.stain.read(x, y), in = e.ink.read(x, y);
                float a = st.x + st.y + st.z, b = in.x + in.y + in.z;
                size_t i = (size_t(y) * W + x) * 3;
                g[i] = uint8_t(255 * std::exp(-a / 12)); g[i + 1] = uint8_t(255 * std::exp(-b / 12)); g[i + 2] = uint8_t(std::min(255.0f, in.w * 800));
            }
            writePPM(prefix + "_raw" + std::to_string(snap) + ".ppm", W, H, g);
        }
        if (snap >= 0 && getenv("SPLAT_STAINF")) {
            // Stain sum and suspended pigment sum as raw floats (analysis).
            std::vector<float> f(size_t(e.W) * e.H * 2);
            for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) {
                simd_float4 st = e.stain.read(x, y), in = e.ink.read(x, y);
                f[(size_t(y) * e.W + x) * 2] = st.x + st.y + st.z;
                f[(size_t(y) * e.W + x) * 2 + 1] = in.x + in.y + in.z;
            }
            FILE* fp = fopen((prefix + "_stain" + std::to_string(snap) + ".f32").c_str(), "wb");
            fwrite(f.data(), sizeof(float), f.size(), fp);
            fclose(fp);
        }
        if (snap >= 0 && getenv("SPLAT_CSTATS")) {
            std::vector<float> cs;
            for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) {
                simd_float4 v = e.ink.read(x, y);
                if (v.w > 0.012f) cs.push_back((v.x + v.y + v.z) / v.w);
            }
            std::sort(cs.begin(), cs.end());
            if (!cs.empty())
                fprintf(stderr, "snap %d: %zu wet, strength p10 %.3f p50 %.3f p90 %.3f p99 %.3f max %.3f\n", snap, cs.size(),
                        cs[cs.size() / 10], cs[cs.size() / 2], cs[cs.size() * 9 / 10], cs[cs.size() * 99 / 100], cs.back());
        }
        if (snap >= 0) {
            std::vector<uint8_t> rgb;
            e.composite(rgb);
            std::string path = prefix + "_" + std::to_string(snap) + ".ppm";
            writePPM(path, W, H, rgb);
            fprintf(stderr, "frame %d: wrote %s\n", frames, path.c_str());
            if (getenv("SPLAT_EXPORT")) {
                std::vector<uint8_t> rgba;
                e.compositeClear(rgba);
                std::string pam = prefix + "_" + std::to_string(snap) + "_clear.pam";
                FILE* f = fopen(pam.c_str(), "wb");
                fprintf(f, "P7\nWIDTH %d\nHEIGHT %d\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n", W, H);
                fwrite(rgba.data(), 1, rgba.size(), f);
                fclose(f);
            }
        }
    }
    if (e.oldSolverTiles > 0)
        fprintf(stderr, "ink work: fine %ld + coarse %ld tile-steps, %ld tile composites; "
                        "previous solver: %ld tile-steps and composites (%.1fx / %.1fx)\n",
                e.fineTileSteps, e.coarseTileSteps, e.compositeTiles, e.oldSolverTiles,
                double(e.oldSolverTiles) / std::max(1L, e.fineTileSteps),
                double(e.oldSolverTiles) / std::max(1L, e.compositeTiles));
    return 0;
}
