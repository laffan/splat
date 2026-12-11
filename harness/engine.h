// engine.h - CPU mirror of Kernels.metal, for verifying the paint physics
// on Linux. Every kernel has a function here calling the same SplatCore.h
// functions; only texture access differs. Ink textures emulate the GPU's
// RGBA16F storage, including the dithered rounding, and inkFrame() mirrors
// InkScheduler (Renderer.swift) so tile walls and slow steps are exercised.

#pragma once

#include "SplatCore.h"
#include <vector>
#include <cstdint>

struct Tex4 {
    int w = 0, h = 0;
    std::vector<float4> d;
    void init(int W, int H) { w = W; h = H; d.assign(size_t(W) * H, float4(0.0f)); }
    float4 read(int x, int y) const { return d[size_t(y) * w + x]; }
    float4 read(uint2 c) const { return read(int(c.x), int(c.y)); }
    void write(float4 v, int x, int y) { d[size_t(y) * w + x] = v; }
    void write(float4 v, uint2 c) { write(v, int(c.x), int(c.y)); }
    // Bilinear fetch at normalised coordinates, clamp to edge (Metal sampler).
    float4 sample(float2 uv) const;
};

struct Rect {
    int x0 = 0, y0 = 0, x1 = 0, y1 = 0;   // half-open
    bool empty() const { return x1 <= x0 || y1 <= y0; }
};

struct Engine {
    int W = 0, H = 0;           // canvas
    int CW = 0, CH = 0;         // coarse ink grid
    int TX = 0, TY = 0;         // 16 px tiles
    SplatUniforms U{};          // canvas-wide fields kept here
    Tex4 paper, base, surf, oil, ink, inkNext, stain, lead, soluble;
    Tex4 cWater, cPaper, cField, cFieldNext;
    Tex4 brushA, brushB, brushInkA, brushInkB, brushLeadA, brushLeadB;
    uint32_t frameSeed = 1;

    // Mirror of InkScheduler.
    std::vector<uint8_t> tileState;
    std::vector<double> freshUntil, lastStep;
    std::vector<float> tileDt;
    double lastSlow = -1e9;
    double lastFast = -1e9;
    bool oilCarriesInk = false;
    long fineTileSteps = 0;     // work counters
    long coarseTileSteps = 0;
    long compositeTiles = 0;    // tiles recomposited for ink
    long oldSolverTiles = 0;    // what the previous full-rate solver would step
    std::vector<uint8_t> compositeLater;   // flowing tiles deferred to the next fast step
    bool compositeDue = false;
    double proxyClock = -1;

    // resScale: canvas pixels per reference (264 ppi) pixel; pxPerMM should
    // be resScale * 264 / 25.4 for physically consistent paper.
    void init(int width, int height, int surfaceKind, float pxPerMM, float resScale = 1.0f);

    // Kernels
    void paperInit();
    void canvasClear();
    void setSurface(int surfaceKind);
    void pencil(const std::vector<SplatDab>& dabs);
    void inkDeposit(const std::vector<SplatDab>& dabs, double now = 0);
    // Tiles where the current ink stroke may stir the puddle (wet when it
    // began, as Renderer's inkStrokeOrigin); empty: nowhere, as a stroke
    // on dry paper. beginInkStroke() takes them from what is wet now.
    std::vector<uint8_t> stirTiles;
    void beginInkStroke(double now) { stirTiles = trackedWithHalo(now); }
    void oilBrushLoad(const SplatDab& first, float load, int mode = SPLAT_EXCHANGE_OIL);
    void brushDab(const SplatDab& d, int mode, double now = 0);    // k_oilBrush + k_oilCanvas (oil, ink or sponge)
    void oilDab(const SplatDab& d, double now = 0) { brushDab(d, SPLAT_EXCHANGE_OIL, now); }
    void solventDab(const SplatDab& d);                             // k_solvent
    // inkOnly: SPLAT_DRY_INK_ONLY (wet paint stays wet).
    void dryAll(bool inkOnly = false);
    void composite(std::vector<uint8_t>& rgb) const;
    // Transparent export: composite on flat white, then white-to-alpha.
    void compositeClear(std::vector<uint8_t>& rgba) const;
    void compositeRGBA(std::vector<uint8_t>& rgba, bool clear, bool paperOnly = false) const;
    // The move tool (Renderer.encodeMove): Dry, then base, surf, stain,
    // lead and soluble slide by (dx, dy); uncovered pixels are cleared.
    void moveMarks(int dx, int dy);
    // The move preview (f_display while dragging), as sRGB RGB bytes: the
    // marks composited on white slide by (dx, dy) over the paper alone.
    void movePreview(int dx, int dy, std::vector<uint8_t>& rgb) const;
    // The scissors and pasted images (Renderer: lift, place). A piece
    // (splat::Piece layers, "zero is empty") and how it maps to the canvas.
    struct PieceTex { Tex4 base, surf, stain, lead, oil; SplatPieceUniforms P{}; SplatPieceWarp W{}; };
    // k_liftPiece over the box at (x0, y0) of mask's size: Dry first, as
    // the renderer does (wetPaint: only the ink dries, as for drawings
    // made since wet paint stays wet). Returns the lifted pixels that hold
    // marks.
    int liftPiece(const Tex4& mask, int x0, int y0, PieceTex& piece, bool wetPaint = false);
    // k_pieceFromImage: rgba is sRGB with premultiplied alpha.
    void pieceFromImage(const Tex4& rgba, PieceTex& piece) const;
    // Sets piece.P so the piece's centre lands at `center` (canvas pixels),
    // `scale` canvas pixels per piece pixel, turned by `rotation` radians.
    static void pieceMapping(PieceTex& piece, float2 center, float scale, float rotation);
    // k_placePiece over the whole canvas.
    void placePiece(const PieceTex& piece, bool wetPaint = false);
    // k_stamp over the whole canvas: `face` (r = rubber, face pixels) pressed
    // as S says (see SplatStampUniforms).
    void stamp(const Tex4& face, const SplatStampUniforms& S);

    // Ink passes over explicit tiles (tileDt must be set for them).
    void inkFine(const std::vector<int>& tiles, std::vector<uint8_t>& flags);
    void inkCoarse(const std::vector<int>& tiles, const std::vector<bool>& fineRan, std::vector<uint8_t>& flags);

    // Every tracked tile (plus halo) advanced by dt: the whole wet area at
    // full rate, as a reference.
    void inkSimStep(float dt);
    // One display refresh at time `now`, scheduled like the app.
    void inkFrame(double now);
    bool inkActive() const;
    void markFresh(int tile, double now);
    float moistureAt(int x, int y) const;
    // Tiles holding wet ink or damp fibres (or freshly marked), plus a halo.
    std::vector<uint8_t> trackedWithHalo(double now) const;

    // Helpers
    Rect dabRect(const std::vector<SplatDab>& dabs, float reach) const;
    bool inside(int x, int y) const { return x >= 0 && y >= 0 && x < W && y < H; }
    int tileOf(int x, int y) const { return (y / SPLAT_TILE_SIZE) * TX + x / SPLAT_TILE_SIZE; }
    float4 store16(float4 v, int x, int y, uint32_t salt) const;   // RGBA16F write emulation
};
