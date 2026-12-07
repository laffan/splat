// A pencil test sheet, one column per grade: a pressure ramp, light,
// medium and heavy lines, hatching with cross-hatching over half of it,
// and shading with the side of the lead. Writes PPMs to the directory
// given as the first argument.
//
// Usage: pencil_preview <dir> [surface] [scale]
//   Columns, left to right: the pencil as recorded by older versions
//   (hardness -1), then 8B, 4B, 2B, HB, H, 2H, 4H and 6H.
#include "engine.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <string>
#include <vector>

using namespace splat;

namespace {

struct Pen {
    float radius;        // canvas pixels (the size slider's radius)
    float hardness;      // -1 = before grades, 0 = 8B .. 1 = 6H
};

// StrokeEngine.spacing(for:) for the pencil.
float spacing(float R, float p) { return std::max(0.5f, 0.52f * R * (0.52f + 0.48f * p)); }

// A stroke along `path(t)`, t = 0..1, with pressure `pressure(t)`, walked
// at the pencil's dab spacing; drawn in batches of 32 dabs as the app's
// tile kernel does.
void stroke(Engine& e, const Pen& pen, std::function<float2(float)> path, std::function<float(float)> pressure,
            float seed, float altitude = 1.25f, float2 azimuth = float2{0.6f, 0.8f}, float speed = 450.0f)
{
    std::vector<SplatDab> dabs;
    float travel = 0;
    float t = 0;
    float2 prev = path(0);
    float carry = spacing(pen.radius, pressure(0));
    const float dt = 1.0f / 2000.0f;
    while (t <= 1.0f) {
        float t2 = std::min(t + dt, 1.0f);
        float2 q = path(t2);
        float seg = length(q - prev);
        carry += seg;
        travel += seg;
        float p = pressure(t2);
        float s = spacing(pen.radius, p);
        if (carry >= s && seg > 0) {
            SplatDab d{};
            d.pos = q;
            float2 dir = (q - prev) / seg;
            d.dir = dir;
            float az = length(azimuth);
            d.azimuth = azimuth / std::max(az, 1e-6f);
            d.pressure = p;
            d.altitude = altitude;
            d.ds = carry;
            d.dt = carry / speed;
            d.speed = speed;
            d.reservoir = 1;
            d.seed = seed;
            d.travel = travel;
            dabs.push_back(d);
            carry = 0;
        }
        prev = q;
        if (t2 >= 1.0f) break;
        t = t2;
    }
    for (size_t i = 0; i < dabs.size(); i += 32) {
        std::vector<SplatDab> batch(dabs.begin() + long(i), dabs.begin() + long(std::min(i + 32, dabs.size())));
        e.pencil(batch);
    }
}

float2 line(float2 a, float2 b, float t) { return a + (b - a) * t; }

void column(Engine& e, const Pen& pen, float x0, float w, float s, unsigned& seedN)
{
    auto seed = [&]() { seedN = seedN * 1664525u + 1013904223u; return float(seedN >> 8) / 16777216.0f; };
    float x1 = x0 + w;
    e.U.tool.kind = SPLAT_TOOL_PENCIL;
    e.U.tool.radius = pen.radius;
    e.U.tool.color = simd_float4{0.004f, 0.0043f, 0.0052f, 1.0f};
    e.U.tool.erase = 0;
#ifndef PENCIL_LEGACY_ONLY
    e.U.tool.hardness = pen.hardness;
#endif
    // A pressure ramp, light to heavy, along a gentle wave.
    stroke(e, pen, [=](float t) { return float2{x0 + 6 * s + (w - 12 * s) * t, 22 * s + 6 * s * std::sin(t * 6.2832f)}; },
           [](float t) { return 0.04f + 0.96f * t; }, seed());
    // Light, medium and heavy straight lines, each a little curved.
    float ps[3] = {0.22f, 0.5f, 0.92f};
    for (int i = 0; i < 3; ++i) {
        float y = (48 + 16 * i) * s;
        stroke(e, pen, [=](float t) { return float2{x0 + 8 * s + (w - 16 * s) * t, y + 2 * s * t * t}; },
               [=](float t) { return ps[i] * (0.85f + 0.15f * std::sin(3.14159f * t)); }, seed());
    }
    // Hatching, then cross-hatching over its lower half.
    for (int i = 0; i < 10; ++i) {
        float y = (104 + 6.0f * i) * s;
        stroke(e, pen, [=](float t) { return line(float2{x0 + 10 * s, y + 6 * s}, float2{x1 - 10 * s, y - 6 * s}, t); },
               [](float t) { return 0.5f * (0.75f + 0.25f * std::sin(3.14159f * t)); }, seed(), 1.25f,
               float2{0.6f, 0.8f}, 900.0f);
    }
    for (int i = 0; i < 14; ++i) {
        float x = x0 + (14 + 9.0f * i) * s;
        if (x > x1 - 12 * s) break;
        stroke(e, pen, [=](float t) { return line(float2{x - 5 * s, 134 * s}, float2{x + 5 * s, 166 * s}, t); },
               [](float t) { return 0.5f * (0.75f + 0.25f * std::sin(3.14159f * t)); }, seed(), 1.25f,
               float2{0.6f, 0.8f}, 900.0f);
    }
    // Shading with the side of the lead: a back-and-forth scribble.
    stroke(e, pen, [=](float t) {
               float u = t * 9.0f;
               float k = std::floor(u), f = u - k;
               float xa = x0 + 12 * s, xb = x1 - 12 * s;
               float xx = int(k) % 2 == 0 ? xa + (xb - xa) * f : xb - (xb - xa) * f;
               return float2{xx, (186 + 3.2f * u) * s};
           },
           [](float) { return 0.55f; }, seed(), 0.55f, float2{-0.2f, 1.0f}, 700.0f);
}

void save(const Engine& e, const std::string& path)
{
    std::vector<uint8_t> rgb;
    e.composite(rgb);
    FILE* f = std::fopen(path.c_str(), "wb");
    if (!f) return;
    std::fprintf(f, "P6\n%d %d\n255\n", e.W, e.H);
    std::fwrite(rgb.data(), 1, rgb.size(), f);
    std::fclose(f);
}

}  // namespace

int main(int argc, char** argv)
{
    std::string dir = argc > 1 ? argv[1] : ".";
    int surface = argc > 2 ? std::atoi(argv[2]) : SPLAT_SURFACE_WATERCOLOR;
    float s = argc > 3 ? float(std::atof(argv[3])) : 1.0f;
    struct Col { const char* name; float h; };
    std::vector<Col> cols = {{"before", -1.0f}, {"8B", 0.0f / 15}, {"4B", 4.0f / 15}, {"2B", 6.0f / 15},
                             {"HB", 8.0f / 15}, {"H", 10.0f / 15}, {"2H", 11.0f / 15}, {"4H", 13.0f / 15},
                             {"6H", 15.0f / 15}};
#ifdef PENCIL_LEGACY_ONLY
    cols.resize(1);
#endif
    const float w = 150.0f;
    Engine e;
    e.init(int(w * s * cols.size()), int(232 * s), surface, 264.0f / 25.4f * s, s);
    unsigned seedN = 12345u;
    for (size_t i = 0; i < cols.size(); ++i) {
        column(e, Pen{3.5f * s, cols[i].h}, float(i) * w * s, w * s, s, seedN);
    }
    save(e, dir + "/pencil_sheet_" + std::to_string(surface) + ".ppm");
    return 0;
}
