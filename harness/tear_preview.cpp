// The torn edge (splat::tearLeft, as k_tear runs it), on a sheet torn
// along two pulls: writes tear.ppm (what is left, over a dark ground) and
// a crop at 4x to the directory given as the first argument; the tear
// scale is the second (1 when left out).
#include "engine.h"
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

int main(int argc, char** argv)
{
    std::string dir = argc > 1 ? argv[1] : ".";
    const float scale = argc > 2 ? std::fmax(std::atof(argv[2]), 0.05f) : 1.0f;
    const float inv = 1.0f / scale;
    const int W = 700, H = 460;
    std::vector<float> left(W * H, 1.0f);
    std::vector<std::vector<float3>> pulls(2);
    for (int i = 0; i < 60; ++i) {
        float s = i / 59.0f;
        float force = 0.3f + 0.7f * std::sin(s * 3.14159f);
        pulls[0].push_back(float3{480 + 40 * std::sin(s * 3) + s * 30, -10 + s * 490, 14 * (0.35f + 1.3f * force)});
    }
    for (int i = 0; i < 40; ++i) {
        float s = i / 39.0f;
        pulls[1].push_back(float3{-10 + s * 200, 120 - s * 140 + 15 * std::sin(s * 6), 10 + 8 * s});
    }
    auto t0 = std::chrono::steady_clock::now();
    long evals = 0;
    for (auto& pull : pulls) {
        for (size_t k = 0; k + 1 < pull.size(); ++k) {
            float3 a = pull[k], b = pull[k + 1];
            float reach = std::fmax(a.z, b.z) * 2.3f + 9.0f * scale + 2.0f;
            int x0 = std::max(0, int(std::floor(std::fmin(a.x, b.x) - reach)));
            int x1 = std::min(W, int(std::ceil(std::fmax(a.x, b.x) + reach)) + 1);
            int y0 = std::max(0, int(std::floor(std::fmin(a.y, b.y) - reach)));
            int y1 = std::min(H, int(std::ceil(std::fmax(a.y, b.y) + reach)) + 1);
            for (int y = y0; y < y1; ++y)
                for (int x = x0; x < x1; ++x) {
                    float l = splat::tearLeft(float2{(x + 0.5f) * inv, (y + 0.5f) * inv}, a * inv, b * inv);
                    ++evals;
                    float& o = left[y * W + x];
                    if (l < o) o = l;
                }
        }
    }
    double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    std::printf("%ld evaluations, %.1f ms (%.0f ns each)\n", evals, ms, ms * 1e6 / evals);
    auto write = [&](const std::string& name, int cx, int cy, int cw, int ch, int zoom) {
        FILE* f = std::fopen((dir + "/" + name).c_str(), "wb");
        std::fprintf(f, "P6 %d %d 255\n", cw * zoom, ch * zoom);
        for (int y = 0; y < ch * zoom; ++y)
            for (int x = 0; x < cw * zoom; ++x) {
                int px = cx + x / zoom, py = cy + y / zoom;
                float l = left[py * W + px];
                float art[3] = {0.15f + 0.5f * px / W, 0.25f + 0.3f * std::sin(py / 40.0f), 0.55f};
                float ground[3] = {0.22f, 0.22f, 0.24f};
                unsigned char c[3];
                for (int k = 0; k < 3; ++k) {
                    float v = ground[k] + (art[k] - ground[k]) * l;
                    c[k] = (unsigned char)(std::fmin(std::fmax(v, 0.0f), 1.0f) * 255 + 0.5f);
                }
                std::fwrite(c, 1, 3, f);
            }
        std::fclose(f);
    };
    write("tear.ppm", 0, 0, W, H, 1);
    write("tear-zoom.ppm", 400, 180, 180, 120, 4);
    return 0;
}
