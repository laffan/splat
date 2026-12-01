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
    for (size_t i = 0; i < e.ink.d.size(); ++i) {
        float4 ink = e.ink.d[i], stain = e.stain.d[i];
        if (!(ink.w >= 0 && std::isfinite(ink.w))) return false;
        for (int c = 0; c < 3; ++c) {
            if (!(ink[c] >= 0 && stain[c] >= 0)) return false;
            mass[c] += ink[c] + stain[c];
        }
    }
    for (float4 m : e.cField.d)
        if (!(m.z >= 0 && m.z <= 1.00001f && std::isfinite(m.x) && std::isfinite(m.y))) return false;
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
    auto initial = e.ink.d;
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
        // A missed refresh is one longer step: transport is bounded per step.
        e.inkSimStep(interval);
        check(conserved(e, deposited), "pigment conserved, fields finite and nonnegative through drying");
        result.filmLifetime += interval;
        if (std::none_of(e.ink.d.begin(), e.ink.d.end(), [](float4 px){ return px.w > 0; })) break;
    }
    double dryPigment = 0;
    bool valid = true;
    for (size_t i = 0; i < initial.size(); ++i) {
        auto st = e.stain.d[i];
        valid &= std::isfinite(st.x) && st.x >= 0 && e.ink.d[i].w == 0;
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
    auto wash = e.ink.d;
    if (dryFirst) e.dryAll();
    auto oldStain = e.stain.d;
    e.U.tool.radius = 5;
    e.U.tool.water = .50f;
    e.U.tool.color = {.03f, .12f, 1, 1};
    auto d = contact(28, 24, .8f);
    d.dt = 1.0f / 50;
    e.beginInkStroke(0);   // a second stroke, into the band
    e.inkDeposit({d, d, d});
    auto initial = e.ink.d;

    double total = 0;
    for (auto pixel : initial) total += pixel.x;
    for (int step = 1; step <= 60; ++step) {
        e.inkSimStep(1.0f / 60);
        if (step != 15 && step != 60) continue;
        double inside = 0, outside = 0;
        bool glazeIntact = true;
        for (size_t i = 0; i < initial.size(); ++i) {
            if (initial[i].x == 0) {
                double blue = e.ink.d[i].x + e.stain.d[i].x;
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
    for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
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

// A short horizontal ink stroke at y, dabs every 2 px.
std::vector<SplatDab> inkLine(float x0, float x1, float y, float pressure)
{
    std::vector<SplatDab> dabs;
    for (float x = x0; x <= x1; x += 2) {
        auto d = contact(x, y, pressure);
        d.ds = 2;
        d.dt = 1.0f / 120;
        d.speed = 240;
        dabs.push_back(d);
    }
    return dabs;
}

// The paper is a separate layer: switching it keeps every mark, and
// switching back restores the identical image.
void paperSwitch()
{
    Engine e;
    e.init(96, 48, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_PENCIL;
    e.U.tool.radius = 3;
    e.U.tool.load = 1;
    e.U.tool.color = {.004f, .0043f, .0052f, 1};
    auto pencilDabs = inkLine(8, 88, 12, .7f);
    e.pencil(pencilDabs);
    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 8;
    e.U.tool.water = .4f;
    e.U.tool.color = {.05f, .1f, .5f, 1};
    e.inkDeposit(inkLine(8, 88, 34, .7f));
    for (int i = 0; i < 30; ++i) e.inkSimStep(1.0f / 60);
    e.dryAll();
    std::vector<uint8_t> flat, graph, back;
    e.composite(flat);
    auto layers = e.stain.d;
    auto pencilLayer = e.surf.d;
    e.setSurface(SPLAT_SURFACE_GRAPH);
    e.composite(graph);
    e.setSurface(SPLAT_SURFACE_FLAT);
    e.composite(back);
    bool kept = true;
    for (size_t i = 0; i < layers.size(); ++i)
        kept &= layers[i].x == e.stain.d[i].x && pencilLayer[i].x == e.surf.d[i].x;
    check(kept, "changing the paper leaves ink and pencil untouched");
    check(graph != flat, "changing the paper changes the image");
    check(back == flat, "switching the paper back restores the identical image");
}

// Transparent export: nothing where nothing was drawn, a glaze keeps its
// colour over white, and white paint stays opaque.
void transparentExport()
{
    Engine e;
    e.init(96, 48, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    std::vector<uint8_t> rgba, view;
    e.compositeClear(rgba);
    bool empty = true;
    for (size_t i = 0; i < rgba.size(); i += 4) empty &= rgba[i + 3] == 0;
    check(empty, "an empty canvas exports fully transparent");

    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 8;
    e.U.tool.load = 1;
    e.U.tool.water = .5f;
    e.U.tool.color = {.9f, .5f, .02f, 1};
    e.inkDeposit(inkLine(8, 44, 24, .7f));
    for (int i = 0; i < 600 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
    e.U.tool.kind = SPLAT_TOOL_OIL;
    e.U.tool.radius = 10;
    e.U.tool.color = {.95f, .95f, .94f, 1};
    e.U.tool.bristles = 16;
    auto oilDabs = inkLine(58, 88, 24, .8f);
    e.oilBrushLoad(oilDabs[0], 1);
    for (auto& d : oilDabs) e.oilDab(d);
    e.compositeClear(rgba);
    std::vector<uint8_t> white;
    e.compositeRGBA(white, true);
    // Over white, the export reproduces the flat-white composite.
    int worst = 0;
    for (size_t i = 0; i < rgba.size(); i += 4)
        for (int c = 0; c < 3; ++c)
            worst = std::max(worst, std::abs(int(rgba[i + c]) + 255 - int(rgba[i + 3]) - int(white[i + c])));
    check(worst <= 1, "the transparent export over white matches the flat-white composite");
    auto alphaAt = [&](int x, int y) { return int(rgba[(size_t(y) * e.W + x) * 4 + 3]); };
    check(alphaAt(26, 24) > 30 && alphaAt(26, 24) < 250, "ink exports as a partly transparent glaze");
    check(alphaAt(73, 24) > 240, "white paint exports opaque");
    std::printf("export alpha: ink %d, white paint %d\n", alphaAt(26, 24), alphaAt(73, 24));
}

// Pencil takes the tool colour; graphite stays neutral.
void pencilColour()
{
    auto core = [](float3 colour) {
        Engine e;
        e.init(96, 40, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = SPLAT_TOOL_PENCIL;
        e.U.tool.radius = 4;
        e.U.tool.load = 1;
        e.U.tool.color = splat::f4(colour, 1);
        e.pencil(inkLine(10, 85, 20, .9f));
        std::vector<uint8_t> img;
        e.composite(img);
        double sum[3]{};
        for (int x = 20; x < 76; ++x)
            for (int c = 0; c < 3; ++c) sum[c] += img[(20 * e.W + x) * 3 + c] / 56.0;
        return splat::f3(float(sum[0]), float(sum[1]), float(sum[2]));
    };
    float3 red = core(splat::f3(.75f, .03f, .02f)), graphite = core(splat::f3(.004f, .0043f, .0052f));
    std::printf("pencil core sRGB: red %.0f %.0f %.0f, graphite %.0f %.0f %.0f\n",
                red.x, red.y, red.z, graphite.x, graphite.y, graphite.z);
    check(red.x > red.y + 60 && red.x > red.z + 60, "a red pencil lays red");
    check(std::abs(graphite.x - graphite.z) < 12 && graphite.y < 60, "graphite stays dark and neutral");
}

// Brush presence: the hairs leave lines along the stroke. Measured as the
// spread of dried density across the stroke after smoothing along it.
double hairLines(float presence, float water)
{
    Engine e;
    e.init(120, 48, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 14;
    e.U.tool.load = 1;
    e.U.tool.water = water;
    e.U.tool.presence = presence;
    e.U.tool.color = {.05f, .1f, .4f, 1};
    e.inkDeposit(inkLine(10, 110, 24, .8f));
    for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
    e.dryAll();
    // Mean density per row over the middle of the stroke, then the mean
    // absolute second difference across rows (line contrast), relative.
    double row[48]{};
    for (int y = 0; y < 48; ++y)
        for (int x = 30; x < 90; ++x) row[y] += e.stain.read(x, y).x / 60;
    double lines = 0, level = 0;
    for (int y = 16; y < 32; ++y) {
        lines += std::abs(row[y - 1] - 2 * row[y] + row[y + 1]);
        level += row[y];
    }
    return lines / level;
}

// A clean wet brush (no ink, all water) through a wet stroke carries its
// colour along; through a dried stroke it changes nothing.
void waterBlend()
{
    for (bool dried : {false, true}) {
        Engine e;
        e.init(80, 96, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.radius = 10;
        e.U.tool.load = 1;
        e.U.tool.water = .3f;
        e.U.tool.color = {.05f, .1f, .5f, 1};
        e.inkDeposit(inkLine(10, 70, 30, .8f), 0);
        for (int i = 0; i < 12; ++i) e.inkSimStep(1.0f / 60);
        if (dried) e.dryAll();
        double before = 0;
        for (size_t i = 0; i < e.ink.d.size(); ++i) before += e.ink.d[i].x + e.stain.d[i].x;
        auto oldStain = e.stain.d;
        // The water brush, top to bottom across the stroke.
        e.U.tool.load = 0;
        e.U.tool.water = 1;
        e.U.tool.radius = 12;
        std::vector<SplatDab> down;
        for (float y = 8; y <= 88; y += 3) {
            auto d = contact(40, y, .7f);
            d.dir = {0, 1};
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            d.reservoir = 1;
            down.push_back(d);
        }
        e.oilBrushLoad(down[0], 0, SPLAT_EXCHANGE_INK);
        e.beginInkStroke(.1);
        for (auto& d : down) {
            e.inkDeposit({d}, .1);
            e.brushDab(d, SPLAT_EXCHANGE_INK, .1);
        }
        for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        double after = 0, carried = 0, underBrush = 0, stainLost = 0;
        bool fixed = true;
        for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) {
            size_t i = size_t(y) * e.W + x;
            double m = e.ink.d[i].x + e.stain.d[i].x;
            after += m;
            if (y > 45) carried += m;
            if (std::abs(x - 40) > 20) fixed &= e.stain.d[i].x >= oldStain[i].x - 1e-4f;
            else { underBrush += oldStain[i].x; stainLost += oldStain[i].x - e.stain.d[i].x; }
        }
        if (dried) {
            double lifted = stainLost / std::max(underBrush, 1e-9);
            std::printf("water brush over dried ink: %.1f%% of the stain under it lifted\n", lifted * 100);
            check(fixed, "a water brush leaves dried ink away from it alone");
            check(lifted < .001, "a water brush does not lift dried ink");
        } else {
            std::printf("water brush: %.1f%% of the stroke's pigment carried below it, %.2f%% change in total\n",
                        carried / before * 100, (after - before) / before * 100);
            check(carried > .05 * before, "a clean wet brush pushes wet ink along its path");
            // It lets the ink go again within a few dabs: pushed, not taken.
            check(after < before * 1.001 && after > before * .95, "a wet brush pushes wet ink without taking it away");
        }
    }
}

// A sponge held on a wet wash drinks the water under it within a fraction
// of a second, with the pigment suspended in it, and wet ink around it runs
// in toward it; dried ink is left alone.
void sponge()
{
    for (bool dried : {false, true}) {
        Engine e;
        e.init(96, 64, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.radius = 22;
        e.U.tool.load = 1;
        e.U.tool.water = 1;
        e.U.tool.color = {.05f, .1f, .5f, 1};
        e.inkDeposit(inkLine(10, 86, 32, .9f), 0);
        for (int i = 0; i < 6; ++i) e.inkSimStep(1.0f / 60);
        if (dried) e.dryAll();
        auto sum = [&](bool water, float r) {
            double s = 0;
            for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) {
                if (std::hypot(x + .5f - 48, y + .5f - 32) > r) continue;
                float4 v = e.ink.read(x, y);
                s += water ? v.w : v.x + v.y + v.z + e.stain.read(x, y).x;
            }
            return s;
        };
        double water0 = sum(true, 6), pigment0 = sum(false, 1e9);
        auto stain0 = e.stain.d;
        e.U.tool.kind = SPLAT_TOOL_SPONGE;
        e.U.tool.radius = 12;
        e.U.tool.load = .8f;
        // Held still for a quarter of a second.
        for (int i = 0; i < 30; ++i) {
            auto d = contact(48, 32, .7f);
            d.dt = 1.0f / 120;
            e.inkDeposit({d}, .1);
            if (i % 2) e.inkSimStep(1.0f / 60);
        }
        double water1 = sum(true, 6), pigment1 = sum(false, 1e9);
        if (dried) {
            bool same = true;
            for (size_t i = 0; i < stain0.size(); ++i) same &= e.stain.d[i].x == stain0[i].x;
            check(same && water1 == 0, "a sponge leaves dried ink alone");
        } else {
            std::printf("sponge, 0.25 s: water under it %.2f -> %.2f, %.1f%% of the wash's pigment taken\n",
                        water0, water1, (pigment0 - pigment1) / pigment0 * 100);
            check(water1 < water0 * .25, "a sponge drinks the water under it within a quarter second");
            check(pigment1 < pigment0 && pigment1 > pigment0 * .5, "a sponge takes suspended pigment with the water, not the wash");
        }
    }
}

// The sponge dragged through each medium: it smears wet ink, smears and
// mixes wet paint, smudges pencil, and leaves dried ink alone. An ink brush
// with neither ink nor water blots wet ink up without smearing it.
void spongeSmears()
{
    auto drag = [](Engine& e, int mode, float x0, float x1, float y, float radius) {
        std::vector<SplatDab> path;
        for (float x = x0; x <= x1; x += 3) {
            auto d = contact(x, y, .8f);
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            d.reservoir = 1;
            path.push_back(d);
        }
        e.U.tool.radius = radius;
        e.U.tool.kind = mode == SPLAT_EXCHANGE_SPONGE ? SPLAT_TOOL_SPONGE : SPLAT_TOOL_INK;
        e.oilBrushLoad(path[0], e.U.tool.load, mode);
        e.beginInkStroke(.1);
        for (auto& d : path) {
            e.inkDeposit({d}, .1);
            e.brushDab(d, mode, .1);
        }
    };
    // Region sums: inside the original mark (x < 50) and beyond it.
    auto split = [](const Engine& e, auto value, double& in, double& beyond) {
        in = beyond = 0;
        for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) (x < 50 ? in : beyond) += value(x, y);
    };

    {   // Pencil: graphite wiped along onto clean paper.
        Engine e;
        e.init(100, 48, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = SPLAT_TOOL_PENCIL;
        e.U.tool.radius = 4;
        e.U.tool.load = 1;
        e.U.tool.color = {.004f, .0043f, .0052f, 1};
        for (int row = 16; row <= 32; row += 3) e.pencil(inkLine(8, 46, float(row), 1));
        auto g = [&](int x, int y) { return double(e.surf.read(x, y).x); };
        double in0, beyond0, in1, beyond1;
        split(e, g, in0, beyond0);
        e.U.tool.load = .8f;
        drag(e, SPLAT_EXCHANGE_SPONGE, 20, 80, 24, 12);
        split(e, g, in1, beyond1);
        std::printf("sponge on pencil: graphite beyond the hatching %.1f -> %.1f, in it %.1f -> %.1f\n",
                    beyond0, beyond1, in0, in1);
        check(beyond1 > .03 * in0 && in1 < in0, "a sponge smudges graphite along the stroke");
        check(in1 + beyond1 <= in0 + beyond0 + 1e-3, "a smudge creates no graphite");
    }
    {   // Oil: paint picked up and laid further on, two colours mixed.
        Engine e;
        e.init(100, 48, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = SPLAT_TOOL_OIL;
        e.U.tool.radius = 10;
        e.U.tool.load = 1;
        e.U.tool.bristles = 30;
        for (int c = 0; c < 2; ++c) {
            e.U.tool.color = c ? splat::f4(.6f, .05f, .03f, 1) : splat::f4(.04f, .1f, .55f, 1);
            std::vector<SplatDab> stroke;
            for (float x = 8; x <= 46; x += 2) {
                auto d = contact(x, c ? 30.0f : 18.0f, .9f);
                d.ds = 2;
                d.dt = 1.0f / 120;
                d.reservoir = 1;
                stroke.push_back(d);
            }
            e.oilBrushLoad(stroke[0], 1);
            for (auto& d : stroke) e.oilDab(d);
        }
        auto v = [&](int x, int y) { return double(e.oil.read(x, y).w); };
        double in0, beyond0, in1, beyond1;
        split(e, v, in0, beyond0);
        e.U.tool.load = .8f;
        drag(e, SPLAT_EXCHANGE_SPONGE, 20, 80, 24, 14);
        split(e, v, in1, beyond1);
        // Mixed: the smear beyond holds both the blue and the red.
        double red = 0, blue = 0;
        for (int y = 0; y < e.H; ++y) for (int x = 56; x < e.W; ++x) {
            float4 o = e.oil.read(x, y);
            red += o.w * o.x;
            blue += o.w * o.z;
        }
        std::printf("sponge on wet paint: volume beyond %.1f -> %.1f, in the strokes %.1f -> %.1f, red %.2f blue %.2f beyond\n",
                    beyond0, beyond1, in0, in1, red, blue);
        check(beyond1 > .02 * in0, "a sponge smears wet paint along the stroke");
        check(red > .1 * blue && blue > .1 * red, "a sponge drags two wet colours together");
        check(in1 + beyond1 <= in0 + beyond0 + 1e-3, "a smear creates no paint");
    }
    {   // Its face: a sponge pressed into wet paint prints its holes,
        // fine for a soft kitchen sponge, coarse for a hard sea sponge.
        double lag[2], spread[2];
        for (int hard = 0; hard < 2; ++hard) {
            Engine e;
            e.init(96, 96, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
            e.U.tool.kind = SPLAT_TOOL_OIL;
            e.U.tool.radius = 30;
            e.U.tool.load = 1;
            e.U.tool.bristles = 30;
            e.U.tool.color = splat::f4(.6f, .05f, .03f, 1);
            std::vector<SplatDab> stroke;
            for (float x = 10; x <= 86; x += 2) {
                auto d = contact(x, 48, .9f);
                d.ds = 2;
                d.dt = 1.0f / 120;
                d.reservoir = 1;
                stroke.push_back(d);
            }
            e.oilBrushLoad(stroke[0], 1);
            for (auto& d : stroke) e.oilDab(d);
            e.U.tool.kind = SPLAT_TOOL_SPONGE;
            e.U.tool.radius = 24;
            e.U.tool.load = .8f;
            e.U.tool.paintDensity = hard ? 0.0f : 1.0f;
            auto d = contact(48, 48, .8f);
            d.dt = 1.0f / 120;
            d.seed = .37f;
            e.oilBrushLoad(d, e.U.tool.load, SPLAT_EXCHANGE_SPONGE);
            for (int i = 0; i < 4; ++i) e.brushDab(d, SPLAT_EXCHANGE_SPONGE, .1);
            // Paint left in the middle of the print: its spread, and how alike
            // neighbours 2 px apart are (high when the holes are large).
            double n = 0, m = 0, m2 = 0, c = 0;
            for (int y = 36; y < 60; ++y) for (int x = 36; x < 56; ++x) {
                double a = e.oil.read(x, y).w, b = e.oil.read(x + 2, y).w;
                n++; m += a; m2 += a * a; c += a * b;
            }
            m /= n;
            double var = m2 / n - m * m;
            spread[hard] = std::sqrt(std::max(var, 0.0)) / std::max(m, 1e-6);
            lag[hard] = var > 0 ? (c / n - m * m) / var : 0;
        }
        std::printf("sponge print in wet paint: spread %.2f soft, %.2f hard; likeness 2 px apart %.2f soft, %.2f hard\n",
                    spread[0], spread[1], lag[0], lag[1]);
        check(spread[0] > .1 && spread[1] > .1, "a sponge's face prints a texture into wet paint");
        check(lag[1] > lag[0] + .2, "a hard sea sponge prints coarser than a soft kitchen sponge");
    }
    for (int mode : {SPLAT_EXCHANGE_SPONGE, SPLAT_EXCHANGE_INK}) {
        // Wet ink: the sponge smears it on; an empty dry brush lifts it.
        Engine e;
        e.init(100, 48, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.radius = 14;
        e.U.tool.load = 1;
        e.U.tool.water = .6f;
        e.U.tool.color = {.05f, .1f, .5f, 1};
        e.inkDeposit(inkLine(8, 44, 24, .9f), 0);
        for (int i = 0; i < 6; ++i) e.inkSimStep(1.0f / 60);
        auto m = [&](int x, int y) { return double(e.ink.read(x, y).x + e.stain.read(x, y).x); };
        double in0, beyond0, in1, beyond1;
        split(e, m, in0, beyond0);
        e.U.tool.load = mode == SPLAT_EXCHANGE_SPONGE ? .8f : 0.0f;
        e.U.tool.water = 0;
        drag(e, mode, 14, 80, 24, 10);
        for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        split(e, m, in1, beyond1);
        if (mode == SPLAT_EXCHANGE_SPONGE) {
            std::printf("sponge through wet ink: pigment beyond %.2f -> %.2f, in the stroke %.2f -> %.2f\n",
                        beyond0, beyond1, in0, in1);
            check(beyond1 > beyond0 + .03 * in0, "a sponge smears wet ink along the stroke");
        } else {
            std::printf("empty dry ink brush through wet ink: pigment beyond %.2f -> %.2f, in the stroke %.2f -> %.2f\n",
                        beyond0, beyond1, in0, in1);
            check(in1 < in0 * .9, "an empty dry ink brush lifts wet ink");
            check(beyond1 < beyond0 + .01 * in0, "an empty dry ink brush does not smear what it lifts");
        }
    }
}

// Dry time: slower drying keeps a stroke wet for longer.
void dryTime()
{
    double life[3]{};
    float rates[3] = {4, 1, .25f};
    for (int i = 0; i < 3; ++i) {
        Engine e;
        e.init(96, 48, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.surface = SplatSurfaceDrying(e.U.surface, rates[i]);
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.radius = 15;
        e.U.tool.load = .7f;
        e.U.tool.water = .5f;
        e.U.tool.color = {.02f, .02f, .03f, 1};
        e.inkDeposit(inkLine(16, 80, 24, .7f), 0);
        while (life[i] < 120 && std::any_of(e.ink.d.begin(), e.ink.d.end(), [](float4 p) { return p.w > 0; })) {
            e.inkSimStep(1.0f / 60);
            life[i] += 1.0 / 60;
        }
    }
    std::printf("dry time: stroke wet for %.1f s (4x faster drying), %.1f s, %.1f s (4x slower)\n", life[0], life[1], life[2]);
    check(life[0] < life[1] * .6 && life[2] > life[1] * 1.8, "the dry time setting changes how long a stroke stays wet");

    // A broad water stroke kept wet 20x longer: its wet area may grow
    // somewhat past the natural one, but it must not creep across the paper.
    int peak[2]{};
    float slow[2] = {1, .05f};
    for (int i = 0; i < 2; ++i) {
        Engine e;
        e.init(200, 120, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.surface = SplatSurfaceDrying(e.U.surface, slow[i]);
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.radius = 30;
        e.U.tool.load = 0;
        e.U.tool.water = 1;
        e.U.tool.color = {.02f, .02f, .03f, 1};
        e.inkDeposit(inkLine(50, 150, 60, .7f), 0);
        for (int s = 0; s < 60 * 30; ++s) {
            e.inkSimStep(1.0f / 60);
            if (s % 30 != 0) continue;
            int wet = int(std::count_if(e.ink.d.begin(), e.ink.d.end(), [](float4 p) { return p.w > splat::INK_HWET; }));
            peak[i] = std::max(peak[i], wet);
        }
    }
    std::printf("dry time: widest wet area of a water stroke %d px natural, %d px kept wet 20x longer\n", peak[0], peak[1]);
    check(peak[1] < peak[0] * 1.6, "a slowly drying wash does not creep across the paper");
}

// Uneven sizing: a dried wash varies more at a few millimetres than the
// same wash on evenly sized paper.
void mottling()
{
    double spread[2]{};
    for (int k = 0; k < 2; ++k) {
        Engine e;
        e.init(160, 64, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
        if (k == 0) e.U.surface.mottle = 0;
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.radius = 22;
        e.U.tool.load = 1;
        e.U.tool.water = .6f;
        e.U.tool.color = {.05f, .1f, .4f, 1};
        e.inkDeposit(inkLine(10, 150, 32, .9f));
        for (int i = 0; i < 2400 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        e.dryAll();
        // 8 x 8 block means inside the stroke.
        std::vector<double> blocks;
        for (int by = 24; by + 8 <= 40; by += 8)
            for (int bx = 24; bx + 8 <= 136; bx += 8) {
                double m = 0;
                for (int y = by; y < by + 8; ++y) for (int x = bx; x < bx + 8; ++x) m += e.stain.read(x, y).x / 64;
                blocks.push_back(m);
            }
        double mean = 0, var = 0;
        for (double b : blocks) mean += b / blocks.size();
        for (double b : blocks) var += (b - mean) * (b - mean) / blocks.size();
        spread[k] = std::sqrt(var) / mean;
    }
    std::printf("dried wash, millimetre-scale variation: %.3f even sizing, %.3f uneven\n", spread[0], spread[1]);
    check(spread[1] > spread[0] * 1.3, "uneven sizing mottles a drying wash");
}

// Resolution independence: the same ink stroke on a canvas twice as dense
// (positions, sizes and speeds doubled, physics with resScale 2) dries to
// the same picture: equal pigment per physical area and, after a 2 x 2
// average, a similar density field.
void resolutionMatch()
{
    std::vector<float4> fields[2];
    double total[2]{};
    for (int k = 0; k < 2; ++k) {
        float s = k == 0 ? 1.0f : 2.0f;
        Engine e;
        e.init(int(120 * s), int(56 * s), SPLAT_SURFACE_FLAT, 264.0f / 25.4f * s, s);
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.radius = 14 * s;
        e.U.tool.load = 1;
        e.U.tool.water = .5f;
        e.U.tool.presence = .5f;
        e.U.tool.color = {.05f, .1f, .4f, 1};
        std::vector<SplatDab> dabs;
        float travel = 0;
        for (float x = 12; x <= 108; x += 2) {
            auto d = contact(x * s, 28 * s, .8f);
            d.ds = 2 * s;
            d.dt = 1.0f / 120;
            d.speed = 240 * s;
            travel += d.ds;
            d.travel = travel;
            dabs.push_back(d);
        }
        e.inkDeposit(dabs);
        for (int i = 0; i < 2400 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        e.dryAll();
        fields[k].assign(120 * 56, float4(0.0f));
        for (int y = 0; y < 56; ++y)
            for (int x = 0; x < 120; ++x) {
                float4 m = float4(0.0f);
                for (int j = 0; j < int(s); ++j)
                    for (int i = 0; i < int(s); ++i) m += e.stain.read(x * int(s) + i, y * int(s) + j) / (s * s);
                fields[k][size_t(y) * 120 + x] = m;
                total[k] += m.x;
            }
    }
    double diff = 0, level = 0;
    for (size_t i = 0; i < fields[0].size(); ++i) {
        diff += std::abs(fields[0][i].x - fields[1][i].x);
        level += fields[0][i].x;
    }
    std::printf("2x canvas vs 1x: pigment per area %+.1f%%, field difference %.1f%% of density\n",
                (total[1] / total[0] - 1) * 100, diff / level * 100);
    check(std::abs(total[1] / total[0] - 1) < .03, "a denser canvas holds the same pigment per area");
    check(diff / level < .25, "a denser canvas dries to a similar density field");
}

} // namespace


// Water-soluble pencil: a clean water brush across hatching dissolves a
// soluble lead's marks into the water, where they dry as a wash; an
// ordinary lead's marks stay as they were.
void solublePencil()
{
    double kept[2], washed[2];
    for (int soluble = 0; soluble < 2; ++soluble) {
        Engine e;
        e.init(100, 64, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
        e.U.tool.kind = SPLAT_TOOL_PENCIL;
        e.U.tool.radius = 3;
        e.U.tool.load = 1;
        e.U.tool.water = float(soluble);
        e.U.tool.color = {.6f, .04f, .03f, 1};
        for (float x = 14; x <= 86; x += 8) {
            std::vector<SplatDab> line;
            for (float y = 8; y <= 56; y += 2) {
                auto d = contact(x, y, .8f);
                d.dir = {0, 1};
                d.ds = 2;
                d.dt = 1.0f / 240;
                line.push_back(d);
            }
            e.pencil(line);
        }
        double g0 = 0;
        for (auto& v : e.surf.d) g0 += v.x;
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.load = 0;
        e.U.tool.water = 1;
        e.U.tool.radius = 10;
        e.U.tool.color = {.005f, .005f, .006f, 1};
        std::vector<SplatDab> across;
        for (float x = 4; x <= 96; x += 3) {
            auto d = contact(x, 32, .75f);
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            across.push_back(d);
        }
        e.oilBrushLoad(across[0], 0, SPLAT_EXCHANGE_INK);
        e.beginInkStroke(.1);
        for (auto& d : across) {
            e.inkDeposit({d}, .1);
            e.brushDab(d, SPLAT_EXCHANGE_INK, .1);
        }
        for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        double g1 = 0, stainG = 0;
        for (size_t i = 0; i < e.surf.d.size(); ++i) { g1 += e.surf.d[i].x; stainG += e.stain.d[i].y; }
        kept[soluble] = g1 / std::max(g0, 1e-9);
        washed[soluble] = stainG;
    }
    std::printf("water over hatching: pencil kept %.0f%% ordinary, %.0f%% soluble; dried wash (green density) %.1f, %.1f\n",
                kept[0] * 100, kept[1] * 100, washed[0], washed[1]);
    check(kept[0] > .999, "water leaves an ordinary pencil's marks alone");
    check(kept[1] < .85, "water dissolves a soluble pencil's marks under it");
    check(washed[1] > washed[0] + 20, "a soluble pencil's colour dries in the water as a wash");
}

// A water brush through soluble hatching carries the dissolved colour along
// its stroke, more the more brush presence it has: past the last line the
// dried wash is stronger at presence 1 than at presence 0.
void solubleDrag()
{
    double trail[2];
    for (int hi = 0; hi < 2; ++hi) {
        Engine e;
        e.init(140, 64, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
        e.U.tool.kind = SPLAT_TOOL_PENCIL;
        e.U.tool.radius = 3;
        e.U.tool.load = 1;
        e.U.tool.water = 1;
        e.U.tool.color = {.6f, .04f, .03f, 1};
        for (float x = 14; x <= 86; x += 8) {
            std::vector<SplatDab> line;
            for (float y = 8; y <= 56; y += 2) {
                auto d = contact(x, y, .8f);
                d.dir = {0, 1};
                d.ds = 2;
                d.dt = 1.0f / 240;
                line.push_back(d);
            }
            e.pencil(line);
        }
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.load = 0;
        e.U.tool.water = 1;
        e.U.tool.presence = float(hi);
        e.U.tool.radius = 10;
        e.U.tool.color = {.005f, .005f, .006f, 1};
        std::vector<SplatDab> across;
        for (float x = 4; x <= 132; x += 3) {
            auto d = contact(x, 32, .75f);
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            across.push_back(d);
        }
        e.oilBrushLoad(across[0], 0, SPLAT_EXCHANGE_INK);
        e.beginInkStroke(.1);
        for (auto& d : across) {
            e.inkDeposit({d}, .1);
            e.brushDab(d, SPLAT_EXCHANGE_INK, .1);
        }
        for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        double past = 0;
        for (int y = 24; y < 40; ++y)
            for (int x = 94; x < 130; ++x) past += e.stain.read(x, y).y;
        trail[hi] = past;
    }
    std::printf("water brush through soluble hatching: dried wash past the lines %.1f at presence 0, %.1f at 1\n",
                trail[0], trail[1]);
    check(trail[1] > trail[0] * 1.3 + 5, "more brush presence drags more dissolved pencil along the stroke");
}

// The move tool: a drawing of wet ink over pencil and oil, moved by
// (30, 12) px. Every dry layer lands exactly where it should, the strip it
// uncovers is bare paper, and the preview shown while dragging (marks on
// white over the paper) is close to the result on light and dark paper.
void moveTool()
{
    for (int kind : {SPLAT_SURFACE_WATERCOLOR, SPLAT_SURFACE_GRAPH | SPLAT_SURFACE_DARK_BIT}) {
        Engine e;
        e.init(160, 96, kind, 264.0f / 25.4f);
        e.U.tool.kind = SPLAT_TOOL_PENCIL;
        e.U.tool.radius = 3;
        e.U.tool.load = 1;
        e.U.tool.water = 1;
        e.U.tool.color = {.6f, .04f, .03f, 1};
        for (float x = 30; x <= 110; x += 10) {
            std::vector<SplatDab> line;
            for (float y = 14; y <= 70; y += 2) {
                auto d = contact(x, y, .8f);
                d.dir = {0, 1};
                d.ds = 2;
                d.dt = 1.0f / 240;
                line.push_back(d);
            }
            e.pencil(line);
        }
        e.U.tool.kind = SPLAT_TOOL_OIL;
        e.U.tool.radius = 7;
        e.U.tool.load = 1;
        e.U.tool.paintDensity = .5f;
        e.U.tool.color = {.95f, .8f, .1f, 1};
        std::vector<SplatDab> oil;
        for (float x = 24; x <= 120; x += 1.5f) {
            auto d = contact(x, 60, .7f);
            d.ds = 1.5f;
            d.dt = 1.0f / 240;
            d.speed = 360;
            d.travel = x - 24;
            oil.push_back(d);
        }
        e.oilBrushLoad(oil[0], 1);
        for (auto& d : oil) e.oilDab(d);
        e.U.tool.kind = SPLAT_TOOL_INK;
        e.U.tool.load = .8f;
        e.U.tool.water = .4f;
        e.U.tool.radius = 8;
        e.U.tool.color = {.02f, .05f, .3f, 1};
        std::vector<SplatDab> across;
        for (float x = 20; x <= 120; x += 3) {
            auto d = contact(x, 34, .7f);
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            across.push_back(d);
        }
        e.oilBrushLoad(across[0], 0, SPLAT_EXCHANGE_INK);
        e.beginInkStroke(.1);
        for (auto& d : across) {
            e.inkDeposit({d}, .1);
            e.brushDab(d, SPLAT_EXCHANGE_INK, .1);
        }
        for (int i = 0; i < 20; ++i) e.inkSimStep(1.0f / 60);

        const int dx = 30, dy = 12;
        Engine dried = e;
        dried.dryAll();
        std::vector<uint8_t> preview;
        e.movePreview(dx, dy, preview);
        e.moveMarks(dx, dy);
        bool exact = true, bare = true;
        for (int y = 0; y < e.H; ++y)
            for (int x = 0; x < e.W; ++x) {
                int qx = x - dx, qy = y - dy;
                for (Tex4 Engine::*t : {&Engine::base, &Engine::surf, &Engine::stain, &Engine::lead, &Engine::soluble}) {
                    float4 v = (e.*t).read(x, y);
                    float4 want = qx >= 0 && qy >= 0 ? (dried.*t).read(qx, qy)
                                                     : (t == &Engine::base ? float4(1.0f) : float4(0.0f));
                    if (v.x != want.x || v.y != want.y || v.z != want.z || v.w != want.w)
                        (qx >= 0 && qy >= 0 ? exact : bare) = false;
                }
            }
        std::vector<uint8_t> moved;
        e.composite(moved);
        double diff = 0, worst = 0;
        for (size_t i = 0; i < moved.size(); ++i) {
            double d = std::abs(int(moved[i]) - int(preview[i]));
            diff += d;
            worst = std::max(worst, d);
        }
        diff /= double(moved.size());
        std::printf("move tool (%s): preview differs from the moved drawing by %.2f/255 on average (largest %.0f)\n",
                    kind == SPLAT_SURFACE_WATERCOLOR ? "watercolour" : "dark graph", diff, worst);
        check(exact, "moving the drawing carries every dry layer by the drag");
        check(bare, "the strip a move uncovers is bare paper");
        check(diff < 6, "the move preview looks like the moved drawing");
    }
}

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

    paperSwitch();
    transparentExport();
    pencilColour();
    solublePencil();
    solubleDrag();
    moveTool();
    double smooth = hairLines(0, .3f), marked = hairLines(1, .3f), washed = hairLines(1, 1);
    std::printf("hair lines across the stroke: presence 0 %.4f, presence 1 %.4f, presence 1 in a wash %.4f\n",
                smooth, marked, washed);
    check(marked > smooth * 2, "brush presence leaves lines along the stroke");
    check(washed < marked, "more water softens the hair lines");
    waterBlend();
    sponge();
    spongeSmears();
    dryTime();
    mottling();
    resolutionMatch();
    return failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
