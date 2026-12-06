// The papers the canvas settings make (SPLAT_SURFACE_CUSTOM_BIT): writes
// one PPM per paper to the directory given as the first argument.
#include "engine.h"
#include <cstdio>
#include <string>
#include <vector>

static int custom(int grain, int pattern, int spacing, int hue, int tint, bool dark)
{
    int k = SPLAT_SURFACE_CUSTOM_BIT | (dark ? SPLAT_SURFACE_DARK_BIT : 0);
    k |= grain >= 64 ? SPLAT_SURFACE_WATERCOLOR : SPLAT_SURFACE_FLAT;
    return k | grain << 6 | pattern << 13 | spacing << 16 | hue << 21 | tint << 27;
}

int main(int argc, char** argv)
{
    std::string dir = argc > 1 ? argv[1] : ".";
    struct Paper { const char* name; int kind; };
    std::vector<Paper> papers = {
        {"legacy_graph", SPLAT_SURFACE_GRAPH},
        {"grain0_grid", custom(0, SPLAT_PATTERN_GRID, 10, 0, 0, false)},
        {"grain40_dot", custom(40, SPLAT_PATTERN_DOT, 10, 0, 0, false)},
        {"grain80_lines", custom(80, SPLAT_PATTERN_LINES, 10, 0, 0, false)},
        {"grain127_none", custom(127, SPLAT_PATTERN_NONE, 10, 0, 0, false)},
        {"iso_1x", custom(20, SPLAT_PATTERN_ISOMETRIC, 10, 0, 0, false)},
        {"iso_2x", custom(20, SPLAT_PATTERN_ISOMETRIC, 20, 0, 0, false)},
        {"grid_half", custom(20, SPLAT_PATTERN_GRID, 0, 0, 0, false)},
        {"tint_warm", custom(60, SPLAT_PATTERN_NONE, 10, 5, 8, false)},
        {"tint_blue", custom(30, SPLAT_PATTERN_DOT, 10, 38, 10, false)},
        {"dark_iso", custom(30, SPLAT_PATTERN_ISOMETRIC, 10, 0, 0, true)},
        {"dark_tint_green", custom(90, SPLAT_PATTERN_GRID, 10, 22, 12, true)},
    };
    const int W = 420, H = 280;
    for (auto& p : papers) {
        Engine e;
        e.init(W, H, p.kind, 264.0f / 25.4f, 1.0f);
        std::vector<uint8_t> rgb;
        e.composite(rgb);
        FILE* f = std::fopen((dir + "/" + p.name + ".ppm").c_str(), "wb");
        std::fprintf(f, "P6 %d %d 255\n", W, H);
        std::fwrite(rgb.data(), 1, rgb.size(), f);
        std::fclose(f);
    }
    return 0;
}
