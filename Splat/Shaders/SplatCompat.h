// SplatCompat.h
//
// Lets SplatCore.h compile unchanged as Metal Shading Language and as C++
// (clang, ext_vector_type) so the paint physics can be run and inspected on
// the CPU by the harness in /harness.
//
// Rules for code that includes this file (enforced by the C++ build, which
// uses -flax-vector-conversions=none):
//   * build vectors with f2/f3/f4 or a single-scalar splat: float3(0.0f)
//   * convert int vectors with toF2 / toI2 / toU2, never by casting
//   * call min/max/clamp/mix/step/smoothstep with arguments of one type;
//     for "vector, vector, scalar" interpolation use lerp()
//   * no lambdas, no recursion, no pointers, no vector comparisons
//   * floating literals carry an f suffix

#ifndef SPLAT_COMPAT_H
#define SPLAT_COMPAT_H

#if defined(__METAL_VERSION__)

#include <metal_stdlib>
using namespace metal;

#define SPL_CONSTANT constant
#define SPL_INLINE   inline

namespace splat {

SPL_INLINE float2 toF2(int2 v)  { return float2(v); }
SPL_INLINE float2 toF2(uint2 v) { return float2(v); }
SPL_INLINE int2   toI2(float2 v) { return int2(v); }
SPL_INLINE int2   toI2(uint2 v)  { return int2(v); }
SPL_INLINE uint2  toU2(int2 v)   { return uint2(v); }
// Round to the nearest 16-bit float (round-to-nearest-even per the MSL
// conversion rules), so writes to half textures are exact and dithering
// before this rounding is unbiased whatever the texture write path does.
SPL_INLINE float4 roundHalf(float4 v) { return float4(half4(v)); }

} // namespace splat

#else // ------------------------------------------------------------- C++ --

#include "SplatTypes.h"

#define SPL_CONSTANT static const
#define SPL_INLINE   inline

typedef unsigned int uint;

// harness_simd.h (included via SplatTypes.h) defines float2/3/4, int2,
// uint2 ... as clang ext_vector_type, which is what Metal vectors are.

namespace splat {

SPL_INLINE float2 toF2(int2 v)  { return __builtin_convertvector(v, float2); }
SPL_INLINE float2 toF2(uint2 v) { return __builtin_convertvector(v, float2); }
SPL_INLINE int2   toI2(float2 v) { return __builtin_convertvector(v, int2); }
SPL_INLINE int2   toI2(uint2 v)  { return __builtin_convertvector(v, int2); }
SPL_INLINE uint2  toU2(int2 v)   { return __builtin_convertvector(v, uint2); }
SPL_INLINE float4 roundHalf(float4 v)
{
    float4 r;
    r.x = float(_Float16(v.x)); r.y = float(_Float16(v.y));
    r.z = float(_Float16(v.z)); r.w = float(_Float16(v.w));
    return r;
}

// ---- scalar math (clang builtins: no <cmath>, so no overload clashes) -----
SPL_INLINE float exp(float x)   { return __builtin_expf(x); }
SPL_INLINE float exp2(float x)  { return __builtin_exp2f(x); }
SPL_INLINE float log(float x)   { return __builtin_logf(x); }
SPL_INLINE float log2(float x)  { return __builtin_log2f(x); }
SPL_INLINE float sqrt(float x)  { return __builtin_sqrtf(x); }
SPL_INLINE float rsqrt(float x) { return 1.0f / __builtin_sqrtf(x); }
SPL_INLINE float pow(float x, float y) { return __builtin_powf(x, y); }
SPL_INLINE float sin(float x)   { return __builtin_sinf(x); }
SPL_INLINE float cos(float x)   { return __builtin_cosf(x); }
SPL_INLINE float atan2(float y, float x) { return __builtin_atan2f(y, x); }
SPL_INLINE float floor(float x) { return __builtin_floorf(x); }
SPL_INLINE float ceil(float x)  { return __builtin_ceilf(x); }
SPL_INLINE float round(float x) { return __builtin_roundf(x); }
SPL_INLINE float abs(float x)   { return __builtin_fabsf(x); }
SPL_INLINE float fract(float x) { return x - __builtin_floorf(x); }
SPL_INLINE float fmod(float x, float y) { return __builtin_fmodf(x, y); }
SPL_INLINE float min(float a, float b) { return a < b ? a : b; }
SPL_INLINE float max(float a, float b) { return a > b ? a : b; }
SPL_INLINE int   min(int a, int b) { return a < b ? a : b; }
SPL_INLINE int   max(int a, int b) { return a > b ? a : b; }
SPL_INLINE uint  min(uint a, uint b) { return a < b ? a : b; }
SPL_INLINE uint  max(uint a, uint b) { return a > b ? a : b; }
SPL_INLINE int   abs(int a) { return a < 0 ? -a : a; }
SPL_INLINE int   clamp(int x, int a, int b) { return min(max(x, a), b); }
SPL_INLINE float clamp(float x, float a, float b) { return min(max(x, a), b); }
SPL_INLINE float saturate(float x) { return clamp(x, 0.0f, 1.0f); }
SPL_INLINE float mix(float a, float b, float t) { return a + (b - a) * t; }
SPL_INLINE float step(float e, float x) { return x < e ? 0.0f : 1.0f; }
SPL_INLINE float sign(float x) { return x > 0.0f ? 1.0f : (x < 0.0f ? -1.0f : 0.0f); }
SPL_INLINE float smoothstep(float e0, float e1, float x) {
    float t = clamp((x - e0) / (e1 - e0), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

// ---- component-wise vector math ------------------------------------------
#define SPL_V1(F) \
    SPL_INLINE float2 F(float2 v) { float2 r; r.x = F(v.x); r.y = F(v.y); return r; } \
    SPL_INLINE float3 F(float3 v) { float3 r; r.x = F(v.x); r.y = F(v.y); r.z = F(v.z); return r; } \
    SPL_INLINE float4 F(float4 v) { float4 r; r.x = F(v.x); r.y = F(v.y); r.z = F(v.z); r.w = F(v.w); return r; }
#define SPL_V2(F) \
    SPL_INLINE float2 F(float2 a, float2 b) { float2 r; r.x = F(a.x, b.x); r.y = F(a.y, b.y); return r; } \
    SPL_INLINE float3 F(float3 a, float3 b) { float3 r; r.x = F(a.x, b.x); r.y = F(a.y, b.y); r.z = F(a.z, b.z); return r; } \
    SPL_INLINE float4 F(float4 a, float4 b) { float4 r; r.x = F(a.x, b.x); r.y = F(a.y, b.y); r.z = F(a.z, b.z); r.w = F(a.w, b.w); return r; }
#define SPL_V3(F) \
    SPL_INLINE float2 F(float2 a, float2 b, float2 c) { float2 r; r.x = F(a.x, b.x, c.x); r.y = F(a.y, b.y, c.y); return r; } \
    SPL_INLINE float3 F(float3 a, float3 b, float3 c) { float3 r; r.x = F(a.x, b.x, c.x); r.y = F(a.y, b.y, c.y); r.z = F(a.z, b.z, c.z); return r; } \
    SPL_INLINE float4 F(float4 a, float4 b, float4 c) { float4 r; r.x = F(a.x, b.x, c.x); r.y = F(a.y, b.y, c.y); r.z = F(a.z, b.z, c.z); r.w = F(a.w, b.w, c.w); return r; }

SPL_V1(exp) SPL_V1(exp2) SPL_V1(log) SPL_V1(log2) SPL_V1(sqrt) SPL_V1(rsqrt)
SPL_V1(sin) SPL_V1(cos) SPL_V1(floor) SPL_V1(ceil) SPL_V1(round) SPL_V1(abs)
SPL_V1(fract) SPL_V1(saturate) SPL_V1(sign)
SPL_V2(pow) SPL_V2(min) SPL_V2(max) SPL_V2(step) SPL_V2(fmod)
SPL_V3(clamp) SPL_V3(mix) SPL_V3(smoothstep)

#undef SPL_V1
#undef SPL_V2
#undef SPL_V3

SPL_INLINE float dot(float2 a, float2 b) { return a.x * b.x + a.y * b.y; }
SPL_INLINE float dot(float3 a, float3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
SPL_INLINE float dot(float4 a, float4 b) { return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w; }
SPL_INLINE float length(float2 v) { return sqrt(dot(v, v)); }
SPL_INLINE float length(float3 v) { return sqrt(dot(v, v)); }
SPL_INLINE float distance(float2 a, float2 b) { return length(a - b); }
SPL_INLINE float2 normalize(float2 v) { return v * rsqrt(dot(v, v)); }
SPL_INLINE float3 normalize(float3 v) { return v * rsqrt(dot(v, v)); }

} // namespace splat

#endif // __METAL_VERSION__

// ---------------------------------------------------------------------------
// Constructors shared by both languages.
// ---------------------------------------------------------------------------
namespace splat {

SPL_INLINE float2 f2(float x, float y) { float2 r; r.x = x; r.y = y; return r; }
SPL_INLINE float3 f3(float x, float y, float z) { float3 r; r.x = x; r.y = y; r.z = z; return r; }
SPL_INLINE float4 f4(float x, float y, float z, float w) { float4 r; r.x = x; r.y = y; r.z = z; r.w = w; return r; }
SPL_INLINE float4 f4(float3 v, float w) { float4 r; r.x = v.x; r.y = v.y; r.z = v.z; r.w = w; return r; }
SPL_INLINE float4 f4(float2 v, float z, float w) { float4 r; r.x = v.x; r.y = v.y; r.z = z; r.w = w; return r; }
SPL_INLINE int2   i2(int x, int y) { int2 r; r.x = x; r.y = y; return r; }

SPL_INLINE float2 lerp(float2 a, float2 b, float t) { return a + (b - a) * t; }
SPL_INLINE float3 lerp(float3 a, float3 b, float t) { return a + (b - a) * t; }
SPL_INLINE float4 lerp(float4 a, float4 b, float t) { return a + (b - a) * t; }
SPL_INLINE float  sq(float x) { return x * x; }

} // namespace splat

#endif // SPLAT_COMPAT_H
