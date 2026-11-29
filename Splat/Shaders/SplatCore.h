// SplatCore.h
//
// The paint engine's physics, written once and compiled twice:
//   * by the Metal compiler for the iPad (Kernels.metal includes this file)
//   * by clang as C++ for the verification harness in /harness, which runs
//     the very same functions on the CPU and writes images of test strokes.
//
// Everything here is a pure function of values: the kernels gather texels,
// call into this file, and write the results back. See SplatCompat.h for
// the language subset that keeps both compilers happy.
//
// Model overview
// --------------
//   base     dry reflectance beneath the wet paint (paper + anything that
//            has been covered by paint, or dried paint itself)
//   oil      wet paint layer: colour + volume (thickness), opaque by volume
//   stain    ink pigment deposited in/on the surface, a transparent glaze
//            (Beer-Lambert optical density per RGB channel) on top of paint
//   ink      surface water: depth + suspended pigment density; flows as a
//            thin film over the paper relief, soaks in, evaporates
//   moisture water held by the paper fibres
//   graphite graphite amount + burnish (compressed tooth), on top of all
//
// Paint colours mix with a Kubelka-Munk model in the spectral domain
// (method and data from spectral.js by Ronald van Wijnen, MIT licence, see
// THIRD_PARTY_NOTICES.md). Inks mix by adding optical density, which is
// what transparent dyes physically do.

#ifndef SPLAT_CORE_H
#define SPLAT_CORE_H

#include "SplatTypes.h"
#include "SplatCompat.h"

namespace splat {

SPL_CONSTANT float PI_F = 3.14159265f;

// ---------------------------------------------------------------------------
// Tuning constants that are not surface specific
// ---------------------------------------------------------------------------

// Ink film flow. Stability needs 4 * INK_KFLOW * INK_DMAX < 1.
SPL_CONSTANT float INK_KFLOW    = 0.17f;
SPL_CONSTANT float INK_DMAX     = 1.0f;
SPL_CONSTANT float INK_HWET     = 0.015f;  // depth that counts as wet
SPL_CONSTANT float INK_HMIN     = 0.004f;  // film breaks and dries below this
SPL_CONSTANT float INK_HREF     = 0.20f;   // thin films are less mobile
SPL_CONSTANT float INK_MOBMAX   = 1.15f;   // explicit-step stability: KFLOW*MOBMAX < 0.25
SPL_CONSTANT float INK_PIGDIFF  = 0.05f;   // pigment diffusion inside water
SPL_CONSTANT float INK_FLOW     = 34.0f;   // brush ink flow, depth/s at full press
SPL_CONSTANT float INK_HCAP     = 3.2f;    // brush stops adding where this deep
SPL_CONSTANT float WATER_RELIEF = 0.9f;    // water depth -> pixels, for shading

// Oil / heavy-body paint.
SPL_CONSTANT float OIL_DEPOSIT  = 0.18f;   // fraction of brush paint left per dab
SPL_CONSTANT float OIL_PICKUP   = 0.15f;   // fraction of wet canvas paint lifted
SPL_CONSTANT float OIL_REFILL   = 0.35f;   // belly -> contact layer refill rate
SPL_CONSTANT float OIL_VTARGET  = 0.85f;   // contact-layer volume of a full brush
SPL_CONSTANT float OIL_VMAX     = 3.0f;    // thickest paint a pixel can hold
SPL_CONSTANT float OIL_HIDING   = 13.0f;   // opacity per unit volume
SPL_CONSTANT float OIL_RELIEF   = 2.4f;    // paint volume -> pixels, for shading

// Graphite.
SPL_CONSTANT float GRAPHITE_RATE = 2.2f;   // deposit per pass at full contact
SPL_CONSTANT float GRAPHITE_MAX  = 1.40f;  // tooth saturation

// ---------------------------------------------------------------------------
// Hashing and noise
// ---------------------------------------------------------------------------

SPL_INLINE uint hashU(uint x)
{
    x ^= x >> 16; x *= 0x7feb352dU;
    x ^= x >> 15; x *= 0x846ca68bU;
    x ^= x >> 16;
    return x;
}

SPL_INLINE uint hash2i(int x, int y, uint seed)
{
    return hashU(uint(x) * 0x8da6b343U + hashU(uint(y) * 0xd8163841U + seed * 0xcb1ab31fU));
}

SPL_INLINE float h01(uint h) { return float(h >> 8) * (1.0f / 16777216.0f); }

SPL_INLINE float2 h2(uint h) { return f2(h01(h), h01(hashU(h ^ 0x9e3779b9U))); }

SPL_INLINE float gradDot(int x, int y, uint seed, float2 d)
{
    float a = h01(hash2i(x, y, seed)) * 6.2831853f;
    return cos(a) * d.x + sin(a) * d.y;
}

// Gradient noise, roughly [-0.7, 0.7].
SPL_INLINE float gnoise(float2 p, uint seed)
{
    float2 i = floor(p);
    float2 f = p - i;
    int ix = int(i.x);
    int iy = int(i.y);
    float a = gradDot(ix,     iy,     seed, f);
    float b = gradDot(ix + 1, iy,     seed, f - f2(1.0f, 0.0f));
    float c = gradDot(ix,     iy + 1, seed, f - f2(0.0f, 1.0f));
    float d = gradDot(ix + 1, iy + 1, seed, f - f2(1.0f, 1.0f));
    float2 u = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

SPL_INLINE float fbm(float2 p, int octaves, uint seed)
{
    float sum = 0.0f;
    float amp = 0.5f;
    float norm = 0.0f;
    for (int o = 0; o < octaves; ++o) {
        sum += amp * gnoise(p, seed + uint(o) * 1013U);
        norm += amp;
        p = p * 2.03f + f2(17.3f, 9.1f);
        amp *= 0.5f;
    }
    return sum / norm;
}

// Cellular noise: (distance to nearest feature, distance to second nearest).
SPL_INLINE float2 worley(float2 p, uint seed)
{
    float2 i = floor(p);
    float2 f = p - i;
    float d1 = 9.0f;
    float d2 = 9.0f;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            uint h = hash2i(int(i.x) + x, int(i.y) + y, seed);
            float2 o = f2(float(x), float(y)) + h2(h) - f;
            float d = dot(o, o);
            if (d < d1) { d2 = d1; d1 = d; }
            else if (d < d2) { d2 = d; }
        }
    }
    return f2(sqrt(d1), sqrt(d2));
}

// ---------------------------------------------------------------------------
// Colour
// ---------------------------------------------------------------------------

SPL_INLINE float srgbToLinear(float c)
{
    return c <= 0.04045f ? c / 12.92f : pow((c + 0.055f) / 1.055f, 2.4f);
}

SPL_INLINE float3 srgbToLinear(float3 c)
{
    return f3(srgbToLinear(c.x), srgbToLinear(c.y), srgbToLinear(c.z));
}

SPL_INLINE float linearToSrgb(float c)
{
    c = max(c, 0.0f);
    return c <= 0.0031308f ? c * 12.92f : 1.055f * pow(c, 1.0f / 2.4f) - 0.055f;
}

SPL_INLINE float3 linearToSrgb(float3 c)
{
    return f3(linearToSrgb(c.x), linearToSrgb(c.y), linearToSrgb(c.z));
}

SPL_INLINE float luminance(float3 c)
{
    return dot(c, f3(0.2126729f, 0.7151522f, 0.0721750f));
}

// Optical density of a transparent ink whose full-strength colour on white
// is `c` (linear). Clamped so black ink is a finite, very dark density.
SPL_INLINE float3 inkDensity(float3 c)
{
    float3 cc = clamp(c, float3(0.003f), float3(1.0f));
    return -log(cc);
}

// ---------------------------------------------------------------------------
// Kubelka-Munk spectral mixing
// ---------------------------------------------------------------------------

// Reflectance spectra (380-750 nm, 10 nm steps) of the 7 basis colours and
// the CIE 1931 colour matching functions weighted by D65, from spectral.js.
SPL_CONSTANT float SPECTRAL_BASE[7][38] = {
    { // W
      1.00116073f, 1.00116065f, 1.00116032f, 1.00115867f, 1.0011526f, 1.00113253f, 1.00108501f, 1.00099688f, 1.00086525f, 1.00069629f, 1.00050496f, 1.00030808f, 1.00011967f, 0.999952766f, 0.999821837f, 0.99973861f, 0.999709552f, 0.99973193f, 0.999799436f, 0.99990033f, 1.00002041f, 1.00014479f, 1.00025998f, 1.0003558f, 1.00042754f, 1.00047623f, 1.00050721f, 1.00052519f, 1.0005351f, 1.00054022f, 1.00054273f, 1.0005439f, 1.00054448f, 1.00054477f, 1.0005449f, 1.00054496f, 1.00054499f, 1.000545f },
    { // C
      0.970585001f, 0.970592498f, 0.970625349f, 0.970786806f, 0.971368673f, 0.973163231f, 0.976740223f, 0.981587605f, 0.986280266f, 0.989949148f, 0.992492702f, 0.99414568f, 0.995183975f, 0.99575675f, 0.995912818f, 0.995606158f, 0.994597601f, 0.992215715f, 0.986236453f, 0.967943337f, 0.891285004f, 0.536202478f, 0.154108119f, 0.0574575093f, 0.0315349873f, 0.022263392f, 0.0182022841f, 0.016299056f, 0.0153656239f, 0.0149111569f, 0.014695434f, 0.0145964147f, 0.0145470157f, 0.0145228772f, 0.0145120341f, 0.0145066941f, 0.0145044507f, 0.0145038009f },
    { // M
      0.990673557f, 0.990671525f, 0.990662582f, 0.990618108f, 0.990451481f, 0.989871081f, 0.988286609f, 0.984290693f, 0.973934906f, 0.941817838f, 0.817390326f, 0.432472805f, 0.138453978f, 0.0537347217f, 0.0292174997f, 0.0213136518f, 0.020134953f, 0.0241323096f, 0.0372236145f, 0.0760506553f, 0.205375472f, 0.541268903f, 0.815841685f, 0.912817704f, 0.94633983f, 0.959927696f, 0.966260595f, 0.96932597f, 0.970854537f, 0.971605067f, 0.97196277f, 0.972127272f, 0.972209418f, 0.972249578f, 0.972267622f, 0.972276509f, 0.972280243f, 0.972281325f },
    { // Y
      0.0210523372f, 0.0210564628f, 0.0210746179f, 0.0211649058f, 0.0215027957f, 0.0226738799f, 0.025823565f, 0.0334879386f, 0.0519069664f, 0.100749015f, 0.2391299f, 0.534804312f, 0.797807579f, 0.911449894f, 0.953797963f, 0.971241615f, 0.979303124f, 0.98338012f, 0.985461247f, 0.986435047f, 0.986738251f, 0.986617882f, 0.986277777f, 0.985860592f, 0.985474928f, 0.985176935f, 0.984971574f, 0.984846303f, 0.984775352f, 0.984738067f, 0.984719648f, 0.984711023f, 0.984706683f, 0.984704554f, 0.984703596f, 0.984703124f, 0.984702926f, 0.984702868f },
    { // R
      0.0315605738f, 0.0315520718f, 0.0315148216f, 0.0313318045f, 0.0306729858f, 0.0286480477f, 0.0246450407f, 0.0192960754f, 0.0142066612f, 0.0102942609f, 0.00761914605f, 0.00589804108f, 0.00482332478f, 0.00422987484f, 0.00405991713f, 0.00435336956f, 0.0053434426f, 0.0076917201f, 0.0135969796f, 0.0316975443f, 0.107861196f, 0.463812603f, 0.847055405f, 0.943185409f, 0.968862151f, 0.978030667f, 0.982043644f, 0.983923624f, 0.984845484f, 0.985294276f, 0.985507295f, 0.985605072f, 0.98565385f, 0.985677685f, 0.985688392f, 0.985693665f, 0.98569588f, 0.985696521f },
    { // G
      0.00955607476f, 0.00955815801f, 0.00956732454f, 0.00961291263f, 0.00978370904f, 0.0103786227f, 0.0120026452f, 0.0160977721f, 0.0267061902f, 0.059555544f, 0.186039827f, 0.57057982f, 0.861467768f, 0.94587909f, 0.970465486f, 0.97841363f, 0.979589031f, 0.975533537f, 0.962288755f, 0.923121575f, 0.793434019f, 0.459270136f, 0.185574104f, 0.088177496f, 0.0543630229f, 0.0406288447f, 0.0342215204f, 0.0311185791f, 0.0295708898f, 0.0288108739f, 0.0284486271f, 0.0282820302f, 0.0281988376f, 0.0281581655f, 0.028139891f, 0.0281308902f, 0.0281271087f, 0.0281260134f },
    { // B
      0.979404753f, 0.979400707f, 0.979382903f, 0.979294365f, 0.978963015f, 0.977814467f, 0.974724321f, 0.967198482f, 0.949079658f, 0.900850129f, 0.763150445f, 0.465922172f, 0.20126328f, 0.0877524413f, 0.0457176793f, 0.0284706051f, 0.0205271768f, 0.0165302792f, 0.0145135107f, 0.0136003509f, 0.0133604259f, 0.0135488943f, 0.0139594356f, 0.0144434256f, 0.0148854441f, 0.0152254297f, 0.0154592848f, 0.0156018026f, 0.0156824871f, 0.0157248764f, 0.0157458109f, 0.0157556123f, 0.0157605444f, 0.0157629638f, 0.0157640526f, 0.0157645892f, 0.0157648148f, 0.0157648801f },
};
SPL_CONSTANT float SPECTRAL_CMF[3][38] = {
    { // X
      6.4691999e-05f, 0.0002194099f, 0.00112057435f, 0.00376661341f, 0.0118805536f, 0.0232864424f, 0.0345594182f, 0.0372237901f, 0.0324183761f, 0.0212332056f, 0.0104909908f, 0.00329583758f, 0.000507035163f, 0.000948674206f, 0.0062737181f, 0.0168646242f, 0.028689649f, 0.0426748125f, 0.0562547481f, 0.0694703973f, 0.0830531517f, 0.0861260963f, 0.0904661377f, 0.0850038651f, 0.0709066691f, 0.0506288916f, 0.0354739619f, 0.0214682103f, 0.0125164568f, 0.00680458164f, 0.00346456579f, 0.00149760975f, 0.000769700481f, 0.000407368058f, 0.000169010403f, 9.5224515e-05f, 4.90309873e-05f, 1.99961492e-05f },
    { // Y
      1.84428944e-06f, 6.20532359e-06f, 3.10096047e-05f, 0.000104748385f, 0.00035364053f, 0.000951471406f, 0.00228226317f, 0.00420732904f, 0.00668879837f, 0.00988839602f, 0.0152494514f, 0.0214183109f, 0.0334229302f, 0.0513100135f, 0.0704020839f, 0.0878387073f, 0.0942490536f, 0.0979566703f, 0.0941521857f, 0.0867810237f, 0.0788565339f, 0.0635267026f, 0.0537414168f, 0.0426460644f, 0.0316173493f, 0.0208852059f, 0.0138601101f, 0.0081026402f, 0.00463010226f, 0.00249138001f, 0.00125930337f, 0.000541646522f, 0.000277952892f, 0.000147108067f, 6.10327473e-05f, 3.4387323e-05f, 1.7705986e-05f, 7.22097491e-06f },
    { // Z
      0.000305017148f, 0.00103680667f, 0.00531313633f, 0.0179543926f, 0.0570775815f, 0.113651619f, 0.173358726f, 0.196206576f, 0.186082371f, 0.139950475f, 0.0891745294f, 0.0478962114f, 0.0281456254f, 0.0161376623f, 0.00775910192f, 0.00429614837f, 0.00200550921f, 0.00086147111f, 0.000369038718f, 0.000191428729f, 0.000149555586f, 9.23109285e-05f, 6.81349182e-05f, 2.88263656e-05f, 1.57671821e-05f, 3.9406041e-06f, 1.58401259e-06f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f },
};

struct SpectralWeights {
    float w; float c; float m; float y; float r; float g; float b;
};

// Split a linear RGB colour into white + secondary + primary parts, each of
// which has a measured-like reflectance spectrum (spectral.js method).
SPL_INLINE SpectralWeights spectralDecompose(float3 rgb)
{
    float3 v = clamp(rgb, float3(0.0f), float3(1.0f));
    SpectralWeights s;
    s.w = min(v.x, min(v.y, v.z));
    v = v - float3(s.w);
    s.c = min(v.y, v.z);
    s.m = min(v.x, v.z);
    s.y = min(v.x, v.y);
    s.r = max(0.0f, min(v.x - v.z, v.x - v.y));
    s.g = max(0.0f, min(v.y - v.z, v.y - v.x));
    s.b = max(0.0f, min(v.z - v.y, v.z - v.x));
    return s;
}

SPL_INLINE float spectralReflectance(SpectralWeights s, int i)
{
    float r = s.w * SPECTRAL_BASE[0][i] + s.c * SPECTRAL_BASE[1][i]
            + s.m * SPECTRAL_BASE[2][i] + s.y * SPECTRAL_BASE[3][i]
            + s.r * SPECTRAL_BASE[4][i] + s.g * SPECTRAL_BASE[5][i]
            + s.b * SPECTRAL_BASE[6][i];
    return clamp(r, 0.0001f, 1.0f);
}

SPL_INLINE float kmKS(float r) { return sq(1.0f - r) / (2.0f * r); }

// Inverse of kmKS, written in the cancellation-free form
// 1 + ks - sqrt(ks^2 + 2ks) == 1 / (1 + ks + sqrt(ks^2 + 2ks)).
SPL_INLINE float kmR(float ks) { return 1.0f / (1.0f + ks + sqrt(ks * ks + 2.0f * ks)); }

SPL_INLINE float3 xyzToLinear(float3 v)
{
    return f3( 3.2409699f * v.x - 1.5373832f * v.y - 0.4986108f * v.z,
              -0.9692436f * v.x + 1.8759675f * v.y + 0.0415551f * v.z,
               0.0556301f * v.x - 0.2039770f * v.y + 1.0569715f * v.z);
}

// Pigment concentration of `volume` of paint of colour `c`. Concentration is
// linear in volume (physical), scaled by a tinting-strength term that gives
// dark pigments less weight, so black greys white instead of swallowing it
// (spectral.js uses luminance for this; sqrt keeps black stronger, closer to
// real carbon black against titanium white).
SPL_INLINE float pigmentConcentration(float3 c, float volume)
{
    return volume * (0.03f + sqrt(max(luminance(c), 0.0f)));
}

// Mix two paints given their volumes.
SPL_INLINE float3 kmMix(float3 c1, float v1, float3 c2, float v2)
{
    float a = pigmentConcentration(c1, max(v1, 0.0f));
    float b = pigmentConcentration(c2, max(v2, 0.0f));
    float sum = a + b;
    if (sum <= 1e-12f) return c1;
    float t2 = b / sum;
    if (t2 < 0.0005f) return c1;
    if (t2 > 0.9995f) return c2;
    float t1 = 1.0f - t2;
    SpectralWeights s1 = spectralDecompose(c1);
    SpectralWeights s2 = spectralDecompose(c2);
    float3 xyz = float3(0.0f);
    for (int i = 0; i < 38; ++i) {
        float ks = t1 * kmKS(spectralReflectance(s1, i)) + t2 * kmKS(spectralReflectance(s2, i));
        float r = kmR(ks);
        xyz += r * f3(SPECTRAL_CMF[0][i], SPECTRAL_CMF[1][i], SPECTRAL_CMF[2][i]);
    }
    return clamp(xyzToLinear(xyz), float3(0.0f), float3(1.0f));
}

// ---------------------------------------------------------------------------
// Paper
// ---------------------------------------------------------------------------

struct PaperSample {
    float  height;   // normalised relief 0..1, mean ~0.5
    float  absorb;   // local absorbency multiplier ~1
    float3 albedo;   // linear reflectance
};

// Raised paper fibres: short tapered segments scattered over a cell grid,
// biased towards the machine direction (horizontal).
SPL_INLINE float paperFibres(float2 p, float cell, uint seed)
{
    float2 c = floor(p / cell);
    float acc = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            int cx = int(c.x) + dx;
            int cy = int(c.y) + dy;
            for (int k = 0; k < 3; ++k) {
                uint h = hash2i(cx, cy, seed + uint(k) * 7919U);
                float2 ctr = (f2(float(cx), float(cy)) + h2(h)) * cell;
                float ang = (h01(hashU(h + 1U)) - 0.5f) * 2.4f;
                float2 dir = f2(cos(ang), sin(ang));
                float halfLen = cell * (0.22f + 0.27f * h01(hashU(h + 2U)));
                float width = 0.35f + 0.65f * h01(hashU(h + 3U));
                float2 rel = p - ctr;
                float t = clamp(dot(rel, dir), -halfLen, halfLen);
                float d = length(rel - dir * t);
                float taper = 1.0f - 0.7f * smoothstep(halfLen * 0.5f, halfLen, abs(t));
                float v = (1.0f - smoothstep(0.0f, width + 0.7f, d)) * taper
                        * (0.45f + 0.55f * h01(hashU(h + 4U)));
                acc = max(acc, v);
            }
        }
    }
    return acc;
}

// Smooth hard-sized bristol.
SPL_INLINE PaperSample paperFlat(float2 p, float mm)
{
    float g1 = fbm(p / (0.21f * mm), 2, 11U);
    float g2 = fbm(p / (0.60f * mm), 3, 23U);
    float g3 = fbm(p / (4.0f * mm), 2, 37U);
    PaperSample s;
    s.height = saturate(0.5f + 0.80f * g1 + 0.45f * g2 + 0.12f * g3);
    s.absorb = 1.0f + 0.25f * g3;
    float3 white = srgbToLinear(f3(0.976f, 0.976f, 0.966f));
    s.albedo = white * (1.0f - 0.015f * g2);
    return s;
}

// Uncoated graph paper, quarter-inch light blue rule.
SPL_INLINE PaperSample paperGraph(float2 p, float mm)
{
    float g1 = fbm(p / (0.19f * mm), 2, 41U);
    float fib = paperFibres(p, 2.6f * mm, 53U);
    float g3 = fbm(p / (3.0f * mm), 2, 67U);
    float gl = fbm(p / (0.3f * mm), 2, 71U);
    PaperSample s;
    s.height = saturate(0.47f + 0.75f * g1 + 0.12f * fib + 0.10f * g3);
    s.absorb = 1.0f + 0.30f * g3 + 0.25f * fib;

    float pitch = 6.35f * mm;
    float2 gp = abs(fract(p / pitch + f2(0.37f, 0.61f)) - float2(0.5f)) * pitch;
    float halfWidth = 0.085f * mm;
    float lx = 1.0f - smoothstep(halfWidth - 0.55f, halfWidth + 0.55f, gp.x);
    float ly = 1.0f - smoothstep(halfWidth - 0.55f, halfWidth + 0.55f, gp.y);
    float line = max(lx, ly) * (0.80f + 0.25f * gl);

    float3 white = srgbToLinear(f3(0.984f, 0.984f, 0.976f));
    float3 rule  = srgbToLinear(f3(0.56f, 0.74f, 0.88f));
    s.albedo = lerp(white * (1.0f - 0.02f * fib), rule, saturate(line) * 0.85f);
    return s;
}

// 300 gsm cold-press watercolour paper: irregular rounded hills about a
// millimetre across, softer secondary bumps, and fine cotton grain.
SPL_INLINE PaperSample paperWatercolor(float2 p, float mm)
{
    float2 warp = f2(fbm(p / (2.4f * mm), 2, 71U), fbm(p / (2.4f * mm), 2, 79U));
    float2 w1 = worley(p / (1.25f * mm) + warp * 1.1f, 83U);
    float2 w2 = worley(p / (0.62f * mm) + warp * 0.7f, 87U);
    float dome1 = 1.0f - smoothstep(0.0f, 1.0f, w1.x);
    float dome2 = 1.0f - smoothstep(0.0f, 0.9f, w2.x);
    float g2 = fbm(p / (0.35f * mm), 3, 89U);
    float g1 = fbm(p / (0.16f * mm), 2, 97U);
    float big = fbm(p / (9.0f * mm), 2, 101U);
    PaperSample s;
    float h = 0.16f + 0.42f * dome1 * dome1 * (3.0f - 2.0f * dome1)
            + 0.20f * dome2 + 0.30f * g2 + 0.16f * g1;
    s.height = saturate(h);
    s.absorb = 1.0f + 0.35f * big + 0.15f * g2;
    float3 white = srgbToLinear(f3(0.965f, 0.950f, 0.912f));
    s.albedo = white * (1.0f - 0.022f * g2 - 0.01f * big);
    return s;
}

SPL_INLINE PaperSample paperSample(int kind, float2 p, float mm)
{
    if (kind == SPLAT_SURFACE_GRAPH) return paperGraph(p, mm);
    if (kind == SPLAT_SURFACE_WATERCOLOR) return paperWatercolor(p, mm);
    return paperFlat(p, mm);
}

// ---------------------------------------------------------------------------
// Shared surface helpers
// ---------------------------------------------------------------------------

SPL_INLINE float3 graphiteColor() { return f3(0.040f, 0.042f, 0.048f); }

SPL_INLINE float graphiteCoverage(float g)
{
    return 0.97f * (1.0f - exp(-2.8f * max(g, 0.0f)));
}

SPL_INLINE float oilCoverage(float v)
{
    return 1.0f - exp(-OIL_HIDING * max(v, 0.0f));
}

// How much a point resists water: paint and heavy graphite seal the paper.
SPL_INLINE float surfaceSealing(float oilV, float dryH, float g)
{
    return saturate((oilV + dryH) * 5.0f + g * 0.35f);
}

// Height in pixels used for lighting.
SPL_INLINE float surfaceHeightPx(float paperH, float burnish, float dryH, float oilV, SplatSurfaceParams S)
{
    float paint = dryH + oilV;
    float hide = saturate(paint * 2.5f);
    float paper = (paperH - 0.5f) * 1.6f * S.relief * (1.0f - 0.55f * burnish);
    return paper * (1.0f - hide) + paint * OIL_RELIEF;
}

// Height of the ground the ink water flows over, in ink depth units.
SPL_INLINE float inkTerrain(float paperH, float dryH, float oilV, SplatSurfaceParams S)
{
    float paint = dryH + oilV;
    float hide = saturate(paint * 2.5f);
    return (paperH - 0.5f) * S.terrain * (1.0f - hide) + paint * 0.8f;
}

// ---------------------------------------------------------------------------
// Ink: deposit from the brush
// ---------------------------------------------------------------------------

// Dilution. `water` 0 is straight ink; towards 1 the brush carries more
// water with far less pigment in it: pale washes that stay wet longer,
// spread further and dry with a stronger rim.
SPL_INLINE float inkWaterMultiplier(float water) { return 1.0f + 2.5f * saturate(water); }
SPL_INLINE float inkConcentration(float water)
{
    return max(pow(1.0f - saturate(water), 2.2f), 0.012f);
}

struct InkDeposit {
    float  water;
    float3 pigment;
};

// Water and pigment a single ink-brush dab adds at canvas point x.
// `existing` is the water already there; a soaked spot takes less.
SPL_INLINE InkDeposit inkBrushDeposit(float2 x, SplatDab d, SplatToolParams T,
                                      float paperH, float existing, SplatSurfaceParams S)
{
    InkDeposit out;
    out.water = 0.0f;
    out.pigment = float3(0.0f);

    float p = saturate(d.pressure);
    // A pointed brush: hairline at a touch, full belly when pressed.
    float r = max(T.radius * (0.07f + 0.93f * pow(p, 1.15f)), 0.8f);
    float2 rel = x - d.pos;
    float u = dot(rel, d.dir);
    float v = rel.y * d.dir.x - rel.x * d.dir.y;
    // The belly drags behind the tip, more so when moving fast.
    float drag = saturate(d.speed / 900.0f);
    float along = r * (1.0f + 0.45f * drag);
    u += r * 0.25f * drag;
    float q = sq(u / along) + sq(v / r);
    if (q >= 1.0f) return out;
    float prof = sqrt(1.0f - q);

    // Dry brush: as the brush empties and speeds up, hairs separate and only
    // the tops of the paper tooth catch ink.
    float wash = saturate(T.water);
    float dryness = saturate((0.6f - d.reservoir) / 0.6f) * saturate((d.speed - 150.0f) / 900.0f)
                  * (1.0f - 0.85f * wash);
    float hairs = 14.0f + T.radius * 0.6f;
    float t = (v / r * 0.5f + 0.5f) * hairs;
    float hi = floor(t);
    uint hseed = uint(d.seed * 65535.0f);
    float hairA = h01(hashU(uint(int(hi) + 1024) * 2654435761U + hseed));
    float hairB = h01(hashU(uint(int(floor(t * 0.31f)) + 4096) * 2246822519U + hseed));
    float hair = saturate(0.55f * hairA + 0.45f * hairB);
    float tooth = 0.5f + (paperH - 0.5f) * S.tooth;
    float gateLevel = dryness * 0.95f;
    float gate = smoothstep(gateLevel - 0.12f, gateLevel + 0.12f, hair * 0.6f + tooth * 0.55f);
    float mask = mix(1.0f, gate, saturate(dryness * 1.6f));

    float flow = INK_FLOW * T.load * (0.30f + 0.70f * p) * sqrt(saturate(d.reservoir));
    float room = saturate(1.0f - existing / (INK_HCAP * (1.0f + 1.5f * wash)));
    // Time-based flow (pooling where the brush lingers) plus a small film
    // proportional to distance so quick flicks still leave a mark.
    float film = 0.55f * T.load * min(d.ds, r) / r;
    float w = (flow * d.dt + film) * prof * mask * room * inkWaterMultiplier(wash);
    out.water = w;
    out.pigment = inkDensity(T.color.xyz) * (w * inkConcentration(wash));
    return out;
}

// ---------------------------------------------------------------------------
// Ink: thin-film flow, absorption, settling, evaporation
// ---------------------------------------------------------------------------

struct InkCell {
    float  h;       // surface water depth
    float3 p;       // suspended pigment density
    float  m;       // fibre moisture 0..1
    float  z0;      // terrain height (inkTerrain)
    float  seal;    // surfaceSealing
};

struct InkFlux {
    float  w;       // water a -> b
    float3 p;       // pigment a -> b
};

// Conservative flux between two neighbouring cells: flux(a,b) == -flux(b,a).
// Water moves down the free-surface gradient with a thin-film mobility, and
// only advances onto dry paper once the head exceeds a surface-tension
// threshold. That is what keeps edges crisp and makes ink pool.
SPL_INLINE InkFlux inkPairFlux(InkCell a, InkCell b, float tauDry)
{
    InkFlux f;
    f.w = 0.0f;
    f.p = float3(0.0f);
    float d = (a.z0 + a.h) - (b.z0 + b.h);
    bool aHigh = d > 0.0f;
    float recvH = aHigh ? b.h : a.h;
    float recvM = aHigh ? b.m : a.m;
    float recvS = aHigh ? b.seal : a.seal;
    float tau = recvH < INK_HWET ? tauDry * (1.0f - 0.85f * recvM) * (1.0f + 0.8f * recvS) : 0.0f;
    float g = min(max(abs(d) - tau, 0.0f), INK_DMAX);
    float hUp = aHigh ? a.h : b.h;
    float3 pUp = aHigh ? a.p : b.p;
    if (g > 0.0f && hUp > 1e-6f) {
        float mob = min(hUp * hUp / (hUp + INK_HREF), INK_MOBMAX);
        float w = INK_KFLOW * g * mob;
        float sgn = aHigh ? 1.0f : -1.0f;
        f.w = sgn * w;
        f.p = pUp * (sgn * w / hUp);
    }
    if (a.h > INK_HWET && b.h > INK_HWET) {
        float hm = min(a.h, b.h);
        f.p += INK_PIGDIFF * hm * (a.p / a.h - b.p / b.h);
    }
    return f;
}

struct InkStepOut {
    float  h;
    float3 p;
    float  m;
    float3 stainAdd;
};

// farWet: fraction (0..1) of four cells two pixels away (diagonally) that
// are wet; with the direct neighbours it defines a 2-3 px drying rim.
SPL_INLINE InkStepOut inkStep(InkCell c, InkCell nl, InkCell nr, InkCell nu, InkCell nd,
                              float farWet, float paperH, float absorbLocal,
                              SplatSurfaceParams S, float dt)
{
    InkFlux fl = inkPairFlux(c, nl, S.tauDry);
    InkFlux fr = inkPairFlux(c, nr, S.tauDry);
    InkFlux fu = inkPairFlux(c, nu, S.tauDry);
    InkFlux fd = inkPairFlux(c, nd, S.tauDry);

    float h = max(c.h - (fl.w + fr.w + fu.w + fd.w), 0.0f);
    float3 p = max(c.p - (fl.p + fr.p + fu.p + fd.p), float3(0.0f));
    float m = c.m;
    float3 stain = float3(0.0f);

    float openness = absorbLocal * (1.0f - c.seal);

    if (h > 0.0f) {
        // Soak into the fibres. Particles travel with the water and lodge in
        // the paper, so absorption also stains.
        float dAbs = min(h, S.absorbency * openness * max(1.0f - m, 0.0f) * dt);
        float frac = dAbs / h;
        float3 lodged = p * (frac * 0.35f);
        stain += lodged;
        p -= lodged;
        h -= dAbs;
        m += dAbs / S.capacity;

        // Settling: faster in shallow water and in the paper's valleys.
        float valley = saturate(1.0f - paperH);
        float rate = S.settle * (1.0f + S.granulation * valley * valley) * dt / (h + 0.15f);
        rate = min(rate, 1.0f);
        stain += p * rate;
        p -= p * rate;

        // Evaporation is fastest in a band along the rim of a wet area; the
        // film flows outward to replace it and carries pigment there, which
        // is what leaves the darker edge (coffee ring) when it dries.
        float wetN = step(INK_HWET, nl.h) + step(INK_HWET, nr.h) + step(INK_HWET, nu.h) + step(INK_HWET, nd.h);
        float edge = 1.0f - (0.125f * wetN + 0.5f * farWet);
        float e = S.evaporation * dt * (1.0f + S.edgeEvaporation * edge);
        h = max(h - e, 0.0f);
    }

    if (h < INK_HMIN) {
        stain += p;
        p = float3(0.0f);
        h = 0.0f;
    }

    // Moisture spreads through the fibres and slowly dries; under standing
    // water the fibres stay saturated.
    float lap = (nl.m + nr.m + nu.m + nd.m) - 4.0f * c.m;
    m += S.capillary * openness * lap;
    m -= S.moistureEvap * dt * (h > 0.0f ? 0.15f : 1.0f);
    m = clamp(m, 0.0f, 1.0f);
    if (m < 0.002f) m = 0.0f;

    InkStepOut o;
    o.h = h;
    o.p = p;
    o.m = m;
    o.stainAdd = stain;
    return o;
}

// ---------------------------------------------------------------------------
// Graphite (soft 4B)
// ---------------------------------------------------------------------------

struct PencilOut {
    float k;        // deposit exponent contributed by this dab
    float burnish;  // burnish exponent contributed by this dab
};

SPL_INLINE PencilOut pencilDab(float2 x, SplatDab d, SplatToolParams T, float paperH,
                               float burnish, float paintCover, SplatSurfaceParams S)
{
    PencilOut o;
    o.k = 0.0f;
    o.burnish = 0.0f;

    float p = saturate(d.pressure);
    // 0 = upright on the point, 1 = shading with the side of the lead.
    float tilt = saturate((1.15f - d.altitude) / 0.80f);
    float r = T.radius * (0.70f + 0.40f * p);
    float rMinor = r * (1.0f + 0.7f * tilt);
    float rMajor = r * (1.0f + 3.2f * tilt);
    float2 ax = d.azimuth;
    float2 rel = x - d.pos;
    float a = dot(rel, ax) - (rMajor - r) * 0.75f;
    float b = rel.y * ax.x - rel.x * ax.y;
    float q = sq(a / rMajor) + sq(b / rMinor);
    float dn = sqrt(q);
    float aa = 0.9f / rMinor;
    float mask = 1.0f - smoothstep(1.0f - aa, 1.0f + aa, dn);
    if (mask <= 0.0f) return o;
    float prof = 1.0f - 0.30f * min(q, 1.0f);

    // The same force spread over a bigger contact patch.
    float pe = p / (1.0f + 1.8f * tilt);
    // The lead is a plane pressed into the tooth: light pressure grazes the
    // peaks, firm pressure reaches into the valleys. On smooth paper the
    // valleys are shallow compared with how much soft 4B lead deforms, so
    // the transition is broad and tone follows pressure instead of grain.
    float hs = 0.5f + (paperH - 0.5f) * (1.0f - 0.65f * burnish);
    hs = mix(hs, 0.60f, paintCover);
    float plane = 0.80f - 0.62f * pow(pe, 0.60f);
    float soft = 0.22f + 0.45f * (1.0f - S.tooth);
    float contact = smoothstep(plane - soft, plane + soft, hs);

    float travel = clamp(d.ds, 0.0f, 2.0f * rMinor) / (2.0f * rMinor);
    // Soft lead sheds more graphite the harder it is pressed.
    float amount = 0.10f + 0.90f * pow(pe, 0.9f);
    o.k = GRAPHITE_RATE * mask * prof * contact * amount * travel;
    o.burnish = 0.55f * pe * pe * mask * travel;
    return o;
}

// ---------------------------------------------------------------------------
// Oil / heavy-body acrylic
// ---------------------------------------------------------------------------

// Brush-local coordinates of canvas point x, in units of the brush radius:
// x = along the stroke (forward), y = across.
SPL_INLINE float2 oilLocal(float2 x, SplatDab d, float R)
{
    float2 rel = x - d.pos;
    return f2(dot(rel, d.dir), rel.y * d.dir.x - rel.x * d.dir.y) / R;
}

SPL_INLINE float2 oilCanvasPoint(float2 uv, SplatDab d, float R)
{
    float2 perp = f2(-d.dir.y, d.dir.x);
    return d.pos + (d.dir * uv.x + perp * uv.y) * R;
}

// Footprint radius (relative to R) at a given pressure.
SPL_INLINE float oilFootprint(float pressure)
{
    return 0.50f + 0.50f * pow(saturate(pressure), 0.65f);
}

// Bristle contact pattern in footprint space (q.y across, -1..1).
// Individual hairs vary in stiffness and length and gather in clumps; at
// low pressure or load only the stronger ones reach the canvas.
SPL_INLINE float oilBristles(float2 q, float bristles, float seed, float pressure)
{
    float across01 = q.y * 0.5f + 0.5f;
    uint s = uint(seed * 65535.0f);
    float t = across01 * bristles;
    float idx = floor(t);
    float fr = t - idx;
    float stiff = h01(hashU(uint(int(idx) + 8192) * 747796405U + s));
    float cpos = across01 * 9.0f;
    float ci = floor(cpos);
    float cf = cpos - ci;
    float c0 = h01(hashU(uint(int(ci) + 512) * 2891336453U + s));
    float c1 = h01(hashU(uint(int(ci) + 513) * 2891336453U + s));
    float clump = mix(c0, c1, smoothstep(0.0f, 1.0f, cf));
    float across = 0.90f + 0.10f * sin(PI_F * fr);
    float strength = 0.42f + 0.22f * stiff + 0.36f * clump;
    float touch = smoothstep(0.0f, 0.35f, strength - 0.80f + pressure * 0.95f);
    float reach = 0.80f + 0.20f * stiff;
    float ends = 1.0f - smoothstep(reach - 0.22f, reach, abs(q.x));
    return across * touch * ends;
}

// Contact strength between the brush and the canvas at footprint point q.
SPL_INLINE float oilContact(float2 uv, SplatDab d, SplatToolParams T, float paperH,
                            float surfacePaint, float brushVol, SplatSurfaceParams S)
{
    float p = saturate(d.pressure);
    float rf = oilFootprint(p);
    float2 q = uv / rf;
    // Filbert: a little shorter along the stroke than across.
    float e = sq(q.x / 0.85f) + sq(q.y);
    if (e >= 1.0f) return 0.0f;
    float shape = 1.0f - smoothstep(0.90f, 1.0f, sqrt(e));
    // A starving brush splits into clumps: only the stronger bristles still
    // carry paint, so the stroke breaks up instead of fading evenly.
    float carry = p * (0.4f + 0.6f * saturate(brushVol * 1.6f));
    float bristle = oilBristles(q, T.bristles, d.seed, carry);
    // Light, dry strokes only touch the tops of the tooth; paint on the
    // canvas or on the brush fills the gaps.
    float tooth = 0.5f + (paperH - 0.5f) * S.tooth;
    float level = 0.80f - 1.25f * p - 0.9f * min(brushVol, 1.0f);
    float top = tooth + surfacePaint * 1.5f;
    float gate = smoothstep(level - 0.15f, level + 0.15f, top);
    return shape * bristle * gate;
}

struct OilSide {
    float3 c;
    float  v;
};

// Paint, ink and graphite that end up under fresh paint are folded into
// both the base and the wet paint colour, which leaves the composite
// unchanged at that instant and puts them below the new paint.
struct OilBakeOut {
    float3 base;
    float3 oil;
};

SPL_INLINE OilBakeOut oilBake(float3 base, float3 oilC, float3 inkDens, float g)
{
    float3 t = exp(-max(inkDens, float3(0.0f)));
    OilBakeOut o;
    o.base = base * t;
    o.oil = oilC * t;
    float cg = graphiteCoverage(g);
    o.base = lerp(o.base, graphiteColor(), cg);
    o.oil = lerp(o.oil, graphiteColor(), cg);
    return o;
}

// What the brush sees when it lifts paint: the wet paint (already baked
// with any ink above it) plus a little graphite smeared off the surface.
SPL_INLINE OilSide oilCanvasForPickup(float3 bakedOil, float oilV, float graphite)
{
    OilSide s;
    s.c = bakedOil;
    s.v = oilV;
    float gv = max(graphite, 0.0f) * 0.12f;
    if (gv > 0.0f) {
        s.c = kmMix(s.c, s.v, graphiteColor(), gv);
        s.v += gv;
    }
    return s;
}

// Ridges: paint squeezed out along the sides of the brush (not its front
// or back, or every dab would leave a ring) is laid down thicker, while the
// belly lifts more.
SPL_INLINE float oilDepositProfile(float2 q)
{
    return 0.85f + 0.45f * smoothstep(0.55f, 0.92f, abs(q.y));
}

SPL_INLINE float oilPickupProfile(float2 q)
{
    return 1.12f - 0.45f * q.y * q.y;
}

// Canvas side of the exchange.
SPL_INLINE OilSide oilCanvasExchange(float k, float2 q, float pressure, OilSide canvas, OilSide brush)
{
    float dep = k * OIL_DEPOSIT * (0.55f + 0.90f * pressure) * oilDepositProfile(q);
    float pick = k * OIL_PICKUP * oilPickupProfile(q);
    float d = saturate(dep) * brush.v;
    float u = saturate(pick) * canvas.v;
    OilSide o;
    o.v = min(canvas.v - u + d, OIL_VMAX);
    o.c = kmMix(canvas.c, canvas.v - u, brush.c, d);
    return o;
}

// Brush side of the exchange (mirror of the above).
SPL_INLINE OilSide oilBrushExchange(float k, float2 q, float pressure, OilSide canvas, OilSide brush)
{
    float dep = k * OIL_DEPOSIT * (0.55f + 0.90f * pressure) * oilDepositProfile(q);
    float pick = k * OIL_PICKUP * oilPickupProfile(q);
    float d = saturate(dep) * brush.v;
    float u = saturate(pick) * canvas.v;
    OilSide o;
    o.v = brush.v - d + u;
    o.c = kmMix(brush.c, brush.v - d, canvas.c, u);
    return o;
}

// The brush belly keeps pushing clean paint into the contact layer while it
// lasts (`reservoir` 0..1), displacing paint the bristles picked up. The
// contact layer cannot hold more than a little over its loaded volume.
SPL_INLINE OilSide oilRefill(OilSide brush, float3 loadColor, float reservoir, float bristle)
{
    float target = OIL_VTARGET * (0.6f + 0.4f * bristle);
    float r = saturate(reservoir);
    float add = OIL_REFILL * r * (max(target - brush.v, 0.0f) + 0.45f * target);
    OilSide o;
    o.c = kmMix(brush.c, brush.v, loadColor, add);
    o.v = min(brush.v + add, target * 1.25f);
    return o;
}

// ---------------------------------------------------------------------------
// Texel packing helpers (keep the kernels in Kernels.metal and the harness
// identical: they only read texels, call these, and write results)
// ---------------------------------------------------------------------------

// paper = (height, absorb, -, -); surf = (graphite, burnish, dryH, -);
// oil = (rgb, volume); ink = (suspended rgb, water)

SPL_INLINE InkCell inkCellMake(float4 ink, float moist, float4 paper, float4 surf, float4 oil,
                               SplatSurfaceParams S)
{
    InkCell c;
    c.h = max(ink.w, 0.0f);
    c.p = max(ink.xyz, float3(0.0f));
    c.m = moist;
    c.z0 = inkTerrain(paper.x, surf.z, oil.w, S);
    c.seal = surfaceSealing(oil.w, surf.z, surf.x);
    return c;
}

SPL_INLINE InkCell inkCellDry(float4 paper, float4 surf, float4 oil, SplatSurfaceParams S)
{
    return inkCellMake(float4(0.0f), 0.0f, paper, surf, oil, S);
}

SPL_INLINE float2 pencilAccumulate(float g, float burnish, float kSum, float bSum)
{
    float gmax = GRAPHITE_MAX * (1.0f + 0.35f * burnish);
    float g2 = gmax - max(gmax - g, 0.0f) * exp(-kSum);
    float b2 = 1.0f - (1.0f - burnish) * exp(-bSum);
    return f2(max(g, g2), b2);
}

SPL_INLINE float heightAt(float4 paper, float4 surf, float4 oil, SplatSurfaceParams S)
{
    return surfaceHeightPx(paper.x, surf.y, surf.z, oil.w, S);
}

SPL_INLINE float waterSurfaceAt(float4 paper, float4 surf, float4 oil, float4 ink, SplatSurfaceParams S)
{
    return (inkTerrain(paper.x, surf.z, oil.w, S) + max(ink.w, 0.0f)) * WATER_RELIEF;
}

// Paint covering the pencil's tooth (0..1).
SPL_INLINE float paintCoverAt(float4 surf, float4 oil)
{
    return saturate((oil.w + surf.z) * 4.0f);
}

// Initial paint on a freshly loaded brush texel (uv in -1..1 brush space).
SPL_INLINE float4 oilBrushLoadTexel(float2 uv, SplatToolParams T, float seed)
{
    float b = oilBristles(uv, T.bristles, seed, 1.0f);
    float v = OIL_VTARGET * T.load * (0.6f + 0.4f * b);
    return f4(T.color.xyz, v);
}

// ---------------------------------------------------------------------------
// Composite: everything above, lit.
// ---------------------------------------------------------------------------

struct CompositeIn {
    float3 base;
    float3 oilC;
    float  oilV;
    float  dryH;
    float  graphite;
    float  burnish;
    float3 stain;
    float3 susp;
    float  water;
    float  moist;
    float  paperH;
    // surfaceHeightPx at the four neighbours (left, right, up, down)
    float  hl; float hr; float hu; float hd;
    // water surface (px) at the centre and the four neighbours
    float  wc; float wl; float wr; float wu; float wd;
};

SPL_INLINE float3 composite(CompositeIn c, SplatSurfaceParams S, float3 L)
{
    // Pigments, bottom to top.
    float3 col = c.base;
    float cov = oilCoverage(c.oilV);
    col = lerp(col, c.oilC, cov);
    float wetness = saturate(c.water * 3.0f);
    // Pigment still in suspension reads darker than when dry ("dry shift").
    col *= exp(-(c.stain + c.susp * 1.25f));
    // Damp paper and wet ink look deeper.
    col *= 1.0f - 0.10f * c.moist * (1.0f - cov) - 0.06f * wetness;
    float cg = graphiteCoverage(c.graphite);
    col = lerp(col, graphiteColor(), cg);

    // Relief lighting from paper grain and paint.
    float3 N = normalize(f3(-(c.hr - c.hl) * 0.5f, -(c.hd - c.hu) * 0.5f, 1.0f));
    float diff = dot(N, L) / L.z;
    float shade = clamp(1.0f + (diff - 1.0f) * 0.85f, 0.45f, 1.6f);
    col *= shade;

    float3 H = normalize(L + f3(0.0f, 0.0f, 1.0f));
    // Wet paint gloss.
    float paintSpec = pow(max(dot(N, H), 0.0f), 48.0f) * 0.45f * saturate(c.oilV * 4.0f);
    // Burnished graphite sheen.
    float gSpec = pow(max(dot(N, H), 0.0f), 6.0f) * 0.16f * cg * (0.3f + 0.7f * c.burnish);
    float3 spec = float3(paintSpec + gSpec);

    // Water film: glossy highlight where the film curves, plus a faint
    // sky reflection over the whole wet area.
    if (c.water > 0.0f) {
        float3 Nw = normalize(f3(-(c.wr - c.wl) * 0.5f, -(c.wd - c.wu) * 0.5f, 1.0f));
        // Highlight only where the film curves towards the light: subtract
        // what a flat film would reflect, or wide washes turn milky.
        float ws = max(pow(max(dot(Nw, H), 0.0f), 24.0f) - pow(H.z, 24.0f), 0.0f) * 0.75f;
        float rim = saturate(length(f2(c.wr - c.wl, c.wd - c.wu)) * 0.6f);
        // The bead is raised: light it a little, not just its highlight.
        float wdiff = clamp(dot(Nw, L) / L.z, 0.5f, 1.4f);
        col *= 1.0f + (wdiff - 1.0f) * 0.35f * wetness;
        spec += float3((ws + 0.04f * rim) * wetness);
    }
    return col + spec;
}

} // namespace splat

#endif // SPLAT_CORE_H
