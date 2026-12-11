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
#define SPLAT_TOOL_SPONGE   3   // drinks wet ink (k_inkDeposit), smears ink, paint and pencil

#define SPLAT_SURFACE_FLAT        0
#define SPLAT_SURFACE_GRAPH       1
#define SPLAT_SURFACE_WATERCOLOR  2
#define SPLAT_SURFACE_DOT         3   // graph paper's stock, dot grid
// Or'd into any of the above: the same texture on nearly black slate stock.
#define SPLAT_SURFACE_DARK_BIT    16
#define SPLAT_SURFACE_TEXTURE(k)  ((k) & 15)
#define SPLAT_SURFACE_IS_DARK(k)  (((k) & SPLAT_SURFACE_DARK_BIT) != 0)
// Or'd in: a paper set in the canvas settings (Tint, Texture, Pattern),
// its fields packed in the bits above. The low bits still name the
// nearest of the four papers (flat, or watercolour for a rough texture),
// which the dry-time table goes by.
#define SPLAT_SURFACE_CUSTOM_BIT  32
#define SPLAT_SURFACE_IS_CUSTOM(k) (((k) & SPLAT_SURFACE_CUSTOM_BIT) != 0)
// Texture 0 (smooth bristol) .. 127 (cold-press watercolour).
#define SPLAT_SURFACE_GRAIN(k)    (((k) >> 6) & 127)
// SPLAT_PATTERN_*, printed on the stock.
#define SPLAT_SURFACE_PATTERN(k)  (((k) >> 13) & 7)
// Pattern spacing step 0..31: 0.5x * 8^(step / 30), so step 10 is 1x.
#define SPLAT_SURFACE_SPACING(k)  (((k) >> 16) & 31)
// Tint: hue 0..63 round the colour wheel, strength 0 (none) .. 15.
#define SPLAT_SURFACE_HUE(k)      (((k) >> 21) & 63)
#define SPLAT_SURFACE_TINT(k)     (((k) >> 27) & 15)

#define SPLAT_PATTERN_NONE        0
#define SPLAT_PATTERN_GRID        1   // quarter-inch graph rule
#define SPLAT_PATTERN_DOT         2   // 5 mm dot grid
#define SPLAT_PATTERN_LINES       3   // ruled lines, 7 mm apart
#define SPLAT_PATTERN_ISOMETRIC   4   // triangles: vertical rule and rules at 30 degrees

// Simulation / dirty-region tile edge in pixels. Kernels that run over tile
// lists use one threadgroup of SPLAT_TILE_SIZE x SPLAT_TILE_SIZE per tile.
#define SPLAT_TILE_SIZE     16

// Resolution of the oil brush paint buffer (brush-local space).
#define SPLAT_BRUSH_RES     128

// Fine pixels per coarse ink cell. A 16 px tile holds 4 x 4 coarse cells.
#define SPLAT_INK_COARSE    4

// Resource binding slots shared by Kernels.metal and Renderer.swift.
#define TEX_PAPER       0   // r = relief height, g = absorbency, b = albedo shading, a = printed rule
#define TEX_BASE        1   // rgb = dry reflectance under the wet paint on white paper, a = paper showing through
#define TEX_SURF        2   // r = pencil amount, g = burnish, b = dried paint height, a = paint relief - 1
#define TEX_OIL         3   // rgb = wet paint colour, a = wet paint volume
#define TEX_INK         4   // fine ink (authoritative): rgb = suspended pigment, a = water depth
#define TEX_INK_NEXT    5   // fine ink pass output, copied back to TEX_INK
#define TEX_CFIELD      6   // coarse: rg = velocity (fine px / s), b = fibre moisture, a = puddle stir
#define TEX_CFIELD_NEXT 7
#define TEX_STAIN       8   // rgb = deposited ink optical density, a = light ink body (scattering)
#define TEX_DISPLAY     9   // composited sRGB image
#define TEX_BRUSH_IN    10  // brush paint: rgb = colour, a = volume
#define TEX_BRUSH_OUT   11
#define TEX_CWATER      12  // coarse: r = mean water, g = wet fraction, b = mean absorbed, a = mean paint
#define TEX_CPAPER      13  // coarse: r = mean relief, g = mean absorbency, b = sizing (uneven drying)
#define TEX_BRUSH_INK_IN  14  // brush ink: rgb = carried pigment, a = carried water
#define TEX_BRUSH_INK_OUT 15
#define TEX_LEAD        16  // rgb = optical density of the pencil colour laid here, a = share of the
                            // lodged ink a drying edge left that water can still lift
#define TEX_BRUSH_LEAD_IN  17  // sponge: rgb = density of the graphite it carries, a = graphite amount
#define TEX_BRUSH_LEAD_OUT 18
#define TEX_SOLUBLE     19  // r = share of the pencil laid here that water can dissolve (water-soluble leads)
#define TEX_SHIFT_SRC   20  // k_shiftLayer: a copy of one layer as it was before the move
#define TEX_SHIFT_DST   21  // k_shiftLayer: that layer, moved
// A piece floating over the canvas (lifted with the scissors, or a pasted
// image) before it is placed. Piece pixels, "zero is empty":
#define TEX_PIECE_BASE  22  // rgb = paint on black (base rgb - base a), a = how much it hides the paper
#define TEX_PIECE_SURF  23  // as TEX_SURF
#define TEX_PIECE_STAIN 24  // as TEX_STAIN
#define TEX_PIECE_LEAD  25  // rgb = as TEX_LEAD, a = as TEX_SOLUBLE
#define TEX_PIECE_MASK  26  // k_liftPiece: r = inside the drawn outline (antialiased)
#define TEX_PIECE_IMAGE 27  // k_pieceFromImage: the image, sRGB, premultiplied alpha
#define TEX_PIECE_TEAR  28  // k_placePiece, k_tear: r = how much of the piece is left after tearing (1: all)
#define TEX_PIECE_OIL   29  // wet paint, still workable: rgb = colour x volume, a = volume
#define TEX_STAMP       30  // k_stamp: r = the stamp's face (1 where it is raised, antialiased)
// k_composite in a layered scrap (SPLAT_COMPOSITE_LAYERS): the other layers,
// flattened, sRGB with premultiplied alpha. They share their slots with
// two piece textures, which k_composite never binds.
#define TEX_LAYERS_UNDER 22
#define TEX_LAYERS_OVER  23

#define BUF_UNIFORMS    0
#define BUF_DABS        1
#define BUF_TILES       2   // tile xy packed in a uint; dab kernels pair xy with a dab bit mask
#define BUF_WET_FLAGS   3   // one byte per dispatched tile (see SPLAT_TILE_*)
#define BUF_TILE_DT     4   // float per canvas tile: seconds advanced this pass, 0 = not simulated
#define BUF_PIECE       5   // SplatPieceUniforms
#define BUF_COUNT       6   // k_liftPiece: atomic count of lifted pixels that hold marks
#define BUF_TEAR        7   // SplatTearUniforms
#define BUF_PIECE_WARP  8   // SplatPieceWarp
#define BUF_STAMP       9   // SplatStampUniforms

// Per-tile feedback from the ink passes.
#define SPLAT_TILE_WET      1   // surface water remains
#define SPLAT_TILE_FLOWING  2   // carried by flow or a wet front advanced: step at full rate
#define SPLAT_TILE_MOIST    4   // fibres still damp (coarse field)
#define SPLAT_TILE_CHANGED  8   // something visible changed: recomposite

// k_oilBrushLoad / k_oilBrush / k_oilCanvas modes (SplatUniforms.flags)
#define SPLAT_EXCHANGE_OIL  0   // oil brush: paint + carried ink
#define SPLAT_EXCHANGE_INK  1   // ink brush: mixes wet ink, drags wet paint
#define SPLAT_EXCHANGE_SPONGE 2 // sponge: smears wet ink and paint, smudges pencil

// k_composite modes (SplatUniforms.flags)
#define SPLAT_COMPOSITE_VIEW   0   // on the current paper
#define SPLAT_COMPOSITE_CLEAR  1   // on flat white, alpha = paint covering the paper (export)
#define SPLAT_COMPOSITE_PAPER  2   // the current paper alone, as if every layer were empty (move preview)
// Or'ed with VIEW or PAPER for a layered scrap (one opened from a PSD): the
// open layer's marks as CLEAR makes them, laid as a transparent export
// lays them (ImageExport.whiteToAlpha) at SplatUniforms.layerOpacity,
// between the paper's colour with the layers under it (TEX_LAYERS_UNDER)
// and the layers over it (TEX_LAYERS_OVER). With PAPER: the paper and the
// layers under the open one only (the move preview's still part).
#define SPLAT_COMPOSITE_LAYERS 4
#define SPLAT_COMPOSITE_MODE(flags) ((flags) & 3)

#define SPLAT_KERNEL_FLAG_FULL 1

// k_dryAll modes (SplatUniforms.flags)
#define SPLAT_DRY_ALL       0   // wet paint and ink dry
#define SPLAT_DRY_INK_ONLY  1   // only the ink dries; wet paint stays wet (the scissors, placing)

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
    float seed;             // per-stroke random number 0..1 (re-forms the brush)
    float strokeTime;       // seconds since the stroke began
    float travel;           // canvas pixels travelled since the stroke began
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
    float mottle;           // uneven sizing: blotchy evaporation and settling
    float edgeTexture;      // fibre-scale irregularity of a wet front
    float resScale;         // canvas pixels per reference pixel (264 ppi)
    float swirl;            // eddies in a puddle that stir ink dropped in, px / s
    float frontRate;        // how fast a wet front advances onto dry paper (dry time), 1 = natural
    float feather;          // how strongly the fibres steer wet fronts and ink in water (branching)
    float tray;             // 1: the mixing tray (ink stays in the water, and a brush lifts any
                            // that lodged back into it, so it can always be mixed)
    float padS2;
} SplatSurfaceParams;       // 80 bytes

// ---------------------------------------------------------------------------
// The active tool.
// ---------------------------------------------------------------------------
typedef struct {
    simd_float4 color;      // linear-light RGB reflectance, a = 1
    float radius;           // maximum contact radius in canvas pixels
    float load;             // 0..1 ink / paint carried by the brush
    int   kind;             // SPLAT_TOOL_*
    float bristles;         // oil: number of bristles across the brush
    float water;            // ink: 0 = straight ink .. 1 = very dilute wash; pencil: 1 = water-soluble lead
    float presence;         // ink: 0 = smooth film .. 1 = strong hair marks
    float paintDensity;     // oil: 0 = soft paint that levels smooth .. 1 = stiff impasto
    float shape;            // sponge: outline, 0 = roughly round, 1 = roughly square, 2 = torn
    float erase;            // 1: the pencil and ink take away instead of laying down, the oil brush carries solvent
    float neat;             // ink: 1 = full strength whatever `water` (the mixing tray), which then
                            // sets only how much liquid the brush lays, not how dilute it is
    float hardness;         // pencil grade, 0 = 8B .. 1 = 6H (splat::pencilGrade); below 0 the pencil
                            // as it was before grades (strokes older versions recorded)
    float padT3;
} SplatToolParams;          // 64 bytes

// ---------------------------------------------------------------------------
// Uniform block passed (setBytes) to every compute kernel.
// ---------------------------------------------------------------------------
typedef struct {
    simd_int2 canvasSize;   // canvas texture size in pixels
    simd_int2 rectOrigin;   // origin of the dispatch rectangle
    simd_int2 rectSize;     // size of the dispatch rectangle
    int   dabCount;         // dabs in the dab buffer (batched tools)
    int   surfaceKind;      // SPLAT_SURFACE_*
    float time;             // document seconds (turns the eddies in standing ink)
    float dt;               // seconds represented by this dispatch
    float pxPerMM;          // canvas pixels per millimetre of "paper"
    float seed;             // random seed for this dispatch
    simd_float4 light;      // xyz = unit vector towards the key light
    SplatSurfaceParams surface;
    SplatToolParams tool;
    SplatDab dab;           // the single dab for per-dab kernels (oil)
    int   tileCount;        // number of tiles in the tile list
    int   flags;            // kernel specific
    int   coarseW;          // coarse ink grid size
    int   coarseH;
    simd_float2 paperOrigin; // canvas pixel offset of this canvas on the sheet
    float layerOpacity;     // k_composite with SPLAT_COMPOSITE_LAYERS: the open layer's opacity
    float patternFade;      // k_paperInit: how faint the paper's printed pattern is (0 = as printed, 1 = gone)
} SplatUniforms;            // 288 bytes

// ---------------------------------------------------------------------------
// Uniforms for drawing the composited canvas into the view.
// ---------------------------------------------------------------------------
typedef struct {
    simd_float2 canvasSize;  // canvas pixels
    simd_float2 offset;      // drawable pixels of the canvas origin
    float scale;             // drawable pixels per canvas pixel
    float moving;            // 1 while the move tool drags the marks (textures 1 and 2 bound)
    simd_float2 shift;       // canvas pixels the marks are dragged by (while moving)
    float fold;              // 1 to draw a notebook page's fold down the middle
    float radius;            // drawable pixels of rounding at the canvas corners (0: square)
    float floating;          // 1 while a piece floats over the canvas (textures 3 to 6, and its
                             // tear in 8, bound)
    float backdrop;          // 1: the canvas holds marks only (on white, alpha = cover), laid
                             // over texture 7, a picture under the canvas (the mixing tray)
    // Canvas pixel -> piece pixel while floating: (dot(axisX, p - center),
    // dot(axisY, p - center)) + size / 2.
    simd_float2 pieceCenter;
    simd_float2 pieceAxisX;
    simd_float2 pieceAxisY;
    simd_float2 pieceSize;
    // The mixing tray's well (canvas pixels: x0, y0, x1, y1) with its
    // corner radius; marks outside it (on the rim) are not shown. Off
    // when wellRadius is 0.
    simd_float4 well;
    float wellRadius;
    float layers;            // 1: a layered scrap; while moving, texture 12 (the layers over
                             // the open one, premultiplied) is laid over the dragged marks
    // The page turned on screen (cos, sin of the clockwise turn) about
    // turnPivot (drawable pixels): a drawable point is turned back by it
    // before anything else. Off when turn is (0, 0).
    simd_float2 turn;
    // The canvas's place in the view at zoom 1 (drawable pixels: x0, y0,
    // x1, y1). Zoomed in, the canvas is shown only inside it, so its edge
    // stays where it was. Off when x1 <= x0.
    simd_float4 frame;
    // A guide (a pasted image or cut marks held over the canvas to work
    // from, see Renderer.makeGuide): canvas pixel -> guide pixel as for
    // the floating piece; textures 9 (its base, as an image piece's) and
    // 10 (what tearing left of it). Shown at guideOpacity, and when
    // guideTint.w is 1 coloured: its darks in guideTint.rgb (linear), its
    // lights white.
    simd_float2 guideCenter;
    simd_float2 guideAxisX;
    simd_float2 guideAxisY;
    simd_float2 guideSize;
    simd_float4 guideTint;
    float guide;             // 1: a guide is shown
    float guideOpacity;
    simd_float2 turnPivot;
    // The floating piece's colour and repeats, as SplatPieceUniforms'.
    simd_float4 pieceTint;
    simd_float2 pieceStepX;
    float pieceHue;
    float pieceWarp;
    simd_int4 pieceGrid;
    simd_float2 pieceStepY;
    float pieceGridPad0;
    float pieceGridPad1;
    // The floating piece cut down to its pixels pieceCrop.x...z across and
    // pieceCrop.y...w down (off when z <= x; see SplatPieceUniforms.crop).
    // Cut marks' part outside it shows where they were lifted from
    // (pieceHome 1): canvas pixel -> piece pixel there as above, by
    // pieceHomeCenter and pieceHomeAxisX/Y.
    simd_float4 pieceCrop;
    simd_float2 pieceHomeCenter;
    simd_float2 pieceHomeAxisX;
    simd_float2 pieceHomeAxisY;
    float pieceHome;
    float pieceHomePad;
} SplatDisplayUniforms;      // 304 bytes

// ---------------------------------------------------------------------------
// A piece being lifted or placed (k_liftPiece, k_pieceFromImage,
// k_placePiece). Canvas pixel p (continuous) -> piece pixel
// (dot(axisX, p - center), dot(axisY, p - center)) + size / 2.
// ---------------------------------------------------------------------------
typedef struct {
    simd_float2 center;      // canvas pixels where the piece's centre lands
    simd_float2 axisX;
    simd_float2 axisY;
    simd_float2 size;        // piece pixels
    simd_int2 origin;        // k_liftPiece: canvas pixel of piece pixel (0, 0)
    int   taps;              // k_placePiece: n x n samples per canvas pixel (shrinking)
    int   image;             // 1: only TEX_PIECE_BASE holds anything (a pasted image)
    // Where it is placed or shown (k_placePiece, k_pieceRaster): its
    // colour turned by `hue` (turns) and tinted (rgb sRGB, a = how far),
    // see splat::pieceAdjusted; and repeated in a grid of copies,
    // columns grid.x...grid.z and rows grid.y...grid.w, copy (i, j) laid
    // i * stepX + j * stepY piece pixels from the piece, plus its offset
    // in SplatPieceWarp when `warp` > 0 (the longest offset, piece pixels;
    // see splat::pieceCopiesAt; grid all zero: the piece alone).
    simd_float4 tint;
    simd_float2 stepX;
    float hue;
    float warp;
    simd_int4 grid;
    simd_float2 stepY;
    // Cropped (its side handles): only its pixels crop.x...crop.z across
    // and crop.y...crop.w down are laid or shown, or, with cropOutside 1,
    // only the rest (cut marks' part outside a crop, put back where they
    // were lifted from). Off when crop.z <= crop.x.
    float cropOutside;
    float piecePad1;
    simd_float4 crop;
} SplatPieceUniforms;        // 128 bytes

// Each copy's offset from its place on the grid (piece pixels), row by
// row from the grid's first column and row (BUF_PIECE_WARP, and buffer 1
// of f_display), read only when the piece's `warp` is above zero.
#define SPLAT_PIECE_COPIES_MAX 400
typedef struct {
    simd_float2 offset[SPLAT_PIECE_COPIES_MAX];
} SplatPieceWarp;            // 3200 bytes

// ---------------------------------------------------------------------------
// The tear tool (k_tear): one stretch of a pull from a to b (x, y and the
// tool's radius, tear units) over piece pixels [rect.x, rect.z) x
// [rect.y, rect.w). Piece pixel q is at tear point (q + 0.5 + origin) / unit.
// ---------------------------------------------------------------------------
typedef struct {
    simd_float4 a;
    simd_float4 b;
    simd_float2 origin;
    float unit;
    float scale;      // size of the edge's wander and fibres (1: as usual)
    simd_int4 rect;
} SplatTearUniforms;          // 64 bytes

// ---------------------------------------------------------------------------
// A rubber stamp pressed on the page (k_stamp, see splat::stampInk).
// Canvas pixel p (continuous) -> stamp pixel
// (dot(axisX, p - center), dot(axisY, p - center)) + size / 2.
// ---------------------------------------------------------------------------
typedef struct {
    simd_float2 center;      // canvas pixels where the stamp's middle lands
    simd_float2 axisX;
    simd_float2 axisY;
    simd_float2 size;        // stamp pixels
    simd_float4 color;       // the ink, linear rgb (a unused)
    float pressure;          // how hard it was pressed, 0...1
    float grain;             // canvas pixels per reference pixel of paper (the ink's own grain)
    float seed;              // 0...1, this print: how the pad inked it and how it rocked
    float faceSeed;          // 0...1, the stamp itself: its rubber's ragged cut and worn pits
} SplatStampUniforms;        // 64 bytes

// ---------------------------------------------------------------------------
// Default tuning. Used by Swift and by the harness; never by Metal code.
// ---------------------------------------------------------------------------
#if !defined(__METAL_VERSION__)

static inline SplatSurfaceParams SplatPaperSurface(int kind)
{
    SplatSurfaceParams p;
    kind = SPLAT_SURFACE_TEXTURE(kind);   // dark stock handles like light
    if (kind == SPLAT_SURFACE_DOT || kind == SPLAT_SURFACE_GRAPH) {
        // Uncoated 90 gsm paper: smooth, thirsty, fibrous. Ink feathers a
        // little, soaks in fast and leaves a damp halo.
        p.relief          = 0.30f;
        p.tooth           = 0.55f;
        p.absorbency      = 1.10f;
        p.capacity        = 0.60f;
        p.tauDry          = 0.26f;
        p.terrain         = 0.22f;
        p.capillary       = 0.040f;
        p.evaporation     = 0.15f;
        p.edgeEvaporation = 4.0f;
        p.settle          = 0.15f;
        p.granulation     = 0.5f;
        p.moistureEvap    = 0.30f;
        p.mottle          = 0.75f;
        p.edgeTexture     = 0.60f;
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
        p.evaporation     = 0.11f;
        p.edgeEvaporation = 5.0f;
        p.settle          = 0.12f;
        p.granulation     = 2.5f;
        p.moistureEvap    = 0.18f;
        p.mottle          = 0.80f;
        p.edgeTexture     = 0.50f;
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
        p.evaporation     = 0.13f;
        p.edgeEvaporation = 6.0f;
        p.settle          = 0.06f;
        p.granulation     = 0.3f;
        p.moistureEvap    = 0.40f;
        p.mottle          = 0.75f;
        p.edgeTexture     = 0.50f;
    }
    p.resScale = 1.0f;
    // Eddies in a puddle: ink dropped into standing water wanders through
    // it before the water soaks in.
    p.swirl = 25.0f;
    p.frontRate = 1.0f;
    p.feather = 1.0f;
    p.tray = p.padS2 = 0.0f;
    return p;
}

// The paper's physics. A paper set in the canvas settings handles as the
// bristol and the cold-press sheet mixed by its texture.
static inline SplatSurfaceParams SplatDefaultSurface(int kind)
{
    if (!SPLAT_SURFACE_IS_CUSTOM(kind)) return SplatPaperSurface(kind);
    SplatSurfaceParams a = SplatPaperSurface(SPLAT_SURFACE_FLAT);
    SplatSurfaceParams b = SplatPaperSurface(SPLAT_SURFACE_WATERCOLOR);
    float t = (float)SPLAT_SURFACE_GRAIN(kind) / 127.0f;
    float* pa = (float*)&a;
    const float* pb = (const float*)&b;
    for (unsigned i = 0; i < sizeof(SplatSurfaceParams) / sizeof(float); ++i) pa[i] += (pb[i] - pa[i]) * t;
    return a;
}

// Dry time: drying sped up (k > 1) or slowed (k < 1). Water evaporates and
// soaks in, the fibres pass it on and dry, and pigment settles k times as
// fast. Flow, mixing and eddies inside the wet area keep their pace, so a
// slower drying wash stays workable for longer. Wet fronts advance onto dry
// paper at frontRate: slowed far more steeply than k, because a wash that
// stays deep keeps spilling. Measured on a broad water stroke (k from 1
// down to 0.02), its widest wet area then stays within -15% .. +50% of
// the natural one; with frontRate = k it covered the whole test canvas.
static inline SplatSurfaceParams SplatSurfaceDrying(SplatSurfaceParams p, float k)
{
    p.evaporation  *= k;
    p.absorbency   *= k;
    p.moistureEvap *= k;
    p.capillary    *= k;
    p.settle       *= k;
    float k2 = k * k;
    p.frontRate    *= k >= 1.0f ? k : 0.003f + 0.997f * k2 * k2 * k2;
    return p;
}

#endif // !__METAL_VERSION__

#endif // SPLAT_TYPES_H
