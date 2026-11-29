// harness_simd.h
//
// Stand-in for <simd/simd.h> and Metal's vector types when SplatTypes.h /
// SplatCore.h are compiled as C++ on Linux. Clang's ext_vector_type is the
// same vector extension Metal and Apple's simd library are built on, so
// swizzles, component-wise operators and 16-byte float3 alignment behave the
// same way.

#ifndef HARNESS_SIMD_H
#define HARNESS_SIMD_H

typedef float simd_float2 __attribute__((ext_vector_type(2)));
typedef float simd_float3 __attribute__((ext_vector_type(3)));
typedef float simd_float4 __attribute__((ext_vector_type(4)));
typedef int   simd_int2   __attribute__((ext_vector_type(2)));
typedef int   simd_int4   __attribute__((ext_vector_type(4)));
typedef unsigned int simd_uint2 __attribute__((ext_vector_type(2)));

#ifdef __cplusplus
typedef simd_float2 float2;
typedef simd_float3 float3;
typedef simd_float4 float4;
typedef simd_int2   int2;
typedef simd_int4   int4;
typedef simd_uint2  uint2;
#endif

#endif
