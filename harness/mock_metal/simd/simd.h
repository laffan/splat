// Mock <simd/simd.h> for syntax-checking Kernels.metal with clang on Linux.
#pragma once
typedef float simd_float2 __attribute__((ext_vector_type(2)));
typedef float simd_float3 __attribute__((ext_vector_type(3)));
typedef float simd_float4 __attribute__((ext_vector_type(4)));
typedef int   simd_int2   __attribute__((ext_vector_type(2)));
typedef int   simd_int4   __attribute__((ext_vector_type(4)));
typedef unsigned int simd_uint2 __attribute__((ext_vector_type(2)));
