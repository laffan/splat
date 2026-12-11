// A stamp test sheet: each face (rows) pressed with little, some and a
// full load of ink (columns), on one paper. Faces are 800 x 800 PGMs
// (255: raised rubber), from stamp_faces.py; each prints 400 reference
// pixels across, as the app's Stampbox faces do.
//
// Usage: stamp_preview <dir> [surface] [scale]
//   Writes <dir>/stamp_s<surface>.ppm (topng.py makes it a PNG).
#include "engine.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

using namespace splat;

static bool readPGM(const std::string& path, Tex4& t)
{
    FILE* f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    int w = 0, h = 0, mx = 0;
    if (std::fscanf(f, "P5 %d %d %d", &w, &h, &mx) != 3) { std::fclose(f); return false; }
    std::fgetc(f);
    std::vector<unsigned char> px(size_t(w) * h);
    size_t n = std::fread(px.data(), 1, px.size(), f);
    std::fclose(f);
    if (n != px.size()) return false;
    t.init(w, h);
    for (int y = 0; y < h; ++y)
        for (int x = 0; x < w; ++x) t.write(float4(px[size_t(y) * w + x] / 255.0f), x, y);
    return true;
}

int main(int argc, char** argv)
{
    std::string dir = argc > 1 ? argv[1] : "build/out";
    int surface = argc > 2 ? std::atoi(argv[2]) : 0;
    float scale = argc > 3 ? float(std::atof(argv[3])) : 1.0f;
    const char* faces[] = {"face_postmark.pgm", "face_block.pgm", "face_leaf.pgm"};
    const float inks[] = {0.3f, 0.65f, 1.0f};
    // Navy, then red, then black stamp-pad ink (sRGB on white).
    const float3 colours[] = {f3(0.10f, 0.16f, 0.42f), f3(0.74f, 0.10f, 0.12f), f3(0.07f, 0.07f, 0.08f)};
    float cell = 460 * scale;
    Engine e;
    int W = int(cell * 3), H = int(cell * 3);
    e.init(W, H, surface, scale * 264.0f / 25.4f, scale);
    for (int row = 0; row < 3; ++row) {
        Tex4 face;
        if (!readPGM(dir + "/" + faces[row], face)) { std::fprintf(stderr, "no %s\n", faces[row]); return 1; }
        for (int col = 0; col < 3; ++col) {
            SplatStampUniforms S{};
            float side = 400 * scale;                  // canvas pixels across
            float k = side / float(face.w);           // canvas pixels per face pixel
            float turn = (col - 1) * 0.05f + row * 0.02f;
            S.center = f2((col + 0.5f) * cell, (row + 0.5f) * cell);
            S.axisX = f2(std::cos(turn), std::sin(turn)) / k;
            S.axisY = f2(-std::sin(turn), std::cos(turn)) / k;
            S.size = f2(float(face.w), float(face.h));
            float3 c = colours[row];
            float3 lin = f3(srgbToLinear(c.x), srgbToLinear(c.y), srgbToLinear(c.z));
            float3 dens = inkDensity(lin);
            float body = inkScatter(lin);
            S.density = f4(dens.x, dens.y, dens.z, body);
            float ta = 1.7f * row + 2.3f * col;
            S.tilt = f2(std::cos(ta), std::sin(ta)) * (0.12f + 0.06f * col);
            S.ink = inks[col];
            S.seed = 0.137f * (row * 3 + col + 1);
            S.refScale = scale;
            S.faceScale = float(face.w) / 400.0f;
            e.stamp(face, S);
        }
    }
    std::vector<uint8_t> rgb;
    e.composite(rgb);
    std::string path = dir + "/stamp_s" + std::to_string(surface) + ".ppm";
    FILE* f = std::fopen(path.c_str(), "wb");
    std::fprintf(f, "P6\n%d %d\n255\n", W, H);
    std::fwrite(rgb.data(), 1, rgb.size(), f);
    std::fclose(f);
    std::printf("wrote %s\n", path.c_str());
    return 0;
}
