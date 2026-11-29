// SplatTypes.h
//
// Data layouts shared by three compilers:
//   * Swift (through Splat-Bridging-Header.h, plain C)
//   * Metal Shading Language (Kernels.metal)
//   * the C++ verification harness in /harness (SPLAT_HARNESS defined)
//
// Keep this file plain C: no C++ features, no arrays inside structs (Swift
// imports those as tuples), and only simd_* vector types so that the memory
// layout is identical on the CPU and the GPU.

#ifndef SPLAT_TYPES_H
#define SPLAT_TYPES_H

#if defined(SPLAT_HARNESS)
#include "harness_simd.h"
#else
#include <simd/simd.h>
#endif

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

#define SPLAT_TOOL_INK      0
#define SPLAT_TOOL_PENCIL   1
#define SPLAT_TOOL_OIL      2

#define SPLAT_SURFACE_FLAT        0
#define SPLAT_SURFACE_GRAPH       1
#define SPLAT_SURFACE_WATERCOLOR  2

// Simulation / dirty-region tile edge in pixels. Kernels that run over tile
// lists use one threadgroup of SPLAT_TILE_SIZE x SPLAT_TILE_SIZE per tile.
#define SPLAT_TILE_SIZE     16

// Resolution of the oil brush paint buffer (brush-local space).
#define SPLAT_BRUSH_RES     128

// Resource binding slots shared by Kernels.metal and Renderer.swift.
#define TEX_PAPER       0   // r = relief height, g = absorbency
#define TEX_BASE        1   // rgb = dry reflectance under the wet paint
#define TEX_SURF        2   // r = graphite, g = burnish, b = dried paint height
#define TEX_OIL         3   // rgb = wet paint colour, a = wet paint volume
#define TEX_INK_IN      4   // rgb = suspended pigment, a = water depth
#define TEX_INK_OUT     5
#define TEX_MOIST_IN    6   // r = fibre moisture
#define TEX_MOIST_OUT   7
#define TEX_STAIN       8   // rgb = deposited ink optical density
#define TEX_DISPLAY     9   // composited sRGB image
#define TEX_BRUSH_IN    10  // oil brush: rgb = paint colour, a = volume
#define TEX_BRUSH_OUT   11

#define BUF_UNIFORMS    0
#define BUF_DABS        1
#define BUF_TILES       2   // tile xy packed in a uint; dab kernels pair xy with a dab bit mask
#define BUF_WET_FLAGS   3   // one byte per dispatched simulation tile

#define SPLAT_KERNEL_FLAG_FULL 1

// ---------------------------------------------------------------------------
// One brush/pencil contact sample on the stroke path, in canvas pixels.
// ---------------------------------------------------------------------------
typedef struct {
    simd_float2 pos;        // canvas pixel position of the contact centre
    simd_float2 dir;        // unit tangent of the stroke at this dab
    simd_float2 azimuth;    // unit vector, direction the pencil barrel leans
    float pressure;         // 0..1, already passed through the pressure curve
    float altitude;         // radians; pi/2 = pencil perpendicular to glass
    float dt;               // seconds since the previous dab of this stroke
    float ds;               // pixels travelled since the previous dab
    float speed;            // pixels / second (smoothed)
    float reservoir;        // 0..1 ink left in the brush (ink tool)
    float seed;             // per-stroke random number 0..1
    float strokeTime;       // seconds since the stroke began
    float pad0;
    float pad1;
} SplatDab;                 // 64 bytes

// ---------------------------------------------------------------------------
// Physical description of a drawing surface.
// ---------------------------------------------------------------------------
typedef struct {
    float relief;           // strength of paper grain in the lighting
    float tooth;            // how strongly grain gates dry media contact
    float absorbency;       // rate surface water soaks into the fibres
    float capacity;         // water the fibres hold before they saturate
    float tauDry;           // surface-tension threshold to wet dry paper
    float terrain;          // how strongly the paper relief steers water
    float capillary;        // moisture diffusion through the fibres
    float evaporation;      // surface water evaporation, depth units / s
    float edgeEvaporation;  // extra evaporation at wet edges (coffee ring)
    float settle;           // pigment settling rate, 1 / s
    float granulation;      // extra settling in paper valleys
    float moistureEvap;     // drying rate of water held in the fibres, 1 / s
} SplatSurfaceParams;       // 48 bytes

// ---------------------------------------------------------------------------
// The active tool.
// ---------------------------------------------------------------------------
typedef struct {
    simd_float4 color;      // linear-light RGB reflectance, a = 1
    float radius;           // maximum contact radius in canvas pixels
    float load;             // 0..1 ink / paint carried by the brush
    int   kind;             // SPLAT_TOOL_*
    float bristles;         // oil: number of bristles across the brush
    float water;            // ink: 0 = straight ink .. 1 = very dilute wash
    float pad0;
    float pad1;
    float pad2;
} SplatToolParams;          // 48 bytes

// ---------------------------------------------------------------------------
// Uniform block passed (setBytes) to every compute kernel.
// ---------------------------------------------------------------------------
typedef struct {
    simd_int2 canvasSize;   // canvas texture size in pixels
    simd_int2 rectOrigin;   // origin of the dispatch rectangle
    simd_int2 rectSize;     // size of the dispatch rectangle
    int   dabCount;         // dabs in the dab buffer (batched tools)
    int   surfaceKind;      // SPLAT_SURFACE_*
    float time;             // seconds since launch
    float dt;               // seconds represented by this dispatch
    float pxPerMM;          // canvas pixels per millimetre of "paper"
    float seed;             // random seed for this dispatch
    simd_float4 light;      // xyz = unit vector towards the key light
    SplatSurfaceParams surface;
    SplatToolParams tool;
    SplatDab dab;           // the single dab for per-dab kernels (oil)
    int   tileCount;        // number of tiles in the tile list
    int   flags;            // kernel specific
    float pad0;
    float pad1;
} SplatUniforms;            // 240 bytes

// ---------------------------------------------------------------------------
// Uniforms for drawing the composited canvas into the view.
// ---------------------------------------------------------------------------
typedef struct {
    simd_float2 canvasSize;  // canvas pixels
    simd_float2 offset;      // drawable pixels of the canvas origin
    float scale;             // drawable pixels per canvas pixel
    float pad0;
    float pad1;
    float pad2;
} SplatDisplayUniforms;      // 32 bytes

// ---------------------------------------------------------------------------
// Default tuning. Used by Swift and by the harness; never by Metal code.
// ---------------------------------------------------------------------------
#if !defined(__METAL_VERSION__)

// The display can accept new dabs between fluid updates. Use this clock
// in both the app and stroke replay so transport and drying advance together.
typedef struct {
    int count;
    float dt;
} SplatInkFrame;

static inline SplatInkFrame SplatInkAdvance(double elapsed)
{
    const double interval = 1.0 / 60.0;
    SplatInkFrame frame = {0, 0};
    if (elapsed < interval - 0.001) return frame;
    // Restart after suspension. Cap shorter stalls to four substeps so the
    // active-tile halo covers every intermediate front before GPU readback.
    if (elapsed > 0.25) elapsed = interval;
    if (elapsed > 4 * interval) elapsed = 4 * interval;
    frame.count = 1;
    while (elapsed > frame.count * (interval + 0.001)) ++frame.count;
    frame.dt = (float)(elapsed / frame.count);
    return frame;
}

static inline SplatSurfaceParams SplatDefaultSurface(int kind)
{
    SplatSurfaceParams p;
    if (kind == SPLAT_SURFACE_GRAPH) {
        // Uncoated 90 gsm paper: smooth, thirsty, fibrous. Ink feathers a
        // little, soaks in fast and leaves a damp halo.
        p.relief          = 0.30f;
        p.tooth           = 0.55f;
        p.absorbency      = 1.10f;
        p.capacity        = 0.60f;
        p.tauDry          = 0.26f;
        p.terrain         = 0.22f;
        p.capillary       = 0.040f;
        p.evaporation     = 0.30f;
        p.edgeEvaporation = 4.0f;
        p.settle          = 0.15f;
        p.granulation     = 0.5f;
        p.moistureEvap    = 0.30f;
    } else if (kind == SPLAT_SURFACE_WATERCOLOR) {
        // 300 gsm cold-press cotton: strong tooth, internally sized so it
        // drinks water but holds it near the surface.
        p.relief          = 1.00f;
        p.tooth           = 1.00f;
        p.absorbency      = 0.55f;
        p.capacity        = 1.40f;
        p.tauDry          = 0.22f;
        p.terrain         = 0.55f;
        p.capillary       = 0.060f;
        p.evaporation     = 0.22f;
        p.edgeEvaporation = 5.0f;
        p.settle          = 0.12f;
        p.granulation     = 2.5f;
        p.moistureEvap    = 0.18f;
    } else {
        // Flat white: smooth hard-sized bristol. Ink sits on top as a bead,
        // pools, and dries slowly with a darker rim.
        p.relief          = 0.18f;
        p.tooth           = 0.40f;
        p.absorbency      = 0.18f;
        p.capacity        = 0.35f;
        p.tauDry          = 0.34f;
        p.terrain         = 0.12f;
        p.capillary       = 0.010f;
        p.evaporation     = 0.26f;
        p.edgeEvaporation = 6.0f;
        p.settle          = 0.06f;
        p.granulation     = 0.3f;
        p.moistureEvap    = 0.40f;
    }
    return p;
}

#endif // !__METAL_VERSION__

#endif // SPLAT_TYPES_H
