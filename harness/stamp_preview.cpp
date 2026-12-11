// Rubber stamp prints (k_stamp) on a paper: writes a PPM.
//   stamp_preview <face.pgm> <surface kind> <out.ppm> [rows: pressure,r,g,b,seed,turn ...]
// Each print after the first argument group is "pressure r g b seed turn";
// prints sit left to right, then wrap. A pressure below 0 prints the face
// plainly (the drawn shape in full ink), for comparison.
#include "engine.h"
#include <cstdio>
#include <cstdlib>
#include <cmath>
using splat::f2; using splat::f4;
#include <string>
#include <vector>

static bool readPGM(const char* path, Tex4& t)
{
    FILE* f = std::fopen(path, "rb");
    if (!f) return false;
    int w, h, mx;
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

static float lin(float c) { return c <= 0.04045f ? c / 12.92f : std::pow((c + 0.055f) / 1.055f, 2.4f); }

int main(int argc, char** argv)
{
    if (argc < 4) { std::fprintf(stderr, "usage\n"); return 1; }
    Tex4 face;
    if (!readPGM(argv[1], face)) { std::fprintf(stderr, "no face\n"); return 1; }
    int kind = std::atoi(argv[2]);
    int prints = (argc - 4) / 6;
    int cols = prints < 4 ? prints : 4;
    int rows = (prints + cols - 1) / cols;
    int cellW = face.w + 40, cellH = face.h + 40;
    int W = cols * cellW, H = rows * cellH;
    Engine e;
    e.init(W, H, kind, 264.0f / 25.4f, 1.0f);
    for (int i = 0; i < prints; ++i) {
        float* v = new float[6];
        for (int k = 0; k < 6; ++k) v[k] = float(std::atof(argv[4 + i * 6 + k]));
        float turn = v[5] * 3.14159265f / 180.0f;
        SplatStampUniforms S{};
        S.center = f2(float((i % cols) * cellW + cellW / 2), float((i / cols) * cellH + cellH / 2));
        S.axisX = f2(std::cos(turn), std::sin(turn));
        S.axisY = f2(-std::sin(turn), std::cos(turn));
        S.size = f2(float(face.w), float(face.h));
        S.color = f4(lin(v[1]), lin(v[2]), lin(v[3]), 0.0f);
        S.pressure = v[0] < 0 ? 1.0f : v[0];
        S.grain = 1.0f;
        S.seed = v[4];
        S.faceSeed = 0.37f;
        if (v[0] < 0) {
            // Plain: the drawn shape at full strength.
            float3 dens = splat::inkDensity(S.color.xyz);
            for (int y = 0; y < face.h; ++y)
                for (int x = 0; x < face.w; ++x) {
                    int cx = int(S.center.x) - face.w / 2 + x, cy = int(S.center.y) - face.h / 2 + y;
                    float m = face.read(x, y).x;
                    if (m <= 0 || !e.inside(cx, cy)) continue;
                    float4 st = e.stain.read(cx, cy);
                    e.stain.write(f4(st.xyz + dens * m, st.w), cx, cy);
                }
        } else {
            e.stamp(face, S);
        }
        delete[] v;
    }
    std::vector<uint8_t> rgb;
    e.composite(rgb);
    FILE* f = std::fopen(argv[3], "wb");
    std::fprintf(f, "P6 %d %d 255\n", W, H);
    std::fwrite(rgb.data(), 1, rgb.size(), f);
    std::fclose(f);
    return 0;
}
