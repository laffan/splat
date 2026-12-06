// The scissors and pasted images: marks lifted inside an outline and
// placed again (moved, turned, scaled), and an image placed on the page,
// through the CPU mirror of k_liftPiece, k_pieceFromImage and
// k_placePiece. Writes before/after images to the directory given as the
// first argument (PPM).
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

SplatDab contact(float x, float y, float pressure, float seed)
{
    SplatDab d{};
    d.pos = {x, y};
    d.dir = {1, 0};
    d.azimuth = {0, 1};
    d.altitude = 1.45f;
    d.pressure = pressure;
    d.reservoir = 1;
    d.seed = seed;
    return d;
}

std::vector<SplatDab> line(float x0, float x1, float y, float step, float pressure, float seed)
{
    std::vector<SplatDab> dabs;
    float travel = 0;
    for (float x = x0; x <= x1; x += step) {
        auto d = contact(x, y, pressure, seed);
        d.ds = step;
        d.dt = step / 300.0f;
        d.speed = 300;
        d.travel = travel;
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

// Pencil, dried ink and dried oil side by side in the left half.
void drawMarks(Engine& e)
{
    e.U.tool.kind = SPLAT_TOOL_PENCIL;
    e.U.tool.radius = 4;
    e.U.tool.load = 1;
    e.U.tool.color = splat::f4(.05f, .05f, .06f, 1);
    for (int y = 24; y <= 48; y += 4) e.pencil(line(20, 120, float(y), 2.5f, .8f, .31f));
    e.U.tool.kind = SPLAT_TOOL_INK;
    e.U.tool.radius = 9;
    e.U.tool.load = .9f;
    e.U.tool.water = .2f;
    e.U.tool.presence = .5f;
    e.U.tool.color = splat::f4(.6f, .05f, .03f, 1);
    for (int y = 64; y <= 88; y += 8) {
        e.beginInkStroke(0);
        e.inkDeposit(line(20, 120, float(y), 4, .9f, .47f));
    }
    for (int i = 0; i < 30; ++i) e.inkSimStep(1.0f / 60);
    e.U.tool.kind = SPLAT_TOOL_OIL;
    e.U.tool.radius = 10;
    e.U.tool.load = 1;
    e.U.tool.bristles = 30;
    e.U.tool.paintDensity = .5f;
    e.U.tool.color = splat::f4(.05f, .15f, .6f, 1);
    auto stroke = line(20, 120, 112, 1.2f, .9f, .53f);
    e.oilBrushLoad(stroke[0], 1);
    for (auto& d : stroke) e.oilDab(d);
    e.dryAll();
}

// An antialiased box with rounded corners (4 px), as the app rasterizes
// the drawn outline.
Tex4 boxMask(int w, int h)
{
    Tex4 m;
    m.init(w, h);
    for (int y = 0; y < h; ++y)
        for (int x = 0; x < w; ++x) {
            float px = x + .5f, py = y + .5f;
            float dx = std::max(std::max(6.0f - px, px - (w - 6.0f)), 0.0f);
            float dy = std::max(std::max(6.0f - py, py - (h - 6.0f)), 0.0f);
            float d = std::sqrt(dx * dx + dy * dy) - 4.0f;
            m.write(float4(std::min(std::max(.5f - d, 0.0f), 1.0f)), x, y);
        }
    return m;
}

struct Diff { double mean, worst; };

// sRGB byte difference between two composites over a box.
Diff diff(const std::vector<uint8_t>& a, int aw, int ax, int ay,
          const std::vector<uint8_t>& b, int bw, int bx, int by, int w, int h)
{
    double s = 0, worst = 0;
    for (int y = 0; y < h; ++y)
        for (int x = 0; x < w; ++x)
            for (int c = 0; c < 3; ++c) {
                double d = std::abs(int(a[(size_t(ay + y) * aw + ax + x) * 3 + c]) -
                                    int(b[(size_t(by + y) * bw + bx + x) * 3 + c]));
                s += d;
                worst = std::max(worst, d);
            }
    return {s / (w * h * 3), worst};
}

double darkness(const std::vector<uint8_t>& rgb, int W, int x0, int y0, int w, int h)
{
    double s = 0;
    for (int y = y0; y < y0 + h; ++y)
        for (int x = x0; x < x0 + w; ++x)
            for (int c = 0; c < 3; ++c) s += 255 - rgb[(size_t(y) * W + x) * 3 + c];
    return s / (w * h * 3);
}

void liftAndPutBack(const std::string& dir)
{
    Engine e;
    e.init(320, 140, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    drawMarks(e);
    save(e, dir, "place_before");
    std::vector<uint8_t> before, lifted, back;
    e.composite(before);
    Tex4 bare0 = e.base;

    Engine::PieceTex piece;
    Tex4 mask = boxMask(120, 120);
    int count = e.liftPiece(mask, 10, 10, piece);
    e.composite(lifted);
    save(e, dir, "place_lifted");
    std::printf("lifted %d marked pixels\n", count);
    check(count > 3000, "the scissors count the marks inside the outline");
    // Inside the outline the paper is bare again.
    double left = darkness(lifted, e.W, 30, 30, 80, 80), paper = darkness(lifted, e.W, 200, 30, 80, 80);
    std::printf("inside the outline after lifting: darkness %.2f (bare paper %.2f)\n", left, paper);
    check(std::abs(left - paper) < 1.0, "lifting leaves bare paper inside the outline");

    // Put back where it was: the drawing is as it was.
    Engine::pieceMapping(piece, splat::f2(10 + 60.0f, 10 + 60.0f), 1, 0);
    e.placePiece(piece);
    e.composite(back);
    save(e, dir, "place_back");
    Diff d = diff(before, e.W, 18, 18, back, e.W, 18, 18, 104, 104);
    std::printf("put back: mean %.3f, worst %.0f levels (inside the outline)\n", d.mean, d.worst);
    check(d.mean < 0.05 && d.worst <= 2, "put back unmoved, the marks are as they were");
    // Pencil stays pencil on bare paper.
    double g = 0;
    for (int y = 30; y < 44; ++y) for (int x = 30; x < 110; ++x) g += e.surf.read(x, y).x;
    check(g > 0, "moved onto bare paper, pencil stays pencil (graphite, not folded into the base)");
}

void liftAndMove(const std::string& dir)
{
    Engine e;
    e.init(320, 140, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    drawMarks(e);
    std::vector<uint8_t> before, after;
    e.composite(before);
    Engine::PieceTex piece;
    // Wide enough that the outline passes round the ink's spread edges.
    Tex4 mask = boxMask(140, 130);
    e.liftPiece(mask, 2, 5, piece);
    Engine::pieceMapping(piece, splat::f2(2 + 70.0f + 170, 5 + 65.0f), 1, 0);
    e.placePiece(piece);
    e.composite(after);
    save(e, dir, "place_moved");
    Diff d = diff(before, e.W, 18, 18, after, e.W, 188, 18, 104, 104);
    std::printf("moved 170 px: mean %.3f, worst %.0f levels against the original\n", d.mean, d.worst);
    // The paper's grain under them differs, which changes their lighting.
    check(d.mean < 2.0, "moved onto bare paper, the marks look as they did");
    double left = darkness(after, e.W, 8, 10, 128, 118), paper = darkness(before, e.W, 200, 10, 110, 118);
    std::printf("where they were: darkness %.2f (bare paper %.2f)\n", left, paper);
    check(std::abs(left - paper) < 1.0, "where they were, the paper is bare");

    // Turned a quarter and halved: covers about a quarter of the area.
    Engine f;
    f.init(320, 140, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    drawMarks(f);
    std::vector<uint8_t> a0, a1;
    f.composite(a0);
    double dark0 = darkness(a0, f.W, 12, 10, 120, 120);
    Engine::PieceTex p2;
    Tex4 square = boxMask(120, 120);
    f.liftPiece(square, 12, 10, p2);
    Engine::pieceMapping(p2, splat::f2(240, 70), 0.5f, 1.5707963f);
    f.placePiece(p2);
    f.composite(a1);
    save(f, dir, "place_turned");
    // The marks mostly cover the paper, so halved they keep their mean
    // darkness in a quarter of the area, and around it the paper is bare.
    double dark1 = darkness(a1, f.W, 210, 40, 60, 60);
    double ring = darkness(a1, f.W, 180, 12, 120, 24), bare = darkness(a0, f.W, 180, 12, 120, 24);
    std::printf("turned and halved: darkness %.2f in 60x60 (the piece %.2f in 120x120), around it %.2f (bare %.2f)\n",
                dark1, dark0, ring, bare);
    check(std::abs(dark1 - dark0) < dark0 * 0.12 && std::abs(ring - bare) < 1.0,
          "scaled by half, the marks fit in a quarter of the area");
    // Turned a quarter: the oil stroke (bottom) now stands upright on the left.
    const uint8_t* q = &a1[(size_t(70) * f.W + 219) * 3];
    std::printf("left edge of the turned piece: (%d, %d, %d)\n", q[0], q[1], q[2]);
    check(q[2] > q[0] + 40, "turned a quarter clockwise, the bottom stroke is on the left");
    bool finite = true;
    for (int y = 0; y < f.H; ++y)
        for (int x = 0; x < f.W; ++x) {
            float4 b = f.base.read(x, y);
            if (!std::isfinite(b.x + b.y + b.z + b.w)) finite = false;
        }
    check(finite, "no NaN where the piece lands");
}

void overOtherMarks(const std::string& dir)
{
    Engine e;
    e.init(320, 140, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    drawMarks(e);
    // A pencil band where the oil will land.
    e.U.tool.kind = SPLAT_TOOL_PENCIL;
    e.U.tool.radius = 4;
    e.U.tool.load = 1;
    e.U.tool.color = splat::f4(.05f, .05f, .06f, 1);
    for (int y = 100; y <= 124; y += 4) e.pencil(line(190, 300, float(y), 2.5f, .8f, .71f));
    e.dryAll();
    std::vector<uint8_t> before, after;
    e.composite(before);
    // Lift only the oil stroke (y 100..124) and lay it over the band.
    Engine::PieceTex piece;
    Tex4 mask = boxMask(116, 30);
    e.liftPiece(mask, 12, 97, piece);
    Engine::pieceMapping(piece, splat::f2(12 + 58.0f + 175, 97 + 15.0f), 1, 0);
    e.placePiece(piece);
    e.composite(after);
    save(e, dir, "place_over");
    // The paint covers the pencil where it lies (a blue stroke).
    double blue = 0, n = 0;
    for (int y = 108; y < 116; ++y)
        for (int x = 210; x < 280; ++x) {
            const uint8_t* p = &after[(size_t(y) * e.W + x) * 3];
            blue += p[2] - (p[0] + p[1]) * 0.5;
            ++n;
        }
    std::printf("oil over pencil: blue excess %.1f levels\n", blue / n);
    check(blue / n > 20, "lifted paint covers the pencil it is laid on");
    // Past the paint, inside the piece's box, the pencil is unchanged.
    Diff d = diff(before, e.W, 190, 98, after, e.W, 190, 98, 4, 4);
    check(d.worst <= 2, "where the piece is clear, what was there is unchanged");
}

void pastedImage(const std::string& dir)
{
    Engine e;
    e.init(320, 140, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    drawMarks(e);
    std::vector<uint8_t> before, after;
    e.composite(before);
    // 40 x 40: opaque red on the left half, clear on the right.
    Tex4 img;
    img.init(40, 40);
    for (int y = 0; y < 40; ++y)
        for (int x = 0; x < 20; ++x) img.write(splat::f4(.9f, .1f, .1f, 1.0f), x, y);
    Engine::PieceTex piece;
    e.pieceFromImage(img, piece);
    Engine::pieceMapping(piece, splat::f2(70, 36), 2, 0);   // 80 x 80 over the pencil
    e.placePiece(piece);
    e.composite(after);
    save(e, dir, "place_image");
    const uint8_t* p = &after[(size_t(36) * e.W + 50) * 3];
    std::printf("image over pencil: (%d, %d, %d)\n", p[0], p[1], p[2]);
    check(p[0] > 200 && p[1] < 60 && p[2] < 60, "an opaque image covers the marks under it");
    Diff d = diff(before, e.W, 82, 26, after, e.W, 82, 26, 24, 20);
    check(d.worst <= 2, "its transparent part leaves them as they were");
}

void emptyOutline()
{
    Engine e;
    e.init(320, 140, SPLAT_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    drawMarks(e);
    Engine::PieceTex piece;
    Tex4 mask = boxMask(60, 60);
    int count = e.liftPiece(mask, 200, 40, piece);
    check(count == 0, "an outline around bare paper lifts nothing");
}

// Copy: the piece goes back where it was, then a copy lands elsewhere
// (the app places the same piece twice into one undo level).
void liftAndCopy(const std::string& dir)
{
    Engine e;
    e.init(320, 140, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    drawMarks(e);
    std::vector<uint8_t> before, after;
    e.composite(before);
    Engine::PieceTex piece;
    Tex4 mask = boxMask(140, 130);
    e.liftPiece(mask, 2, 5, piece);
    Engine::pieceMapping(piece, splat::f2(2 + 70.0f, 5 + 65.0f), 1, 0);
    e.placePiece(piece);
    Engine::pieceMapping(piece, splat::f2(2 + 70.0f + 170, 5 + 65.0f), 1, 0);
    e.placePiece(piece);
    e.composite(after);
    save(e, dir, "place_copied");
    Diff home = diff(before, e.W, 18, 18, after, e.W, 18, 18, 104, 104);
    Diff copy = diff(before, e.W, 18, 18, after, e.W, 188, 18, 104, 104);
    std::printf("copied: original mean %.3f worst %.0f; copy mean %.3f\n", home.mean, home.worst, copy.mean);
    check(home.mean < 0.05 && home.worst <= 2, "after Copy the original is as it was");
    check(copy.mean < 2.0, "and the copy looks like it");
}


// The transform tools: a piece's colour turned or tinted, and repeated
// in a grid of copies.
void colourAndRepeat(const std::string& dir)
{
    // A full turn of the hue folds the piece into paint and changes
    // nothing that shows.
    Engine e;
    e.init(320, 140, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    drawMarks(e);
    std::vector<uint8_t> before, after;
    e.composite(before);
    Engine::PieceTex piece;
    Tex4 mask = boxMask(140, 130);
    e.liftPiece(mask, 2, 5, piece);
    piece.P.hue = 1.0f;
    Engine::pieceMapping(piece, splat::f2(2 + 70.0f + 170, 5 + 65.0f), 1, 0);
    e.placePiece(piece);
    e.composite(after);
    save(e, dir, "transform_folded");
    Diff d = diff(before, e.W, 18, 18, after, e.W, 188, 18, 104, 104);
    std::printf("folded (a full turn of hue): mean %.3f against the original\n", d.mean);
    check(d.mean < 4.0, "folding a piece to recolour it keeps how it looks (pencil loses only its sheen)");

    // A third of a turn: the red ink goes green-ish, the blue oil red-ish.
    Engine f;
    f.init(320, 140, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    drawMarks(f);
    Engine::PieceTex p2;
    f.liftPiece(mask, 2, 5, p2);
    p2.P.hue = 1.0f / 3.0f;
    Engine::pieceMapping(p2, splat::f2(2 + 70.0f + 170, 5 + 65.0f), 1, 0);
    f.placePiece(p2);
    std::vector<uint8_t> turned;
    f.composite(turned);
    save(f, dir, "transform_hue");
    const uint8_t* ink = &turned[(size_t(72) * f.W + 240) * 3];
    std::printf("red ink turned a third: (%d, %d, %d)\n", ink[0], ink[1], ink[2]);
    check(ink[1] > ink[0] && ink[1] > ink[2], "a third of a turn takes red to green");

    // Tinted fully gold: the ink's middle tones take the tint.
    Engine g;
    g.init(320, 140, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    drawMarks(g);
    Engine::PieceTex p3;
    g.liftPiece(mask, 2, 5, p3);
    p3.P.tint = splat::f4(1.0f, 0.75f, 0.1f, 1.0f);
    Engine::pieceMapping(p3, splat::f2(2 + 70.0f + 170, 5 + 65.0f), 1, 0);
    g.placePiece(p3);
    save(g, dir, "transform_tint");

    // Repeated: three columns, two rows, a sixth of the piece apart.
    Engine h;
    h.init(320, 140, SPLAT_SURFACE_FLAT, 264.0f / 25.4f);
    drawMarks(h);
    Engine::PieceTex p4;
    h.liftPiece(mask, 2, 5, p4);
    float k = 0.3f;
    p4.P.pitch = p4.P.size * (1.0f + 1.0f / 6.0f);
    p4.P.grid = int4{0, 0, 2, 1};
    Engine::pieceMapping(p4, splat::f2(180, 35), k, 0);
    h.placePiece(p4);
    std::vector<uint8_t> grid;
    h.composite(grid);
    save(h, dir, "transform_repeat");
    // Each copy is 42 x 39; the copies' centres are 49 and 45.5 apart.
    double c00 = darkness(grid, h.W, 165, 22, 28, 26), c21 = darkness(grid, h.W, 263, 68, 28, 26);
    double c00b = darkness(grid, h.W, 202, 22, 5, 26);
    std::printf("repeat: copy (0,0) %.1f, copy (2,1) %.1f, gap between %.1f\n", c00, c21, c00b);
    check(std::abs(c00 - c21) < 3 && c00 > 20, "each copy in the grid looks the same");
    double bareGrid = darkness(grid, h.W, 40, 20, 40, 40);
    check(std::abs(c00b - bareGrid) < 1.0, "between the copies, bare paper (the spacing)");
}

}  // namespace

int main(int argc, char** argv)
{
    std::string dir = argc > 1 ? argv[1] : "";
    liftAndPutBack(dir);
    liftAndMove(dir);
    liftAndCopy(dir);
    overOtherMarks(dir);
    pastedImage(dir);
    emptyOutline();
    colourAndRepeat(dir);
    if (failures) std::printf("%d failed\n", failures);
    return failures ? 1 : 0;
}
