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

// Verify both the mobile and fixed pigment on every solver step. A clamp
// hiding a negative flux at one edge should show up as a mass gain here.
bool conserved(const Engine& e, const double (&deposited)[3])
{
    double mass[3]{};
    for (size_t i = 0; i < e.inkA.d.size(); ++i) {
        float4 ink = e.inkA.d[i], stain = e.stain.d[i];
        if (!(ink.w >= 0 && std::isfinite(ink.w) &&
              e.moistA.d[i].x >= 0 && e.moistA.d[i].x <= 1.00001f)) return false;
        for (int c = 0; c < 3; ++c) {
            if (!(ink[c] >= 0 && stain[c] >= 0)) return false;
            mass[c] += ink[c] + stain[c];
        }
    }
    for (int c = 0; c < 3; ++c)
        if (!(std::abs(mass[c] - deposited[c]) <= .005 * deposited[c] + .00001)) return false;
    return true;
}

InkReading inkSpot(int surface, float water, float pressure, float dt, bool dropFrames = false, bool corner = false)
{
    Engine e;
    e.init(64, 64, surface, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 10;
    e.U.tool.load = 1;
    e.U.tool.water = water;
    e.U.tool.color = {.04f, .13f, .4f, 1};
    auto d = contact(corner ? 0.5f : 32.0f, corner ? 63.5f : 32.0f, pressure);
    d.dt = 1.0f / 60;
    e.inkDeposit({d, d, d});   // 50 ms of contact at the same spot
    auto initial = e.inkA.d;
    InkReading result{};
    double deposited[3]{};
    for (auto pixel : initial) {
        for (int c = 0; c < 3; ++c) deposited[c] += pixel[c];
        result.water += pixel.w;
        result.pigment += pixel.x;
    }
    check(result.water > 0 && result.pigment > 0, "the brush deposited water and pigment");
    // Water in the fibres can outlast the surface film. Time the film itself.
    for (int step = 0; step < 30 / dt; ++step) {
        float interval = dropFrames && step % 6 == 0 ? 3 * dt : dt;
        // Also exercise the integration subdivision used after a missed vsync.
        int steps = dropFrames ? SplatInkAdvance(interval).count : 1;
        for (int j = 0; j < steps; ++j) {
            e.inkSimStep(interval / steps);
            check(conserved(e, deposited), "pigment conserved, fields finite and nonnegative through drying");
        }
        result.filmLifetime += interval;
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

// Track the red absorption channel of a blue touch independently of the
// pale band beneath it. Measure displacement *within* the original band.
void wetInWet(bool dryFirst)
{
    Engine e;
    e.init(96, 48, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 11;
    e.U.tool.load = 1;
    e.U.tool.water = 1;
    e.U.tool.color = {1, .92f, .65f, 1};
    std::vector<SplatDab> band;
    for (int x = 10; x < 84; x += 2) {
        auto d = contact(x, 24, .72f);
        d.dt = 1.0f / 100;
        d.ds = 2;
        d.speed = 200;
        band.push_back(d);
    }
    e.inkDeposit(band);
    auto wash = e.inkA.d;
    if (dryFirst) e.dryAll();
    auto oldStain = e.stain.d;
    e.U.tool.radius = 5;
    e.U.tool.water = .50f;
    e.U.tool.color = {.03f, .12f, 1, 1};
    auto d = contact(28, 24, .8f);
    d.dt = 1.0f / 50;
    e.inkDeposit({d, d, d});
    auto initial = e.inkA.d;

    double total = 0;
    for (auto pixel : initial) total += pixel.x;
    for (int step = 1; step <= 60; ++step) {
        e.inkSimStep(1.0f / 60);
        if (step != 15 && step != 60) continue;
        double inside = 0, outside = 0;
        bool glazeIntact = true;
        for (size_t i = 0; i < initial.size(); ++i) {
            if (initial[i].x == 0) {
                double blue = e.inkA.d[i].x + e.stain.d[i].x;
                if (wash[i].w > 0) inside += blue;
                else outside += blue;
            }
            if (dryFirst && e.stain.d[i].z != oldStain[i].z) glazeIntact = false;
        }
        std::printf("%s band at %.2f s: %.1f%% of tracer moved within band, %.1f%% outside\n",
                    dryFirst ? "Dry" : "Wet", step / 60.0, inside * 100 / total, outside * 100 / total);
        if (!dryFirst) check(inside > .04 * total && inside > outside, "colour front travels within the wet stroke after lift");
        check(glazeIntact, "a crossing leaves the dry underlying glaze fixed");
    }
}

// Cross-section of a long, uniformly loaded wash. Compare its dry rim to
// the centre and look for more trapped pigment in the cold-press hollows.
void dryProfile(int surface)
{
    Engine e;
    e.init(96, 56, surface, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 12;
    e.U.tool.load = 1;
    e.U.tool.water = .8f;
    e.U.tool.color = {.04f, .15f, .30f, 1};
    for (int x = 10; x < 86; x += 2) {
        auto d = contact(x, 28, .8f);
        d.ds = 2;
        d.dt = .008f;
        e.inkDeposit({d});
    }
    for (int i = 0; i < 1800 && !e.wet.empty(); ++i) e.inkSimStep(1.0f / 60);
    double row[56]{}, meanHeight = 0, meanDensity = 0, product = 0;
    int count = 0;
    for (int y = 0; y < e.H; ++y) for (int x = 26; x < 70; ++x) {
        float density = e.stain.read(x, y).x, height = e.paper.read(x, y).x;
        row[y] += density / 44;
        if (std::abs(y - 28) < 5) {
            meanHeight += height;
            meanDensity += density;
            product += height * density;
            ++count;
        }
    }
    double core = (row[27] + row[28]) / 2;
    double rim = *std::max_element(row + 37, row + 49);
    double covariance = product / count - meanDensity / count * meanHeight / count;
    std::printf("Surface %d dry profile: rim/core %.2f, height-density covariance %.5f\n", surface, rim / core, covariance);
    if (surface == SPLAT_SURFACE_WATERCOLOR)
        check(covariance < 0, "cold-press hollows trap more pigment");
    if (surface == SPLAT_SURFACE_FLAT)
        check(rim > core, "the drying wash leaves a tide mark on Bristol");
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

    wetInWet(false);
    wetInWet(true);
    InkReading wash[3];
    for (int s = 0; s < 3; ++s) {
        auto neat = inkSpot(s, 0, .65f, 1.0f / 60);
        auto middle = inkSpot(s, .5f, .65f, 1.0f / 60);
        wash[s] = inkSpot(s, 1, .65f, 1.0f / 60);
        dryProfile(s);
        check(wash[s].water > middle.water && middle.water > neat.water &&
              wash[s].pigment < middle.pigment && middle.pigment < neat.pigment, "adding water dilutes the deposited film");
        check(wash[s].filmLifetime > middle.filmLifetime && middle.filmLifetime > neat.filmLifetime, "a wash stays wet longer than straight ink");
        check(wash[s].outside > middle.outside && middle.outside > neat.outside + .01, "more of the pigment moves beyond the initial dab in a wash");
    }
    check(wash[SPLAT_SURFACE_GRAPH].filmLifetime < wash[SPLAT_SURFACE_FLAT].filmLifetime,
          "uncoated graph paper soaks up a wash sooner than sized Bristol");
    auto lightInk = inkSpot(SPLAT_SURFACE_FLAT, 1, .2f, 1.0f / 60);
    check(lightInk.water < wash[0].water * .5, "pressing opens the ink brush belly and delivers more fluid");
    auto highRate = inkSpot(SPLAT_SURFACE_FLAT, 1, .65f, 1.0f / 120);
    check(std::abs(highRate.outside - wash[0].outside) < .06 && std::abs(highRate.filmLifetime - wash[0].filmLifetime) < .3,
          "ink spread and drying time are similar at 60 and 120 Hz");
    auto dropped = inkSpot(SPLAT_SURFACE_FLAT, 1, .65f, 1.0f / 60, true);
    check(std::abs(dropped.filmLifetime - wash[0].filmLifetime) < .1 * wash[0].filmLifetime,
          "intermittent dropped frames preserve drying time within ten percent");
    inkSpot(SPLAT_SURFACE_WATERCOLOR, .8f, .9f, 1.0f / 60, false, true);
    return failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
