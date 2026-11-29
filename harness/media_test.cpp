// Small deterministic swatches through the CPU mirror of the Metal kernels.
#include "engine.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>

namespace {

int failures = 0;

void check(bool passes, const char* message)
{
    if (passes) return;
    std::fprintf(stderr, "FAIL: %s\n", message);
    ++failures;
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

struct PencilReading { double mean, deviation; };

PencilReading pencilLine(float pressure)
{
    Engine e;
    e.init(96, 40, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_PENCIL;
    e.U.tool.radius = 4;
    e.U.tool.load = 1;
    std::vector<SplatDab> line;
    for (int x = 10; x <= 85; ++x) {
        auto d = contact(float(x), 20, pressure);
        d.ds = 1;
        d.dt = 1.0f / 300;
        d.speed = 300;
        line.push_back(d);
        if (line.size() == 3) {
            e.pencil(line);
            line.clear();
        }
    }
    e.pencil(line);
    std::vector<uint8_t> image;
    e.composite(image);
    double sum = 0, squares = 0;
    int n = 0;
    for (int x = 18; x < 78; ++x) {
        for (int y : {19, 20}) {
            double gray = image[(y * e.W + x) * 3 + 1];
            sum += gray;
            squares += gray * gray;
            ++n;
        }
    }
    double mean = sum / n;
    return {mean, std::sqrt(squares / n - mean * mean)};
}

struct InkReading { double water, pigment, outside, filmLifetime; };

InkReading inkSpot(int surface, float water, float pressure, float dt)
{
    Engine e;
    e.init(64, 64, surface, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 10;
    e.U.tool.load = 1;
    e.U.tool.water = water;
    e.U.tool.color = {.04f, .13f, .4f, 1};
    auto d = contact(32, 32, pressure);
    d.dt = 1.0f / 60;
    e.inkDeposit({d, d, d});   // 50 ms of contact at the same spot
    auto initial = e.inkA.d;
    InkReading result{};
    for (auto pixel : initial) {
        result.water += pixel.w;
        result.pigment += pixel.x;
    }
    check(result.water > 0 && result.pigment > 0, "the brush deposited water and pigment");
    // Water in the fibres can outlast the surface film. Time the film itself.
    for (int step = 0; step < 30 / dt; ++step) {
        e.inkSimStep(dt);
        result.filmLifetime += dt;
        if (std::none_of(e.inkA.d.begin(), e.inkA.d.end(), [](float4 px){ return px.w > 0; })) break;
    }
    double dryPigment = 0;
    bool valid = true;
    for (size_t i = 0; i < initial.size(); ++i) {
        auto st = e.stain.d[i];
        valid &= std::isfinite(st.x) && st.x >= 0 && e.inkA.d[i].w == 0;
        dryPigment += st.x;
        if (initial[i].w == 0) result.outside += st.x;
    }
    check(valid, "surface film dries naturally, leaving finite nonnegative stain");
    check(std::abs(dryPigment - result.pigment) < result.pigment * .005,
          "flow, settling and drying conserve deposited pigment within 0.5%");
    result.outside /= result.pigment;
    std::printf("surface %d, water %.2f, pressure %.2f, %.0f Hz: %6.2f film, %6.2f pigment, %.1f%% moved beyond nib, %.2f s to dry\n",
                surface, water, pressure, 1 / dt, result.water, result.pigment, result.outside * 100, result.filmLifetime);
    return result;
}

// A narrow ink touch across a previously painted clear wash should carry
// colour into the surrounding water before it sets.
void wetInWet()
{
    Engine e;
    e.init(48, 48, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 14;
    e.U.tool.load = 1;
    e.U.tool.water = 1;
    e.U.tool.color = {1, 1, 1, 1};
    auto d = contact(24, 24, .8f);
    d.dt = 1.0f / 60;
    e.inkDeposit({d, d, d});
    e.U.tool.radius = 4;
    e.U.tool.color = {.1f, .2f, .7f, 1};
    e.inkDeposit({d, d});
    auto initial = e.inkA.d;
    for (int i = 0; i < 30; ++i) e.inkSimStep(1.0f / 120);
    double carried = 0, total = 0;
    for (size_t i = 0; i < initial.size(); ++i) {
        total += initial[i].x;
        if (initial[i].w > 0 && initial[i].x == 0) carried += e.inkA.d[i].x;
    }
    check(total > 0 && carried > .02 * total, "suspended pigment flows into an intersecting wash within 250 ms");
}

} // namespace

int main()
{
    auto light = pencilLine(.2f), medium = pencilLine(.50f), heavy = pencilLine(1.0f);
    std::printf("pencil, centre sRGB (mean ± SD): %.1f ± %.1f, %.1f ± %.1f, %.1f ± %.1f\n",
                light.mean, light.deviation, medium.mean, medium.deviation, heavy.mean, heavy.deviation);
    check(light.mean > medium.mean + 20 && medium.mean > heavy.mean + 20, "pressure produces distinct pencil values");
    check(heavy.mean < 50, "firm graphite reaches near-black in one pass");
    check(medium.deviation > 5, "the middle of a pencil stroke has visible tonal variation");

    wetInWet();
    InkReading wash[3];
    for (int s = 0; s < 3; ++s) {
        auto neat = inkSpot(s, 0, .65f, 1.0f / 60);
        wash[s] = inkSpot(s, 1, .65f, 1.0f / 60);
        check(wash[s].water > neat.water && wash[s].pigment < neat.pigment, "adding water dilutes the deposited film");
        check(wash[s].filmLifetime > neat.filmLifetime, "a wash stays wet longer than straight ink");
        check(wash[s].outside > neat.outside + .01, "more of the pigment moves beyond the initial dab in a wash");
    }
    check(wash[SPLAT_SURFACE_GRAPH].filmLifetime < wash[SPLAT_SURFACE_FLAT].filmLifetime,
          "uncoated graph paper soaks up a wash sooner than sized Bristol");
    auto lightInk = inkSpot(SPLAT_SURFACE_FLAT, 1, .2f, 1.0f / 60);
    check(lightInk.water < wash[0].water * .5, "pressing opens the ink brush belly and delivers more fluid");
    auto highRate = inkSpot(SPLAT_SURFACE_FLAT, 1, .65f, 1.0f / 120);
    check(std::abs(highRate.outside - wash[0].outside) < .06 && std::abs(highRate.filmLifetime - wash[0].filmLifetime) < .3,
          "ink spread and drying time are similar at 60 and 120 Hz");
    return failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
