// The other end of each tool (a double tap on the Pencil's barrel): the
// pencil eraser, the ink brush eraser and the oil brush's solvent, through
// the CPU mirror of the kernels. Writes before/after swatches to the
// directory given as the first argument (PPM).
#include "engine.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <string>

namespace {

int failures = 0;

void check(bool passes, const char* message)
{
    std::printf("%s %s\n", passes ? "ok  " : "FAIL", message);
    if (!passes) ++failures;
}

SplatDab contact(float x, float y, float pressure)
{
    SplatDab d{};
    d.pos = {x, y};
    d.dir = {1, 0};
    d.azimuth = {0, 1};
    d.altitude = 1.45f;
    d.pressure = pressure;
    d.reservoir = 1;
    d.seed = 0.271f;
    return d;
}

// A horizontal stroke; `pressure(t)` over t = 0..1 along it.
template <class P>
std::vector<SplatDab> line(float x0, float x1, float y, float step, P pressure, float seed = 0.271f)
{
    std::vector<SplatDab> dabs;
    float travel = 0;
    for (float x = x0; x <= x1; x += step) {
        auto d = contact(x, y, pressure((x - x0) / std::max(x1 - x0, 1.0f)));
        d.ds = step;
        d.dt = step / 300.0f;
        d.speed = 300;
        d.travel = travel;
        d.seed = seed;
        travel += step;
        dabs.push_back(d);
    }
    return dabs;
}

void save(const Engine& e, const std::string& dir, const char* name)
{
    if (dir.empty()) return;
    std::vector<uint8_t> rgb;
    e.composite(rgb);
    std::string path = dir + "/" + name + ".ppm";
    FILE* f = std::fopen(path.c_str(), "wb");
    if (!f) return;
    std::fprintf(f, "P6\n%d %d\n255\n", e.W, e.H);
    std::fwrite(rgb.data(), 1, rgb.size(), f);
    std::fclose(f);
}

struct Stats { double mean, sd; int n; };

template <class F>
Stats stats(const Engine& e, int x0, int x1, int y0, int y1, F value)
{
    double s = 0, s2 = 0;
    int n = 0;
    for (int y = y0; y < y1; ++y)
        for (int x = x0; x < x1; ++x) {
            double v = value(x, y);
            s += v;
            s2 += v * v;
            ++n;
        }
    double m = s / std::max(n, 1);
    return {m, std::sqrt(std::max(s2 / std::max(n, 1) - m * m, 0.0)), n};
}

// Pencil: a shaded band, then the eraser end along part of it, at the
// same size.
void pencil(const std::string& dir)
{
    Engine e;
    e.init(320, 120, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_PENCIL;
    e.U.tool.radius = 5;
    e.U.tool.load = 1;
    for (int y = 20; y <= 100; y += 4) e.pencil(line(16, 304, float(y), 2.6f, [](float) { return .8f; }));
    save(e, dir, "pencil_before");
    auto g = [&](int x, int y) { return double(e.surf.read(x, y).x); };
    Stats core0 = stats(e, 60, 280, 56, 64, g), away0 = stats(e, 60, 280, 24, 32, g);

    e.U.tool.erase = 1;
    e.pencil(line(40, 300, 60, 2.6f, [](float) { return .8f; }));
    e.pencil(line(40, 300, 86, 2.6f, [](float t) { return .15f + .85f * t; }));
    save(e, dir, "pencil_after");
    Stats core1 = stats(e, 60, 280, 58, 62, g), away1 = stats(e, 60, 280, 24, 32, g);
    std::printf("pencil eraser: graphite in its path %.3f -> %.3f (sd %.3f), away %.3f -> %.3f\n",
                core0.mean, core1.mean, core1.sd, away0.mean, away1.mean);
    check(core1.mean < .45 * core0.mean, "the pencil eraser takes most of the graphite in its path");
    check(core1.mean > .02 * core0.mean && core1.sd > .25 * core1.mean,
          "it leaves the grain: what remains is uneven, not a clean hole");
    check(std::abs(away1.mean - away0.mean) < 1e-6, "it leaves the rest of the shading alone");
    // Light at the start of the second pass, firm at its end.
    Stats light = stats(e, 50, 90, 84, 88, g), firm = stats(e, 250, 290, 84, 88, g);
    check(firm.mean < light.mean, "pressing harder erases more");
}

// Ink: a dried band and a wet one; the brush eraser along both with its
// pressure rising, so its mark should widen like a brush stroke.
void ink(const std::string& dir)
{
    Engine e;
    e.init(320, 160, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 12;
    e.U.tool.load = .9f;
    e.U.tool.water = 0;
    e.U.tool.presence = .5f;
    e.U.tool.color = splat::f4(.004f, .004f, .005f, 1);
    for (int y = 20; y <= 64; y += 8) {
        e.beginInkStroke(0);
        e.inkDeposit(line(16, 304, float(y), 4, [](float) { return .9f; }));
    }
    e.dryAll();
    for (int y = 96; y <= 140; y += 8) {
        e.beginInkStroke(0);
        e.inkDeposit(line(16, 304, float(y), 4, [](float) { return .9f; }));
    }
    for (int i = 0; i < 6; ++i) e.inkSimStep(1.0f / 60);
    save(e, dir, "ink_before");
    auto dens = [&](int x, int y) { float4 s = e.stain.read(x, y), w = e.ink.read(x, y); return double(s.x + s.y + s.z + w.x + w.y + w.z); };
    auto width = [&](int x, int y0, int y1, double floor) {
        int n = 0;
        for (int y = y0; y < y1; ++y) n += dens(x, y) < floor;
        return n;
    };
    Stats dry0 = stats(e, 40, 280, 40, 46, dens);
    Stats wet0 = stats(e, 40, 280, 116, 122, dens);
    double floorDry = .4 * dry0.mean;

    e.U.tool.erase = 1;
    e.inkDeposit(line(20, 300, 43, 3, [](float t) { return .08f + .92f * t; }, .61f));
    e.inkDeposit(line(20, 300, 119, 3, [](float) { return .8f; }, .61f));
    save(e, dir, "ink_after");
    for (int i = 0; i < 120; ++i) e.inkSimStep(1.0f / 60);
    save(e, dir, "ink_after_2s");
    Stats dry1 = stats(e, 240, 280, 41, 45, dens);
    Stats wet1 = stats(e, 60, 280, 117, 121, dens);
    int thin = width(60, 20, 68, floorDry), wide = width(280, 20, 68, floorDry);
    std::printf("ink eraser: dried band %.2f -> %.2f, wet band %.2f -> %.2f, cleared width %d px light, %d px firm\n",
                dry0.mean, dry1.mean, wet0.mean, wet1.mean, thin, wide);
    check(dry1.mean < .35 * dry0.mean, "the brush eraser takes dried ink");
    check(wet1.mean < .35 * wet0.mean, "the brush eraser takes wet ink");
    check(wide > 2 * std::max(thin, 1), "a light touch erases a thin line, pressing down a broad one");
    check(wide <= 2 * 12 + 4, "the eraser is no wider than the brush");
}

// Oil: a band of paint left to dry, then a wet band; solvent across both.
void oil(const std::string& dir)
{
    Engine e;
    e.init(320, 160, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_OIL;
    e.U.tool.radius = 14;
    e.U.tool.load = 1;
    e.U.tool.bristles = 30;
    e.U.tool.paintDensity = .5f;
    auto paint = [&](float y, float4 colour) {
        e.U.tool.color = colour;
        auto stroke = line(16, 304, y, 1.2f, [](float) { return .9f; }, .37f + y * .001f);
        e.oilBrushLoad(stroke[0], 1);
        for (auto& d : stroke) e.oilDab(d);
    };
    for (float y : {28.0f, 46.0f}) paint(y, splat::f4(.04f, .12f, .55f, 1));
    e.dryAll();
    for (float y : {104.0f, 122.0f}) paint(y, splat::f4(.65f, .08f, .04f, 1));
    save(e, dir, "oil_before");
    auto cover = [&](int x, int y) {
        float4 b = e.base.read(x, y), o = e.oil.read(x, y);
        return double((1.0f - b.w) + splat::oilCoverage(o.w) * b.w);
    };
    Stats dry0 = stats(e, 60, 280, 32, 42, cover), wet0 = stats(e, 60, 280, 108, 118, cover);
    double vol0 = stats(e, 60, 280, 108, 118, [&](int x, int y) { return double(e.oil.read(x, y).w); }).mean;

    e.U.tool.erase = 1;
    for (float y : {37.0f, 113.0f}) {
        e.U.dab.seed = .5f;
        for (auto& d : line(40, 300, y, 1.2f, [](float) { return .85f; }, .83f)) e.solventDab(d);
    }
    save(e, dir, "oil_after");
    Stats dry1 = stats(e, 60, 280, 32, 42, cover), wet1 = stats(e, 60, 280, 108, 118, cover);
    double vol1 = stats(e, 60, 280, 108, 118, [&](int x, int y) { return double(e.oil.read(x, y).w); }).mean;
    std::printf("solvent: dried paint cover %.2f -> %.2f (sd %.2f), wet cover %.2f -> %.2f (sd %.2f), wet volume %.3f -> %.3f\n",
                dry0.mean, dry1.mean, dry1.sd, wet0.mean, wet1.mean, wet1.sd, vol0, vol1);
    check(dry1.mean < .8 * dry0.mean, "solvent lifts dried paint");
    check(vol1 < .5 * vol0, "solvent lifts wet paint");
    check(dry1.mean > .1 && wet1.mean > .1, "not cleanly: paint stays behind");
    check(dry1.sd > .08 && wet1.sd > .08, "it lifts unevenly");
}

}  // namespace

int main(int argc, char** argv)
{
    std::string dir = argc > 1 ? argv[1] : "";
    pencil(dir);
    ink(dir);
    oil(dir);
    if (failures) std::printf("%d failed\n", failures);
    return failures ? 1 : 0;
}
