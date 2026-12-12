// Renderer.swift
//
// Owns the canvas textures and schedules the Metal kernels in Kernels.metal.
//
// Dabs can be presented on every display refresh. Ink runs on two grids
// (see SplatCore.h): fine pixels for water and pigment, a 4x coarser grid
// for flow and fibre moisture. InkScheduler (CanvasTiles.swift) steps fresh
// or flowing tiles every refresh and merely drying tiles ten times a
// second. The GPU reports per-tile state when a frame slot is reused.

import Metal
import MetalKit
import QuartzCore
import os
import ImageIO
#if canImport(UIKit)
import UIKit
#endif
import simd

/// Tool parameters; frozen for each stroke. Sizes are in reference pixels
/// (264 ppi) of the document; `resScale` converts them to canvas pixels and
/// `density` is the canvas's pixels per reference pixel of paper.
struct ToolState {
    var kind: ToolKind
    var radius: Float
    var load: Float
    /// Ink dilution, 0 = straight ink .. 1 = very dilute wash.
    var water: Float = 0
    /// Ink: how strongly the hairs mark the stroke, 0 = smooth film.
    var presence: Float = 0.5
    /// Oil: 0 = soft paint that levels smooth .. 1 = stiff impasto.
    var paintDensity: Float = 0.5
    /// Sponge outline: 0 = roughly round, 1 = roughly square, 2 = torn.
    var shape: Float = 0
    /// Pencil: a water-soluble lead, whose marks water dissolves.
    var soluble = false
    /// Pencil: its grade (0 = 8B ... 1 = 6H); nil draws as the pencil did
    /// before grades (strokes older versions recorded).
    var hardness: Float? = PencilGrade.defaultHardness
    /// The other end of the tool (a double tap on the Pencil's barrel): the
    /// pencil and ink brush erase, the oil brush carries solvent.
    var erase = false
    /// Sponge: a pattern to keep (the seed of the stroke it came from);
    /// nil gives every press a new one.
    var keptSeed: Float?
    /// Linear-light RGB.
    var color: SIMD3<Float>
    /// Canvas pixels per reference pixel, set when a stroke begins.
    var resScale: Float = 1
    /// Canvas pixels per reference pixel of paper (see StrokeDocument).
    var density: Float = 1
    /// Brush form of this stroke (bristles, hairs, nib); new for each stroke.
    var seed: Float = 0.5
    /// A redraw continuing part of a stroke (travel in canvas pixels).
    var resume: StrokeResume?

    var canvasRadius: Float { radius * resScale }

    var params: SplatToolParams {
        var p = SplatToolParams()
        p.color = SIMD4<Float>(color, 1)
        p.radius = canvasRadius
        p.load = load
        p.kind = Int32(kind.rawValue)
        // Bristle count follows the brush's size on the paper.
        p.bristles = max(16, min(canvasRadius / max(density, 0.05) * 0.5, 80))
        p.water = kind == .ink ? water : (kind == .pencil && soluble ? 1 : 0)
        p.presence = kind == .ink ? presence : 0
        p.paintDensity = paintDensity
        p.shape = kind == .sponge ? shape : 0
        p.erase = erases ? 1 : 0
        p.hardness = kind == .pencil ? (hardness ?? -1) : 0
        return p
    }

    /// Liquid the brush holds (ink: stock ink or clear water), which sets
    /// how fast a stroke runs dry.
    var strokeLoad: Float {
        if erases { return 1 }
        return kind == .ink ? max(load, water) : load
    }

    /// Erasing (pencil, ink) or lifting with solvent (oil).
    var erases: Bool { erase && kind != .sponge }

    /// A graded pencil's hardness for its dabs' reach (CanvasTiles.contact);
    /// nil for the pencil before grades and the eraser end.
    var pencilReach: Float? { kind == .pencil && !erases ? hardness : nil }

    var brushConfig: BrushConfig {
        BrushConfig(kind: kind, radius: canvasRadius, load: strokeLoad, seed: seed, resume: resume,
                    neverDry: kind == .ink && (erases || StrokeEngine.inkNeverDries(load: load)))
    }

    var recorded: RecordedTool {
        RecordedTool(kind: kind, radius: radius, load: load, water: water, presence: presence,
                     paintDensity: paintDensity, color: color, seed: seed, shape: shape,
                     soluble: kind == .pencil && soluble, erase: erases,
                     hardness: kind == .pencil ? hardness : nil)
    }

    init(kind: ToolKind, radius: Float, load: Float, water: Float = 0, presence: Float = 0.5,
         paintDensity: Float = 0.5, color: SIMD3<Float>, resScale: Float = 1, density: Float = 1,
         seed: Float = 0.5, shape: Float = 0, soluble: Bool = false, erase: Bool = false,
         hardness: Float? = PencilGrade.defaultHardness) {
        self.kind = kind
        self.radius = radius
        self.load = load
        self.water = water
        self.presence = presence
        self.paintDensity = paintDensity
        self.color = color
        self.resScale = resScale
        self.density = density
        self.seed = seed
        self.shape = shape
        self.soluble = soluble
        self.erase = erase
        self.hardness = hardness
    }

    init(_ r: RecordedTool, for doc: StrokeDocument) {
        self.init(kind: r.kind, radius: r.radius, load: r.load, water: r.water, presence: r.presence,
                  paintDensity: r.paintDensity, color: r.color, resScale: doc.scale, density: doc.density, seed: r.seed,
                  shape: r.shape, soluble: r.soluble, erase: r.erase, hardness: r.hardness)
    }
}

/// The paper: one of four textures (SPLAT_SURFACE_FLAT ... DOT) in light
/// or dark stock, or one set in the canvas settings (`custom`): a texture
/// from smooth bristol to cold-press watercolour (`grain`), a printed
/// pattern at a spacing, and a tint. Stored in documents as one Int32:
/// `texture | SPLAT_SURFACE_DARK_BIT` when dark, the settings' fields
/// packed above SPLAT_SURFACE_CUSTOM_BIT (see SplatTypes.h).
struct SurfaceKind: Equatable, Codable, CustomStringConvertible {
    enum Texture: Int, CaseIterable {
        case flat = 0
        case graph = 1
        case watercolor = 2
        case dot = 3
    }
    enum Pattern: Int, CaseIterable {
        case none = 0
        case grid = 1
        case dot = 2
        case lines = 3
        case isometric = 4
    }
    var texture: Texture
    var dark: Bool
    /// Set in the canvas settings: the fields below say what it is, and
    /// `texture` is the nearest of the four (the dry time goes by it).
    var custom = false
    /// Smooth (0) .. cold press (127).
    var grain = 0
    var pattern: Pattern = .none
    /// 0.5x * 2^(step / 10): 10 is the pattern's usual size.
    var spacing = SurfaceKind.usualSpacing
    /// 0..<64 round the colour wheel.
    var hue = 0
    /// 0 (untinted) .. 15.
    var tint = 0
    /// How strongly the pattern is printed, in percent (100: as it always
    /// was). Kept above the 32 bits the documents and the shaders read as
    /// the kind: as how much fainter, so 0 means as printed.
    var patternOpacity = 100

    static let usualSpacing = 10
    static let maxGrain = 127
    static let maxSpacing = 30
    static let hues = 64
    static let maxTint = 15

    init(_ texture: Texture, dark: Bool = false) {
        self.texture = texture
        self.dark = dark
    }

    /// A paper from the canvas settings.
    init(grain: Int, pattern: Pattern, spacing: Int, hue: Int, tint: Int, dark: Bool, patternOpacity: Int = 100) {
        self.grain = min(max(grain, 0), Self.maxGrain)
        self.texture = self.grain >= 64 ? .watercolor : .flat
        self.dark = dark
        self.custom = true
        self.pattern = pattern
        self.spacing = min(max(spacing, 0), 31)
        self.hue = ((hue % Self.hues) + Self.hues) % Self.hues
        self.tint = min(max(tint, 0), Self.maxTint)
        self.patternOpacity = min(max(patternOpacity, 0), 100)
    }

    init?(rawValue: Int) {
        // 4 was a "dark" texture (flat stock) before light/dark applied to all.
        if rawValue == 4 { self.init(.flat, dark: true); return }
        let dark = rawValue & Int(SPLAT_SURFACE_DARK_BIT) != 0
        if rawValue & Int(SPLAT_SURFACE_CUSTOM_BIT) != 0 {
            self.init(grain: (rawValue >> 6) & 127, pattern: Pattern(rawValue: (rawValue >> 13) & 7) ?? .none,
                      spacing: (rawValue >> 16) & 31, hue: (rawValue >> 21) & 63, tint: (rawValue >> 27) & 15,
                      dark: dark, patternOpacity: 100 - min((rawValue >> Self.fadeShift) & 127, 100))
            return
        }
        guard let t = Texture(rawValue: rawValue & 15) else { return nil }
        self.init(t, dark: dark)
    }

    var rawValue: Int {
        var v = texture.rawValue | (dark ? Int(SPLAT_SURFACE_DARK_BIT) : 0)
        if custom {
            v |= Int(SPLAT_SURFACE_CUSTOM_BIT) | grain << 6 | pattern.rawValue << 13 | spacing << 16
                | hue << 21 | tint << 27 | (100 - patternOpacity) << Self.fadeShift
        }
        return v
    }

    /// Where the pattern's fade sits in the stored Int, above the 32 bits
    /// of the kind (see StrokeDocument's file, which keeps it apart).
    static let fadeShift = 32

    /// The kind as the shaders read it (the low 32 bits).
    var kind32: Int32 { Int32(truncatingIfNeeded: rawValue) }
    /// How faint the pattern is, 0 (as printed) to 1 (gone).
    var patternFade: Float { custom ? Float(100 - patternOpacity) / 100 : 0 }

    /// This paper as the settings show it: the four papers as the texture
    /// and pattern they have (graph paper is fairly smooth).
    var asCustom: SurfaceKind {
        if custom { return self }
        switch texture {
        case .flat: return SurfaceKind(grain: 0, pattern: .none, spacing: Self.usualSpacing, hue: 0, tint: 0, dark: dark)
        case .graph: return SurfaceKind(grain: 20, pattern: .grid, spacing: Self.usualSpacing, hue: 0, tint: 0, dark: dark)
        case .dot: return SurfaceKind(grain: 20, pattern: .dot, spacing: Self.usualSpacing, hue: 0, tint: 0, dark: dark)
        case .watercolor:
            return SurfaceKind(grain: Self.maxGrain, pattern: .none, spacing: Self.usualSpacing, hue: 0, tint: 0, dark: dark)
        }
    }

    /// How many times the pattern's usual size.
    var spacingScale: Float { 0.5 * pow(2, Float(spacing) / 10) }

    static let flat = SurfaceKind(.flat)
    static let graph = SurfaceKind(.graph)
    static let watercolor = SurfaceKind(.watercolor)
    static let dot = SurfaceKind(.dot)

    var description: String {
        guard custom else { return "\(texture)\(dark ? " dark" : "")" }
        return "grain \(grain) \(pattern) x\(spacingScale) \(patternOpacity)% hue \(hue) tint \(tint)\(dark ? " dark" : "")"
    }

    // Codable as its stored Int.
    init(from decoder: Decoder) throws {
        let v = try decoder.singleValueContainer().decode(Int.self)
        self = SurfaceKind(rawValue: v) ?? .flat
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

final class Renderer: NSObject, MTKViewDelegate {

    // MARK: Public state (set by the UI)

    var tool = ToolState(kind: .ink, radius: 15, load: 0.7, water: 0.5, color: SIMD3<Float>(0.004, 0.004, 0.005))
    /// The pattern of the most recent sponge stroke (what "Keep pattern" keeps).
    private(set) var lastSpongeSeed: Float?
    private(set) var surface: SurfaceKind = .flat
    /// Dry time the paint is simulated with (render side; see setDryTime).
    private var dryTime: Float?

    /// The drawing as recorded strokes; the canvas is its rendering.
    private(set) var document = StrokeDocument(name: "Document 1", size: SIMD2<Float>(0, 0), scale: 1,
                                               surface: SurfaceKind.flat.rawValue)
    /// The screen's canvas in reference pixels (landscape): the size of new
    /// documents. Known once the view is on screen.
    private(set) var baseSize = SIMD2<Float>(0, 0)
    // Renderer time of the current document's second 0.
    private var documentEpoch = CACurrentMediaTime()
    private var replay: Replay?
    /// A document is being redrawn from its strokes; input is ignored.
    var isRedrawing: Bool { replay != nil }
    /// A document has been handed to `load` and its canvas not made yet:
    /// `document` and the canvas still show the one before.
    /// The document last handed to `load` or `open`: `document` once its
    /// canvas is made, which happens on the next refresh. What the app
    /// shows around the canvas (its notebook, its paper) goes by this.
    var latestDocument: StrokeDocument {
        for e in edits.reversed() {
            switch e {
            case .load(let doc), .restore(let doc, _): return doc
            default: continue
            }
        }
        return document
    }

    var hasPendingLoad: Bool {
        edits.contains {
            switch $0 {
            case .load, .restore: return true
            default: return false
            }
        }
    }
    /// No stroke, redraw or command under way (ink may still be drying).
    var isQuiet: Bool {
        replay == nil && edits.isEmpty && !strokes.isActive && !strokes.hasPendingDabs && piece == nil
    }
    /// Ink or damp paper is still being simulated.
    var isWet: Bool { inkTiles?.isActive ?? false }
    /// Redraw progress 0...1, then nil when it has finished (main thread).
    var onRedrawProgress: ((Double?) -> Void)?
    // View transform: zoom relative to fit; the page's middle slid on the
    // screen (viewShift); the page's turn on screen (radians, clockwise),
    // about its own middle.
    private var viewZoom: Float = 1 { didSet { if viewZoom != oldValue { onViewChanged?() } } }
    /// The page turned on the screen, as a notebook turned on a desk
    /// (radians, clockwise). Main thread.
    var viewTurn: Float = 0 {
        didSet {
            guard viewTurn != oldValue else { return }
            onViewChanged?()
            needsPresent = true
        }
    }
    /// The whole page slid on the screen by two fingers, in drawable
    /// pixels from the middle of the space between the bars (it may slide
    /// under the bars). Kept so some of the page stays on the screen (see
    /// shiftInView).
    private var viewShift = SIMD2<Float>(0, 0) { didSet { if viewShift != oldValue { onViewChanged?() } } }
    /// The canvas moved on screen (zoom, pan, a new size): views that
    /// follow something on it (a guide's menu) lay themselves out again.
    var onViewChanged: (() -> Void)?

    /// Message for the UI if Metal setup failed.
    private(set) var setupError: String?

    // Hooks for the offscreen checks and benchmarks in harness/.
    /// Called with each command buffer just before it is committed.
    var willCommit: ((MTLCommandBuffer) -> Void)?
    /// Never acquire a drawable (no window to present into).
    var offscreen = false
    /// Work scheduled by the last submission, in 16 x 16 tiles.
    private(set) var lastSimulatedTiles = 0
    private(set) var lastCompositedTiles = 0
    /// Flowing ink stepped on the last refresh but not yet recomposited.
    var hasDeferredComposite: Bool { !fastCompositeLater.indices.isEmpty }

    // MARK: Metal objects

    let device: MTLDevice
    private let metrics = FrameMetrics.configured()
    private let queue: MTLCommandQueue
    private var kernels: [String: MTLComputePipelineState] = [:]
    private var displayPipeline: MTLRenderPipelineState?

    // MARK: Canvas

    private(set) var canvasWidth = 0
    private(set) var canvasHeight = 0
    private var paper: MTLTexture!
    private var base: MTLTexture!
    private var surf: MTLTexture!
    private var oil: MTLTexture!
    private var ink: MTLTexture!         // TEX_INK, authoritative
    private var inkNext: MTLTexture!     // TEX_INK_NEXT, fine pass output
    private var stain: MTLTexture!
    private var lead: MTLTexture!        // pencil colour; a = liftable share of a drying ink edge
    private var soluble: MTLTexture!     // share of the pencil laid that water can dissolve
    private(set) var display: MTLTexture!
    private var exportImage: MTLTexture?
    private var exportList: MTLBuffer?
    private var brushA: MTLTexture!
    private var brushB: MTLTexture!
    private var brushInkA: MTLTexture!
    private var brushInkB: MTLTexture!
    // Graphite the sponge carries (rgb density, a amount).
    private var brushLeadA: MTLTexture!
    private var brushLeadB: MTLTexture!
    // Coarse ink grid (SPLAT_INK_COARSE px per cell).
    private var coarseW = 0
    private var coarseH = 0
    private var cWater: MTLTexture!
    private var cPaper: MTLTexture!
    private var cField: MTLTexture!
    private var cFieldNext: MTLTexture!

    private var grid: CanvasTiles!
    private var inkTiles: InkScheduler!
    private var oilTiles = TileSet(capacity: 0)
    private var oilStrokeCarriesInk = false
    // An ink stroke mixes with wet ink and drags paint once it reaches ink
    // or paint that was already on the canvas when it started.
    private var inkStrokeMixes = false
    private var inkStrokeOrigin = TileSet(capacity: 0)
    /// Tiles a water-soluble pencil has drawn on: an ink brush that
    /// reaches them works the pencil it dissolves (the brush exchange).
    private var solubleTiles = TileSet(capacity: 0)
    // The sponge has reached paint this stroke, so it may lay some down.
    private var spongeCarriesPaint = false
    private var blockGrid: CanvasTiles!
    private var pendingBlocks = TileSet(capacity: 0)
    /// Undo blocks that may hold marks (never fewer): a move saves and
    /// shifts only these and where they land.
    private var contentBlocks = TileSet(capacity: 0)
    // The move tool's preview while a drag is under way: the paper alone
    // and the marks on white, composited when the drag starts, and the
    // drag so far in canvas pixels (nil when not dragging).
    private var movePaper: MTLTexture?
    private var moveMarks: MTLTexture?
    private var moveShift: SIMD2<Float>?
    private var dirty = TileSet(capacity: 0)
    private var dabBins = DabBins(capacity: 0)

    // Two submissions keep the GPU fed without queueing a third refresh
    // of brush latency. The main thread never waits for a busy slot.
    private static let frameSlots = 2
    private let inFlight = DispatchSemaphore(value: Renderer.frameSlots)
    private var slot = 0
    private var fineListBuffers: [MTLBuffer] = []
    private var coarseListBuffers: [MTLBuffer] = []
    private var tileDtBuffers: [MTLBuffer] = []
    private var tileDtWritten: [[Int]] = []
    private var compositeListBuffers: [MTLBuffer] = []
    private var wetFlagBuffers: [MTLBuffer] = []      // fine pass feedback
    private var coarseFlagBuffers: [MTLBuffer] = []   // coarse pass feedback
    private var composed = TileSet(capacity: 0)
    // Flowing ink is recomposited at 30 Hz; tiles stepped on the skipped
    // refresh wait here so their final state is never missed.
    private var fastCompositeDue = false
    private var fastCompositeLater = TileSet(capacity: 0)

    // MARK: Strokes

    let strokes = StrokeEngine()

    private struct Segment {
        var touchdown: Double?
        var begins: Bool { touchdown != nil }
        var tool: ToolState
        var dabs: [Dab]
    }
    private var strokeTool: ToolState?
    private var touchdown: Double?

    // Keep UI commands and stroke boundaries ordered even when they arrive
    // between the same two GPU submissions.
    private enum Edit {
        case stroke(Segment)
        case surface(SurfaceKind)
        case dryTime(Float?)
        case clear
        case dry
        case undo
        case redo
        case load(StrokeDocument)
        case snapshot(completion: (UUID, CanvasSnapshot?) -> Void)
        case restore(StrokeDocument, CanvasSnapshot)
        case export(transparent: Bool, completion: (Data?) -> Void)
        case thumbnail(maxSide: Int, completion: (Data?, Int, Int) -> Void)
        case paperSwatch(width: Int, height: Int, completion: (CGImage?) -> Void)
        case pick(center: SIMD2<Int>, radius: Int, completion: (SIMD3<Float>?) -> Void)
        case pickPaint(center: SIMD2<Int>, radius: Int, completion: (SIMD3<Float>?, Float) -> Void)
        case region(origin: SIMD2<Int>, side: Int, completion: (CGImage?) -> Void)
        case moveBegin
        case move(SIMD2<Int>)
        case moveCancel
        // Pieces (the scissors, pasted images): see Piece.
        case lift(Piece, completion: ((Bool) -> Void)?)
        case pieceImage(Piece, image: MTLTexture)
        case place(Piece, at: PiecePose, torn: Bool)
        /// Put back where it was through `mask` (a cropped cut's outside).
        case placeMasked(Piece, at: PiecePose, mask: MTLTexture)
        case pieceAbort(Piece)
        /// Into the tear texture it names (the piece's when it was queued:
        /// Undo can swap in a new one).
        case tear(Piece, MTLTexture, from: SIMD3<Float>, to: SIMD3<Float>, scale: Float)
        /// Cut marks as a picture, for a guide (k_pieceRaster).
        case pieceRaster(Piece, completion: (CGImage?) -> Void)
        /// A stamp pressed onto the page (k_stamp), in canvas pixels.
        case stamp(StampPress, face: MTLTexture)
    }

    /// A stamp's print as the GPU takes it: StampPrint in canvas pixels.
    private struct StampPress {
        var center: SIMD2<Float>
        var side: Float
        var rotation: Float
        var color: SIMD3<Float>
        var ink: Float
        var seed: Float
        /// Canvas pixels to the reference pixel.
        var refScale: Float
    }
    /// The last stamp face made into a texture, by its PNG.
    private var stampFace: (data: [UInt8], texture: MTLTexture)?
    private var edits: [Edit] = [.surface(.flat), .clear]
    private var needsFullComposite = true
    private var needsPresent = true
    /// Draws a notebook page's fold, a faint line down the middle of the
    /// view (never into the canvas). Main thread.
    var showsFold = false { didSet { if showsFold != oldValue { needsPresent = true } } }
    /// The mixing tray: the canvas shows its marks alone over `backdrop`
    /// (a picture as large as the canvas, straight alpha), clear outside
    /// it, and its ink never dries.
    private(set) var backdrop: MTLTexture?
    var neverDries = false
    /// A layered scrap (opened from a PSD): the layers under and over the
    /// open one, flattened (sRGB, premultiplied, canvas sized), which the
    /// canvas is shown between (see SPLAT_COMPOSITE_LAYERS). Nil for any
    /// other drawing.
    private var layersUnder: MTLTexture?
    private var layersOver: MTLTexture?
    /// The open layer's opacity, as it is shown (its exports are opaque).
    private var layerOpacity: Float = 1
    /// Rounding at the canvas corners, in drawable pixels (0: square). Main thread.
    var cornerRadius: Float = 0 { didSet { if cornerRadius != oldValue { needsPresent = true } } }
    /// Drawable pixels kept clear around the canvas (top, left, bottom,
    /// right) when it is fitted to the view: the gutter the bars sit in.
    private var displayInsets = SIMD4<Float>(0, 0, 0, 0)

    /// Fits the canvas inside the view less these insets (UIKit points),
    /// so the top bar and sidebar sit beside it instead of over it.
    func setDisplayInsets(top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat, scale: CGFloat) {
        let i = SIMD4<Float>(Float(top), Float(left), Float(bottom), Float(right)) * Float(scale)
        guard i != displayInsets else { return }
        displayInsets = i
        onViewChanged?()
        needsPresent = true
    }

    /// The part of the drawable inside the bars: what the page is fitted
    /// to at zoom 1, before it is slid.
    private func fitArea() -> (origin: SIMD2<Float>, size: SIMD2<Float>) {
        let dw = Float(drawableSize.width), dh = Float(drawableSize.height)
        let i = displayInsets
        var w = dw - i.y - i.w, h = dh - i.x - i.z
        // Too little room left (a tiny window): ignore the insets.
        if w < dw * 0.3 || h < dh * 0.3 { return (SIMD2<Float>(0, 0), SIMD2<Float>(dw, dh)) }
        w = max(w, 1); h = max(h, 1)
        return (SIMD2<Float>(i.y, i.x), SIMD2<Float>(w, h))
    }

    /// A slide held so a band of the page (a fifth of the screen's short
    /// side, or all of it when smaller) stays on the screen, at any zoom.
    private func shiftInView(_ shift: SIMD2<Float>) -> SIMD2<Float> {
        let a = fitArea()
        let mid = a.origin + a.size * 0.5
        let screen = SIMD2<Float>(Float(drawableSize.width), Float(drawableSize.height))
        let half = SIMD2<Float>(Float(canvasWidth), Float(canvasHeight)) * 0.5 * fitScale(a) * viewZoom
        let band = pointwiseMin(half, SIMD2<Float>(repeating: 0.2 * min(screen.x, screen.y)))
        // The page's middle may go from (band - half) off the left or top
        // to as far past the right or bottom.
        let lo = band - half - mid, hi = screen - band + half - mid
        return pointwiseMin(pointwiseMax(shift, lo), pointwiseMax(lo, hi))
    }

    /// Where the page's middle is on the screen (drawable pixels): the
    /// middle of the space between the bars, slid. The page turns about it.
    private func pageMiddle() -> SIMD2<Float> {
        let a = fitArea()
        return a.origin + a.size * 0.5 + shiftInView(viewShift)
    }
    private var drawableSize = CGSize.zero { didSet { if drawableSize != oldValue { onViewChanged?() } } }

    // MARK: Undo

    // Allocate undo storage on the first write to each 64px square.
    // Width is a multiple of 64 so all texture-to-buffer rows are 256-byte aligned.
    private let undoBlockSize = 64
    private struct UndoLevel {
        var blocks: [MTLBuffer?]
        var saved: [Int] = []
        var bytes = 0
    }
    private var undoStack: [UndoLevel] = []
    /// What Undo took back, newest last: the same blocks as they were just
    /// before it (Redo restores them). Anything new that opens an undo
    /// level clears it, here and in the document.
    private var redoStack: [UndoLevel] = []
    private let maxUndo = StrokeDocument.undoLevels
    // Undo levels together stay under this (a block is 200 KB, so a stroke
    // across a whole 2048 x 1536 canvas holds about 150 MB); the oldest
    // levels go first, never the newest.
    private let undoBudget: Int = {
        let tenth = Int(min(ProcessInfo.processInfo.physicalMemory / 10, UInt64(Int.max)))
        return min(max(tenth, 128 << 20), 768 << 20)
    }()
    // Block buffers from discarded levels, reused instead of reallocated
    // (allocation on first write would otherwise stall the stroke).
    private var spareBlocks: [MTLBuffer] = []
    private let maxSpareBlocks = 512

    private func recycle(_ level: UndoLevel) {
        for block in level.saved where spareBlocks.count < maxSpareBlocks {
            if let b = level.blocks[block] { spareBlocks.append(b) }
        }
    }

    // MARK: - Setup

    init?(device: MTLDevice, commandQueue: MTLCommandQueue? = nil, library: MTLLibrary? = nil) {
        guard let q = commandQueue ?? device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = q
        super.init()
        do {
            try buildPipelines(library ?? device.makeDefaultLibrary())
        } catch {
            setupError = "Metal pipeline setup failed: \(error)"
            print(setupError!)
        }
        if device.readWriteTextureSupport != .tier2 {
            setupError = "This GPU lacks tier 2 read-write textures."
        }
    }

    private func buildPipelines(_ library: MTLLibrary?) throws {
        guard let lib = library else {
            throw NSError(domain: "Splat", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "default.metallib not found"])
        }
        let names = ["k_paperInit", "k_canvasClear", "k_coarsePaper", "k_coarseClear", "k_pencil", "k_inkDeposit",
                     "k_inkFine", "k_inkCopy", "k_inkCoarse", "k_coarseCopy", "k_oilBrushLoad",
                     "k_oilBrush", "k_oilCanvas", "k_solvent", "k_dryAll", "k_composite", "k_shiftLayer",
                     "k_liftPiece", "k_pieceFromImage", "k_placePiece", "k_tear", "k_pieceRaster", "k_stamp"]
        for n in names {
            guard let f = lib.makeFunction(name: n) else {
                throw NSError(domain: "Splat", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "missing kernel \(n)"])
            }
            let p = try device.makeComputePipelineState(function: f)
            if p.maxTotalThreadsPerThreadgroup < 256 {
                print("warning: \(n) allows only \(p.maxTotalThreadsPerThreadgroup) threads per threadgroup")
            }
            kernels[n] = p
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "v_display")
        d.fragmentFunction = lib.makeFunction(name: "f_display")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        displayPipeline = try device.makeRenderPipelineState(descriptor: d)
    }

    /// Creates the canvas the first time the view knows its screen.
    private func ensureCanvas(for view: MTKView) -> Bool {
        if canvasWidth > 0 { return true }
        var w = Int(view.drawableSize.width)
        var h = Int(view.drawableSize.height)
        #if canImport(UIKit)
        if let screen = view.window?.windowScene?.screen {
            w = Int(screen.nativeBounds.width)
            h = Int(screen.nativeBounds.height)
        }
        #endif
        guard w > 0, h > 0 else { return false }
        // Documents default to a landscape canvas the size of the display.
        baseSize = SIMD2<Float>(Float(max(w, h)), Float(min(w, h)))
        if document.size.x <= 0 { document.size = baseSize }
        let size = document.canvasSize
        allocateCanvas(width: size.width, height: size.height)
        return true
    }

    private func makeTexture(_ format: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else {
            fatalError("Could not allocate a \(w)x\(h) \(format) texture")
        }
        return t
    }

    private func allocateCanvas(width w: Int, height h: Int) {
        canvasWidth = w
        canvasHeight = h
        // Release the previous canvas first (frames in flight keep their own references).
        paper = nil; base = nil; surf = nil; oil = nil; ink = nil; inkNext = nil
        stain = nil; lead = nil; soluble = nil; display = nil; exportImage = nil; exportList = nil
        fineListBuffers = []; coarseListBuffers = []; tileDtBuffers = []; tileDtWritten = []
        compositeListBuffers = []; wetFlagBuffers = []; coarseFlagBuffers = []
        paper = makeTexture(.rgba16Float, w, h)
        base = makeTexture(.rgba16Float, w, h)
        surf = makeTexture(.rgba16Float, w, h)
        oil = makeTexture(.rgba16Float, w, h)
        // Half floats for ink: every write uses unbiased (dithered) rounding.
        ink = makeTexture(.rgba16Float, w, h)
        inkNext = makeTexture(.rgba16Float, w, h)
        stain = makeTexture(.rgba16Float, w, h)
        lead = makeTexture(.rgba16Float, w, h)
        soluble = makeTexture(.r16Float, w, h)
        display = makeTexture(.rgba8Unorm, w, h)
        let br = Int(SPLAT_BRUSH_RES)
        brushA = makeTexture(.rgba32Float, br, br)
        brushB = makeTexture(.rgba32Float, br, br)
        brushInkA = makeTexture(.rgba16Float, br, br)
        brushInkB = makeTexture(.rgba16Float, br, br)
        brushLeadA = makeTexture(.rgba16Float, br, br)
        brushLeadB = makeTexture(.rgba16Float, br, br)
        let cs = Int(SPLAT_INK_COARSE)
        coarseW = (w + cs - 1) / cs
        coarseH = (h + cs - 1) / cs
        cWater = makeTexture(.rgba16Float, coarseW, coarseH)
        cPaper = makeTexture(.rgba16Float, coarseW, coarseH)
        cField = makeTexture(.rgba16Float, coarseW, coarseH)
        cFieldNext = makeTexture(.rgba16Float, coarseW, coarseH)

        grid = CanvasTiles(width: w, height: h, side: Int(SPLAT_TILE_SIZE))
        let n = grid.count
        inkTiles = InkScheduler(grid: grid, slots: Self.frameSlots)
        oilTiles = TileSet(capacity: n)
        inkStrokeOrigin = TileSet(capacity: n)
        solubleTiles = TileSet(capacity: n)
        composed = TileSet(capacity: n)
        fastCompositeLater = TileSet(capacity: n)
        blockGrid = CanvasTiles(width: w, height: h, side: undoBlockSize)
        pendingBlocks = TileSet(capacity: blockGrid.count)
        contentBlocks = TileSet(capacity: blockGrid.count)
        movePaper = nil; moveMarks = nil; moveShift = nil
        dirty = TileSet(capacity: n)
        dabBins = DabBins(capacity: n)
        for _ in 0..<Self.frameSlots {
            fineListBuffers.append(device.makeBuffer(length: n * 4, options: .storageModeShared)!)
            coarseListBuffers.append(device.makeBuffer(length: n * 4, options: .storageModeShared)!)
            let dt = device.makeBuffer(length: n * 4, options: .storageModeShared)!
            memset(dt.contents(), 0, n * 4)
            tileDtBuffers.append(dt)
            tileDtWritten.append([])
            compositeListBuffers.append(device.makeBuffer(length: n * 8, options: .storageModeShared)!)
            wetFlagBuffers.append(device.makeBuffer(length: n, options: .storageModeShared)!)
            coarseFlagBuffers.append(device.makeBuffer(length: n, options: .storageModeShared)!)
        }
    }

    // MARK: - UI commands

    private func enqueue(_ command: Edit) {
        if strokes.isActive { endStroke(nil) }
        edits.append(command)
    }

    /// Document time (seconds) of a renderer timestamp.
    private func documentTime(_ t: Double) -> Double { t - documentEpoch }

    /// Changes the paper under the existing work.
    func setSurface(_ s: SurfaceKind) {
        guard replay == nil else { return }
        if strokes.isActive { strokeEnded(nil) }
        document.recordSurface(s.rawValue, time: documentTime(CACurrentMediaTime()))
        // A slider's changes faster than the frames: only the newest paper is made.
        if case .surface = edits.last { edits.removeLast() }
        enqueue(.surface(s))
    }

    /// Lays the canvas over a picture (`rgba`: straight alpha, sRGB, rows
    /// top to bottom, `width` x `height`, stretched over the canvas), or
    /// back on its paper with nil.
    func setBackdrop(_ rgba: [UInt8]?, width: Int, height: Int) {
        guard let rgba = rgba, width > 0, height > 0, rgba.count >= width * height * 4 else {
            backdrop = nil
            needsFullComposite = true
            needsPresent = true
            return
        }
        backdrop = rgba.withUnsafeBytes { b in
            uploadedTexture(.rgba8Unorm, width, height, bytes: b.baseAddress!, bytesPerRow: width * 4)
        }
        needsFullComposite = true
        needsPresent = true
    }

    /// Shows the canvas as one layer of a layered scrap, between `under`
    /// and `over` (the other layers flattened: sRGB, premultiplied alpha,
    /// rows top to bottom, `width` x `height`, which must be the canvas's
    /// size; until it is, the canvas shows alone), at `opacity`. Nil
    /// pictures: the canvas is a drawing on its own again.
    func setLayers(under: [UInt8]?, over: [UInt8]?, width: Int, height: Int, opacity: Float = 1) {
        guard let under = under, let over = over, width > 0, height > 0,
              under.count >= width * height * 4, over.count >= width * height * 4 else {
            if layersUnder != nil {
                layersUnder = nil
                layersOver = nil
                needsFullComposite = true
                needsPresent = true
            }
            return
        }
        layersUnder = under.withUnsafeBytes { b in
            uploadedTexture(.rgba8Unorm, width, height, bytes: b.baseAddress!, bytesPerRow: width * 4)
        }
        layersOver = over.withUnsafeBytes { b in
            uploadedTexture(.rgba8Unorm, width, height, bytes: b.baseAddress!, bytesPerRow: width * 4)
        }
        layerOpacity = min(max(opacity, 0), 1)
        needsFullComposite = true
        needsPresent = true
    }

    /// The layered scrap's other layers, when they fit the canvas.
    private var shownLayers: (under: MTLTexture, over: MTLTexture)? {
        guard let u = layersUnder, let o = layersOver, canvasWidth > 0,
              u.width == canvasWidth, u.height == canvasHeight, o.width == canvasWidth, o.height == canvasHeight else {
            return nil
        }
        return (u, o)
    }

    /// k_composite's layer textures: the other layers, or a stand-in it
    /// never reads (its flags say whether it does).
    private func bindLayers(_ enc: MTLComputeCommandEncoder, _ layers: (under: MTLTexture, over: MTLTexture)?) {
        enc.setTexture(layers?.under ?? untorn, index: Int(TEX_LAYERS_UNDER))
        enc.setTexture(layers?.over ?? untorn, index: Int(TEX_LAYERS_OVER))
    }

    func clear() {
        guard replay == nil else { return }
        if strokes.isActive { strokeEnded(nil) }
        cancelPiece()
        dropGuide()
        document.clear()
        documentEpoch = CACurrentMediaTime()
        enqueue(.clear)
    }

    /// Renders the canvas once the edits before this call have run. JPEG
    /// includes the paper; `transparent` gives a PNG of the marks alone.
    /// `completion` runs on the main queue.
    func export(transparent: Bool, completion: @escaping (Data?) -> Void) {
        enqueue(.export(transparent: transparent, completion: completion))
    }

    /// A small picture of the canvas as it is shown, at most `maxSide`
    /// pixels on its long edge: BGRA bytes (sRGB, opaque), its width and
    /// height. A stroke in progress carries on. `completion` runs on the
    /// main queue.
    func thumbnail(maxSide: Int, completion: @escaping (Data?, Int, Int) -> Void) {
        edits.append(.thumbnail(maxSide: maxSide, completion: completion))
    }

    /// A piece of the current paper alone (no marks), as it shows on the
    /// canvas: `width` x `height` canvas pixels from its top left corner,
    /// less where the canvas is smaller. `completion` runs on the main
    /// queue (nil before there is a canvas).
    func paperSwatch(width: Int, height: Int, completion: @escaping (CGImage?) -> Void) {
        edits.append(.paperSwatch(width: width, height: height, completion: completion))
        needsPresent = true
    }

    /// How long a typical ink stroke stays wet, in seconds (nil: the
    /// paper's natural drying). Applies from now on, and in replays.
    func setDryTime(_ seconds: Float?) {
        guard replay == nil else { return }
        if strokes.isActive { strokeEnded(nil) }
        document.recordDryTime(seconds, time: documentTime(CACurrentMediaTime()))
        enqueue(.dryTime(seconds))
    }

    func dryAll() {
        guard replay == nil, piece == nil else { return }
        if strokes.isActive { strokeEnded(nil) }
        document.recordDry(time: documentTime(CACurrentMediaTime()))
        enqueue(.dry)
    }

    // MARK: - Eyedropper

    /// The colour shown at a view point, as sRGB 0...1, averaged over a
    /// small disc about a view point across; nil off the canvas. Read from
    /// the picture as last shown. `completion` runs on the main queue.
    func pickColor(atViewPoint p: CGPoint, scale: CGFloat, completion: @escaping (SIMD3<Float>?) -> Void) {
        let c = canvasPoint(fromViewPoint: p, scale: scale)
        guard canvasWidth > 0, c.x >= 0, c.y >= 0, c.x < Float(canvasWidth), c.y < Float(canvasHeight) else {
            completion(nil)
            return
        }
        let m = displayMapping()
        let r = min(max(Int((Float(scale) / max(m.scale, 1e-3)).rounded()), 1), 24)
        edits.append(.pick(center: SIMD2<Int>(Int(c.x), Int(c.y)), radius: r, completion: completion))
    }

    /// The eyedropper's magnifier: the canvas as shown around view point
    /// `p`, `zoom` times larger, as a picture `diameter` view points across
    /// (canvas pixels, at most 160 of them across; grey past the canvas).
    func magnified(atViewPoint p: CGPoint, scale: CGFloat, diameter: CGFloat, zoom: CGFloat,
                   completion: @escaping (CGImage?) -> Void) {
        let c = canvasPoint(fromViewPoint: p, scale: scale)
        guard canvasWidth > 0, c.x.isFinite, c.y.isFinite else {
            completion(nil)
            return
        }
        let m = displayMapping()
        let across = Float(diameter * scale / max(zoom, 1)) / max(m.scale, 1e-3)
        let side = min(max(Int(across.rounded()), 6), 160)
        let origin = SIMD2<Int>(Int((c.x - Float(side) / 2).rounded(.down)), Int((c.y - Float(side) / 2).rounded(.down)))
        edits.append(.region(origin: origin, side: side, completion: completion))
        needsPresent = true
    }

    private func encodeRegion(_ cb: MTLCommandBuffer, origin: SIMD2<Int>, side: Int,
                              completion: @escaping (CGImage?) -> Void) {
        let x0 = max(origin.x, 0), y0 = max(origin.y, 0)
        let x1 = min(origin.x + side, canvasWidth), y1 = min(origin.y + side, canvasHeight)
        let rowBytes = 1024   // 160 pixels at most
        guard side > 0, side * 4 <= rowBytes, let image = display else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        let w = x1 - x0, h = y1 - y0
        var pixels: MTLBuffer?
        if w > 0, h > 0, let buffer = device.makeBuffer(length: rowBytes * h, options: .storageModeShared),
           let blit = cb.makeBlitCommandEncoder() {
            blit.copy(from: image, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: x0, y: y0, z: 0),
                      sourceSize: MTLSize(width: w, height: h, depth: 1), to: buffer, destinationOffset: 0,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * h)
            blit.endEncoding()
            pixels = buffer
        }
        cb.addCompletedHandler { _ in
            // The gutter's grey past the canvas; the canvas opaque.
            var out = [UInt8](repeating: 0, count: side * side * 4)
            for i in stride(from: 0, to: out.count, by: 4) {
                out[i] = 43; out[i + 1] = 43; out[i + 2] = 46; out[i + 3] = 255
            }
            if let px = pixels?.contents().assumingMemoryBound(to: UInt8.self) {
                for j in 0..<h {
                    for i in 0..<w {
                        let o = j * rowBytes + i * 4
                        let d = ((y0 - origin.y + j) * side + (x0 - origin.x + i)) * 4
                        out[d] = px[o]; out[d + 1] = px[o + 1]; out[d + 2] = px[o + 2]; out[d + 3] = 255
                    }
                }
            }
            var picture: CGImage?
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let provider = CGDataProvider(data: Data(out) as CFData) {
                picture = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            }
            DispatchQueue.main.async { completion(picture) }
        }
    }

    /// The eyedropper on the mixing tray: the paint under `p`, or nil where
    /// there is too little of it to tell (the bare tray).
    func pickPaint(atViewPoint p: CGPoint, scale: CGFloat, completion: @escaping (SIMD3<Float>?) -> Void) {
        let c = canvasPoint(fromViewPoint: p, scale: scale)
        guard canvasWidth > 0, c.x >= 0, c.y >= 0, c.x < Float(canvasWidth), c.y < Float(canvasHeight) else {
            completion(nil)
            return
        }
        let r = min(max(Int(Float(scale) * 3), 2), 24)
        edits.append(.pickPaint(center: SIMD2<Int>(Int(c.x), Int(c.y)), radius: r) { colour, amount in
            completion(amount >= 0.25 ? colour : nil)
        })
        needsPresent = true
    }

    // MARK: - Move tool

    /// True while the move tool drags the marks.
    var isMoving: Bool { moveShift != nil }

    /// A drag with the move tool starts: the marks slide over the paper in
    /// the view until it ends.
    func beginMove() {
        guard replay == nil, canvasWidth > 0, moveShift == nil, piece == nil else { return }
        if strokes.isActive { strokeEnded(nil) }
        moveShift = SIMD2<Float>(0, 0)
        edits.append(.moveBegin)
    }

    /// The drag so far, in view points.
    func updateMove(viewTranslation t: CGPoint, scale: CGFloat) {
        guard moveShift != nil else { return }
        moveShift = moveDelta(t, scale: scale)
        needsPresent = true
    }

    /// The drag ends: everything wet dries (as Dry) and the marks move by
    /// whole canvas pixels. What goes past the edge is cut off; Undo
    /// brings it back.
    func endMove(viewTranslation t: CGPoint, scale: CGFloat) {
        guard moveShift != nil else { return }
        let d = moveDelta(t, scale: scale)
        guard d.x != 0 || d.y != 0 else { cancelMove(); return }
        moveShift = d
        document.recordMove(d / document.scale, time: documentTime(CACurrentMediaTime()))
        enqueue(.move(SIMD2<Int>(Int(d.x), Int(d.y))))
    }

    func cancelMove() {
        guard moveShift != nil else { return }
        edits.append(.moveCancel)
    }

    private func moveDelta(_ t: CGPoint, scale: CGFloat) -> SIMD2<Float> {
        let m = displayMapping()
        let d = canvasDirection(fromViewVector: SIMD2<Float>(Float(t.x), Float(t.y)) * Float(scale))
        return (d / max(m.scale, 1e-3)).rounded(.toNearestOrAwayFromZero)
    }

    private func endMovePreview() {
        moveShift = nil
        movePaper = nil
        moveMarks = nil
        needsPresent = true
    }

    // MARK: - Pieces (the scissors, pasted images)

    /// Where a floating piece sits: its centre in canvas pixels, canvas
    /// pixels per piece pixel, and its turn in radians (clockwise on screen).
    struct PiecePose: Equatable {
        var center: SIMD2<Float>
        var scale: Float
        var rotation: Float
    }

    /// Marks cut out with the scissors, or a pasted image, floating over
    /// the canvas while they are moved, turned and scaled. The canvas does
    /// not change until the piece is placed (a lift has already taken its
    /// marks off the canvas; Cancel puts them back).
    final class Piece {
        enum Source {
            case lift(outline: [SIMD2<Float>])   // canvas pixels
            case image(PlacedImage)
        }
        let source: Source
        let base: MTLTexture
        let surf: MTLTexture?, stain: MTLTexture?, lead: MTLTexture?   // nil for an image
        /// Wet paint lifted with the marks, still workable (nil for an image).
        let oil: MTLTexture?
        let mask: MTLTexture?                  // a lift's outline, antialiased
        let size: SIMD2<Float>                 // piece pixels
        let origin: SIMD2<Int>                 // a lift: canvas pixel of piece pixel (0, 0)
        let start: PiecePose
        var pose: PiecePose
        /// Shown and movable (a lift: once it turned out to hold marks).
        var ready = false
        // Set on the render side when the piece is lifted.
        var soluble = false
        /// It may carry wet paint (tiles under it were wet when it was lifted).
        var oily = false
        /// Wet paint stays wet when it is lifted and placed (only the ink
        /// dries). False when redrawing what older versions recorded, which
        /// dried everything first.
        var keepsPaintWet = true
        var evictedUndo = false
        var unsaved = false
        /// Copy was pressed: the lifted marks are back where they were and
        /// this is a copy of them.
        var copied = false
        /// What tearing has left of the piece (r8, per piece pixel; 1: all
        /// of it, torn by k_tear); nil until it is first torn. Only where
        /// the piece is placed: Copy's original and Cancel put the marks
        /// back whole.
        var tear: MTLTexture?
        /// The pulls of the tear tool so far, in tear units: piece pixel q
        /// is at tear point (q + origin) / tearUnit (a lift: the outline's
        /// reference pixels; an image: its pixels).
        var tears: [TearStroke] = []
        var tearUnit: Float = 1
        var tearOrigin: SIMD2<Float> { SIMD2<Float>(Float(origin.x), Float(origin.y)) }

        var isImage: Bool { if case .image = source { return true } else { return false } }
        /// Held as the guide, or taken from it to be moved (Edit Guide).
        var isGuide = false
        /// A guide made from cut marks: a picture of marks still on the
        /// page, so releasing it only takes it away.
        var guideOfMarks = false
        /// Its colour change and repeats (the transform tools): shown while
        /// it floats and applied where it is placed.
        var style = PieceStyle()
        /// Cropped by the frame's side handles: the piece pixels kept (x0,
        /// y0, x1, y1, whole pixels), nil for all of it. Where it is placed
        /// the rest is not: cut marks outside it stay where they were, an
        /// image's edges are dropped. Built into `tear`.
        var crop: SIMD4<Float>?
        /// The box the cropped piece is recorded as (an image: the crop; a
        /// lift: the box round its outline cut by the crop, a pixel more
        /// each way, as makeLiftPiece makes it); nil uncropped. The frame,
        /// and the copies' spacing, follow it.
        var cropBox: SIMD4<Float>?
        /// The frame where a side handle drew it out past the piece (piece
        /// pixels; empty there), nil when it reaches no further than the
        /// piece. The copies' spacing follows it; what is recorded is the
        /// piece within it (see recordedGrid).
        var frame: SIMD4<Float>?
        /// What is kept of the piece: its crop box, or all of it.
        var contentBox: SIMD4<Float> { cropBox ?? SIMD4<Float>(0, 0, size.x, size.y) }
        var box: SIMD4<Float> { frame ?? contentBox }
        /// The frame's width and height (piece pixels): the copies' tile.
        var tileSize: SIMD2<Float> { SIMD2<Float>(box.z - box.x, box.w - box.y) }
        /// The frame's middle from the piece's (piece pixels, on its axes).
        var boxShift: SIMD2<Float> { SIMD2<Float>((box.x + box.z) * 0.5, (box.y + box.w) * 0.5) - size * 0.5 }
        /// The kept part's middle from the piece's (piece pixels, on its axes).
        var contentShift: SIMD2<Float> {
            let b = contentBox
            return SIMD2<Float>((b.x + b.z) * 0.5, (b.y + b.w) * 0.5) - size * 0.5
        }
        /// Its repeats as recorded: the piece is recorded as the kept part,
        /// so a grid spaced by a frame drawn out past it is rescaled to
        /// put every copy where it shows.
        var recordedStyle: PieceStyle {
            guard frame != nil, var g = style.grid else { return style }
            let b = contentBox
            g = g.rescaled(from: tileSize, to: SIMD2<Float>(b.z - b.x, b.w - b.y))
            var out = style
            out.grid = g
            return out
        }
        /// The grid its copies' offsets were last worked out for, and them.
        private var warpGrid: PieceGrid?
        private var warpSize: SIMD2<Float>?
        private var warpOffsets: [SIMD2<Float>]?

        /// Each copy's offset off its grid (piece pixels, row by row), nil
        /// when none is off it. Worked out again only when the grid (or
        /// the crop) changes.
        func copyWarp() -> [SIMD2<Float>]? {
            guard let g = style.grid, g.count > 1 else { return nil }
            if warpGrid != g || warpSize != tileSize {
                warpGrid = g
                warpSize = tileSize
                warpOffsets = g.warpOffsets(size: tileSize)
            }
            return warpOffsets
        }

        /// Where each copy lies (piece pixels from the piece, on its axes),
        /// row by row; just the piece when it has no copies.
        func copyPositions() -> [(column: Int, row: Int, at: SIMD2<Float>)] {
            guard let g = style.grid, g.count > 1 else { return [(0, 0, .zero)] }
            let warp = copyWarp()
            var out: [(column: Int, row: Int, at: SIMD2<Float>)] = []
            var k = 0
            for j in g.rows {
                for i in g.columns {
                    out.append((i, j, g.latticePosition(column: i, row: j, size: tileSize) + (warp?[k] ?? .zero)))
                    k += 1
                }
            }
            return out
        }
        /// What Undo goes back to while it floats, oldest first.
        var history: [PieceState] = []
        /// States Undo went back from, newest last, with the pulls torn
        /// then (Redo goes forward to them); a new change clears them.
        var future: [(state: PieceState, tears: [TearStroke])] = []

        init(source: Source, base: MTLTexture, surf: MTLTexture?, stain: MTLTexture?, lead: MTLTexture?,
             oil: MTLTexture?, mask: MTLTexture?, size: SIMD2<Float>, origin: SIMD2<Int>, pose: PiecePose) {
            self.source = source
            self.base = base
            self.surf = surf
            self.stain = stain
            self.lead = lead
            self.oil = oil
            self.mask = mask
            self.size = size
            self.origin = origin
            self.start = pose
            self.pose = pose
        }
    }

    /// A floating piece as Undo restores it: where it sat, how many of its
    /// tears it had, and its colour and repeats.
    struct PieceState: Equatable {
        var pose: PiecePose
        var tears: Int
        var style: PieceStyle
        var crop: SIMD4<Float>?
        var cropBox: SIMD4<Float>?
        var frame: SIMD4<Float>?
    }

    private var piece: Piece?
    // A 1 x 1 piece pixel of nothing: stands in for an image's missing layers.
    private var emptyPiece: MTLTexture?

    /// A piece floats over the canvas, waiting to be placed.
    var isPlacing: Bool { piece != nil }
    /// The floating piece was placed or dropped, by the UI or because the
    /// canvas changed under it (another document, Clear). Main thread.
    var onPieceDone: (() -> Void)?
    /// The floating piece is ready to be moved (a lift found marks).
    var pieceIsReady: Bool { piece?.ready ?? false }
    /// The floating piece is cut out (not a pasted image), so it can be
    /// copied or removed.
    var pieceIsCut: Bool { piece.map { !$0.isImage } ?? false }
    /// Copy was used on the floating piece.
    var pieceIsCopied: Bool { piece?.copied ?? false }
    /// The floating piece is the guide, taken up to be moved (Edit Guide).
    var pieceIsGuide: Bool { piece?.isGuide ?? false }

    // MARK: Guides

    /// A pasted image or cut marks held over the canvas to work from: shown
    /// (tinted, at an opacity) but not part of the drawing, which goes on
    /// under it as usual, until it is released (placed on the page as an
    /// image) or, taken up again with Edit Guide, cancelled. Cut marks
    /// become a picture of themselves for it, and the marks stay where
    /// they were. One at a time. Not saved with the drawing.
    private var guide: Piece? {
        didSet { needsPresent = true; onGuideChanged?() }
    }
    var hasGuide: Bool { guide != nil }
    /// A guide was made, taken up or released (main thread).
    var onGuideChanged: (() -> Void)?
    /// The guide's tint (sRGB 0...1; nil: its own colours).
    var guideTint: SIMD3<Float>? = Renderer.defaultGuideTint { didSet { needsPresent = true } }
    /// How strongly the guide shows (0...1).
    var guideOpacity: Float = Renderer.defaultGuideOpacity { didSet { needsPresent = true } }
    /// A new guide starts light blue (the hue strip's sky blue) at 25%.
    static let defaultGuideTint = SIMD3<Float>(0, 0.64, 1)
    static let defaultGuideOpacity: Float = 0.25

    /// The guide's corners in view points, clockwise from its top left.
    func guideCorners(scale: CGFloat) -> [CGPoint]? {
        guard let g = guide else { return nil }
        return Renderer.corners(of: g, framed: true).map { viewPoint(fromCanvasPoint: $0, scale: scale) }
    }

    /// Create Guide: the floating piece becomes the guide (a guide already
    /// there is released first). A pasted image is the guide as it is; cut
    /// marks go back where they were and a picture of them, as they float
    /// (torn, turned, scaled), becomes the guide. `completion` (main queue)
    /// says whether it was made; the piece is gone then either way but on
    /// failure.
    func makeGuide(completion: @escaping (Bool) -> Void) {
        guard let p = piece, p.ready else { completion(false); return }
        tearEnded()
        tearing = nil
        if !p.isGuide {
            // A new guide (not one taken up with Edit Guide): the defaults.
            guideTint = Renderer.defaultGuideTint
            guideOpacity = Renderer.defaultGuideOpacity
        }
        if p.isImage {
            releaseGuide()
            // A guide shows the image as it is: no colour change or repeats.
            p.style = PieceStyle()
            p.history = []
            p.isGuide = true
            piece = nil
            guide = p
            completion(true)
            return
        }
        edits.append(.pieceRaster(p, completion: { [weak self, weak p] picture in
            guard let self = self, let p = p, self.piece === p, let cg = picture,
                  let placed = Renderer.placedImage(cg, maxSide: max(cg.width, cg.height)),
                  let made = self.makeImagePiece(placed) else {
                completion(false)
                return
            }
            let g = made.piece
            g.pose = p.pose
            g.ready = true
            g.isGuide = true
            g.guideOfMarks = true
            self.edits.append(.pieceImage(g, image: made.texture))
            // The marks go back as they were (a copy's original is back already).
            self.piece = nil
            self.edits.append(.pieceAbort(p))
            self.releaseGuide()
            self.guide = g
            completion(true)
        }))
        needsPresent = true
    }

    /// Edit Guide: the guide floats again as a piece, to be moved, turned,
    /// scaled or torn; Create Guide holds it again, Place releases it and
    /// Cancel drops it. False when something else is under way.
    @discardableResult
    func editGuide() -> Bool {
        guard let g = guide, piece == nil, replay == nil, moveShift == nil else { return false }
        if strokes.isActive { strokeEnded(nil) }
        guide = nil
        piece = g
        return true
    }

    /// Release Guide: a guide made from cut marks goes (the marks are
    /// still on the page under it); a pasted image's guide is placed on the
    /// page where it is, as an image (one step Undo takes back). Either
    /// way it is a guide no more.
    func releaseGuide() {
        guard let g = guide else { return }
        if strokes.isActive { strokeEnded(nil) }
        guide = nil
        guard !g.guideOfMarks, case .image(let image) = g.source else { return }
        let k = document.scale
        document.recordImage(image, at: Placement(center: g.pose.center / k, scale: g.pose.scale / k,
                                                  rotation: g.pose.rotation, style: g.style),
                             tears: g.tears, time: documentTime(CACurrentMediaTime()))
        edits.append(.place(g, at: g.pose, torn: true))
        needsPresent = true
    }

    /// Release Guide for the guide taken up to be moved: as releaseGuide.
    func releaseFloatingGuide() {
        guard let p = piece, p.isGuide else { return }
        if p.guideOfMarks { cancelPiece() } else { commitPiece() }
    }

    /// Drops the guide unplaced.
    func dropGuide() {
        guide = nil
    }

    private func encodePieceRaster(_ cb: MTLCommandBuffer, piece p: Piece, completion: @escaping (CGImage?) -> Void) {
        let w = Int(p.size.x), h = Int(p.size.y)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: max(w, 1), height: max(h, 1),
                                                         mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        #if os(macOS)
        d.storageMode = .managed
        #else
        d.storageMode = .shared
        #endif
        guard w > 0, h > 0, !p.isImage, let target = device.makeTexture(descriptor: d),
              let enc = cb.makeComputeCommandEncoder() else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        bindPiece(enc, p, styled: true)
        enc.setTexture(p.tear ?? untorn, index: Int(TEX_PIECE_TEAR))
        enc.setTexture(target, index: Int(TEX_PIECE_IMAGE))
        dispatchRect(enc, "k_pieceRaster", width: w, height: h)
        enc.endEncoding()
        #if os(macOS)
        if let blit = cb.makeBlitCommandEncoder() {
            blit.synchronize(resource: target)
            blit.endEncoding()
        }
        #endif
        cb.addCompletedHandler { _ in
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            bytes.withUnsafeMutableBytes { b in
                target.getBytes(b.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            var picture: CGImage?
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let provider = CGDataProvider(data: Data(bytes) as CFData) {
                picture = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            }
            DispatchQueue.main.async { completion(picture) }
        }
    }

    /// Cuts out the marks inside a closed outline drawn on the view (view
    /// points) and floats them. Everything wet dries first. `completion`
    /// runs on the main queue: false if the outline held no marks (the
    /// canvas is left as it was, wet paint and all).
    func beginLift(viewOutline: [CGPoint], scale: CGFloat, completion: @escaping (Bool) -> Void) {
        guard replay == nil, canvasWidth > 0, piece == nil, moveShift == nil, viewOutline.count >= 3 else {
            completion(false)
            return
        }
        if strokes.isActive { strokeEnded(nil) }
        let outline = viewOutline.map { canvasPoint(fromViewPoint: $0, scale: scale) }
        guard let p = makeLiftPiece(outline: outline) else { completion(false); return }
        p.tearUnit = document.scale
        piece = p
        edits.append(.lift(p, completion: { [weak self, weak p] found in
            guard let self = self, let p = p, self.piece === p else { completion(false); return }
            if found {
                p.ready = true
            } else {
                self.piece = nil
                self.edits.append(.pieceAbort(p))
            }
            self.needsPresent = true
            completion(found)
        }))
    }

    /// Floats a pasted or dropped image over the view, fitted inside it:
    /// centred on `viewPoint` (view points) when given, else on the middle
    /// of what shows of the canvas. False if it cannot be used.
    @discardableResult
    func beginImage(_ image: CGImage, atViewPoint viewPoint: CGPoint? = nil, scale: CGFloat = 1) -> Bool {
        guard replay == nil, canvasWidth > 0, piece == nil, moveShift == nil else { return false }
        if strokes.isActive { strokeEnded(nil) }
        guard let placed = Renderer.placedImage(image, maxSide: min(4096, maxTextureSide,
                                                                    2 * max(canvasWidth, canvasHeight))),
              let made = makeImagePiece(placed) else { return false }
        let p = made.piece
        // The visible part of the canvas, in canvas pixels.
        let m = displayMapping()
        let area = fitArea()
        let lo = pointwiseMax((area.origin - m.offset) / m.scale, SIMD2<Float>(0, 0))
        let hi = pointwiseMin((area.origin + area.size - m.offset) / m.scale,
                          SIMD2<Float>(Float(canvasWidth), Float(canvasHeight)))
        let seen = pointwiseMax(hi - lo, SIMD2<Float>(1, 1))
        let fit = min(seen.x / p.size.x, seen.y / p.size.y) * 0.7
        let center = viewPoint.map { canvasPoint(fromViewPoint: $0, scale: scale) } ?? (lo + hi) * 0.5
        p.pose = PiecePose(center: center, scale: min(fit, 1), rotation: 0)
        p.pose = clampedPose(p.pose, for: p)
        p.ready = true
        piece = p
        edits.append(.pieceImage(p, image: made.texture))
        needsPresent = true
        return true
    }

    /// Where the floating piece sits (nil when none floats).
    var piecePose: PiecePose? { piece?.pose }

    /// Moves, turns or scales the floating piece. Its centre stays on the
    /// canvas, and it stays between a few pixels and a few canvases across.
    func setPiecePose(_ pose: PiecePose) {
        guard let p = piece, p.ready else { return }
        p.pose = clampedPose(pose, for: p)
        needsPresent = true
    }

    /// The floating piece's colour change and repeats (nil when none floats).
    var pieceStyle: PieceStyle? { piece?.style }

    /// The floating piece's width and height in canvas pixels, as it is
    /// scaled now (nil when none floats).
    var pieceSizeOnCanvas: SIMD2<Float>? {
        guard let p = piece, p.ready else { return nil }
        return p.size * p.pose.scale
    }

    /// Recolours or repeats the floating piece (see PieceStyle); shown at
    /// once, applied when it is placed. Not for the guide being moved.
    func setPieceStyle(_ style: PieceStyle) {
        guard let p = piece, p.ready, !p.isGuide else { return }
        var s = style
        s.hue = s.hue.isFinite ? min(max(s.hue, -0.5), 0.5) : 0
        s.tint = s.tint.clamped(lowerBound: SIMD4<Float>(repeating: 0), upperBound: SIMD4<Float>(repeating: 1))
        if !s.tint.x.isFinite || !s.tint.y.isFinite || !s.tint.z.isFinite || !s.tint.w.isFinite {
            s.tint = PieceStyle().tint
        }
        if var g = s.grid {
            g.gap = g.gap.clamped(lowerBound: SIMD2<Float>(repeating: PieceGrid.minGap),
                                  upperBound: SIMD2<Float>(4, 4))
            if !g.gap.x.isFinite || !g.gap.y.isFinite { g.gap = SIMD2<Float>(0.1, 0.1) }
            g.columns = min(g.columns.lowerBound, 0)...max(g.columns.upperBound, 0)
            g.rows = min(g.rows.lowerBound, 0)...max(g.rows.upperBound, 0)
            // The grid's lean and pins stay within a few pieces.
            let reach = SIMD2<Float>(repeating: 20)
            func kept(_ v: SIMD2<Float>) -> SIMD2<Float> {
                v.x.isFinite && v.y.isFinite ? v.clamped(lowerBound: -reach, upperBound: reach) : .zero
            }
            g.skewX = kept(g.skewX)
            g.skewY = kept(g.skewY)
            g.pins = g.pins.map { PieceGrid.Pin(column: $0.column, row: $0.row, offset: kept($0.offset)) }
            g.seed %= PieceGrid.seedLimit
            s.grid = g.count > 1 && g.count <= PieceGrid.maxCopies ? g : (g.count > 1 ? p.style.grid : nil)
        }
        p.style = s
        needsPresent = true
    }

    /// Remembers the floating piece as it is now, for Undo: called before
    /// each change to it (a drag, a pinch, a slider, Copy). One that turns
    /// out to change nothing is passed over when undoing.
    func notePieceEdit() {
        guard let p = piece, p.ready else { return }
        let now = state(of: p)
        if p.history.last != now { p.history.append(now) }
        if p.history.count > 200 { p.history.removeFirst() }
        p.future.removeAll()
    }

    private func state(of p: Piece) -> PieceState {
        PieceState(pose: p.pose, tears: p.tears.count, style: p.style, crop: p.crop, cropBox: p.cropBox,
                   frame: p.frame)
    }

    /// Undo while a piece floats: it goes back to how it was before its
    /// latest change (where it sat, a tear, its colour or repeats). False
    /// when there is nothing to take back.
    @discardableResult
    func undoPieceEdit() -> Bool {
        guard let p = piece, p.ready else { return false }
        tearEnded()
        let now = state(of: p)
        while let last = p.history.popLast() {
            if last == now { continue }
            p.future.append((now, p.tears))
            p.pose = last.pose
            p.style = last.style
            p.frame = last.frame
            if last.crop != p.crop {
                p.crop = last.crop
                p.cropBox = last.cropBox
                p.tears = Array(p.tears.prefix(max(last.tears, 0)))
                rebuildTear(p)
            } else if last.tears < p.tears.count {
                retear(p, keeping: last.tears)
            }
            needsPresent = true
            return true
        }
        return false
    }

    /// Redo while a piece floats: forward again to how it was before the
    /// latest Undo of its changes. False when there is nothing to redo.
    @discardableResult
    func redoPieceEdit() -> Bool {
        guard let p = piece, p.ready else { return false }
        tearEnded()
        let now = state(of: p)
        while let next = p.future.popLast() {
            if next.state == now { continue }
            if p.history.last != now { p.history.append(now) }
            p.pose = next.state.pose
            p.style = next.state.style
            let cropChanged = next.state.crop != p.crop
            p.crop = next.state.crop
            p.cropBox = next.state.cropBox
            p.frame = next.state.frame
            if next.state.tears > p.tears.count {
                applyTears(Array(next.tears.prefix(next.state.tears)), to: p)
            } else if next.state.tears < p.tears.count {
                retear(p, keeping: next.state.tears)
            } else if cropChanged {
                rebuildTear(p)
            }
            needsPresent = true
            return true
        }
        return false
    }

    /// Tears the piece again from whole along its first `n` pulls (Undo).
    private func retear(_ p: Piece, keeping n: Int) {
        let kept = Array(p.tears.prefix(max(n, 0)))
        if kept.isEmpty {
            p.tears = []
            p.tear = tearing != nil || p.crop != nil ? untornTexture(for: p) : nil
        } else {
            applyTears(kept, to: p)
        }
    }

    /// The tear texture made again for the crop and every pull so far.
    private func rebuildTear(_ p: Piece) {
        if p.tears.isEmpty && p.crop == nil {
            p.tear = tearing != nil ? untornTexture(for: p) : nil
        } else if p.tears.isEmpty {
            p.tear = untornTexture(for: p)
        } else {
            applyTears(p.tears, to: p)
        }
    }

    // MARK: Cropping

    /// The floating piece's crop (piece pixels: x0, y0, x1, y1), nil
    /// when it is whole.
    var pieceCrop: SIMD4<Float>? { piece?.crop }
    /// The floating piece's whole size (piece pixels).
    var pieceFullSize: SIMD2<Float>? { piece?.size }
    /// The frame's middle from the piece's (piece pixels, on its axes):
    /// what the frame turns and scales about.
    var pieceBoxShift: SIMD2<Float> { piece?.boxShift ?? .zero }
    /// The piece can be cropped (not the guide being moved).
    var pieceCanCrop: Bool { piece.map { $0.ready && !$0.isGuide } ?? false }

    /// The floating piece's frame (piece pixels: x0, y0, x1, y1): what the
    /// side handles move.
    var pieceFrame: SIMD4<Float>? { piece.map { $0.box } }

    /// Sets the floating piece's frame to `rect` (piece pixels, rounded to
    /// whole ones; nil: the whole piece). Inside the piece a side crops it;
    /// past it, the frame reaches into empty space (the copies spread with
    /// it). False when that would leave nothing (too small, or no part of
    /// a cut's outline).
    @discardableResult
    func setPieceCrop(_ rect: SIMD4<Float>?) -> Bool {
        guard let p = piece, p.ready, !p.isGuide else { return false }
        var crop: SIMD4<Float>?
        var box: SIMD4<Float>?
        var frame: SIMD4<Float>?
        if let r0 = rect {
            let raw = SIMD4<Float>(r0.x.rounded(), r0.y.rounded(), r0.z.rounded(), r0.w.rounded())
            guard raw.x.isFinite, raw.y.isFinite, raw.z.isFinite, raw.w.isFinite,
                  raw.z - raw.x >= 4, raw.w - raw.y >= 4 else { return false }
            // The piece's own pixels inside it.
            let r = SIMD4<Float>(max(raw.x, 0), max(raw.y, 0), min(raw.z, p.size.x), min(raw.w, p.size.y))
            guard r.z - r.x >= 4, r.w - r.y >= 4 else { return false }
            if r != SIMD4<Float>(0, 0, p.size.x, p.size.y) {
                crop = r
                switch p.source {
                case .image:
                    box = r
                case .lift(let outline):
                    guard let b = liftBox(p, outline: outline, crop: r) else { return false }
                    box = b
                }
            }
            // Each side drawn past the piece goes where it was drawn; the
            // others are the kept part's.
            let kept = box ?? SIMD4<Float>(0, 0, p.size.x, p.size.y)
            let f = SIMD4<Float>(raw.x < 0 ? raw.x : kept.x, raw.y < 0 ? raw.y : kept.y,
                                 raw.z > p.size.x ? raw.z : kept.z, raw.w > p.size.y ? raw.w : kept.w)
            if f != kept { frame = f }
        }
        guard crop != p.crop || frame != p.frame else { return true }
        let cropChanged = crop != p.crop
        p.crop = crop
        p.cropBox = box
        p.frame = frame
        if cropChanged { rebuildTear(p) }
        needsPresent = true
        return true
    }

    /// The crop on the canvas where the piece was lifted (canvas pixels).
    private static func canvasRect(_ p: Piece, _ crop: SIMD4<Float>) -> SIMD4<Float> {
        let o = p.tearOrigin
        return SIMD4<Float>(crop.x + o.x, crop.y + o.y, crop.z + o.x, crop.w + o.y)
    }

    /// Where the middle of what is kept of the piece (its crop box, not a
    /// frame drawn out past it) lands at `pose`: where it is recorded.
    private static func contentCenter(_ p: Piece, at pose: PiecePose) -> SIMD2<Float> {
        let b = p.contentShift
        let c = cos(pose.rotation) * pose.scale, s = sin(pose.rotation) * pose.scale
        return pose.center + SIMD2<Float>(c * b.x - s * b.y, s * b.x + c * b.y)
    }

    /// The box a lift cut by `crop` is recorded as, in its piece pixels:
    /// the cut outline's box, a pixel more each way, on the canvas (as
    /// makeLiftPiece makes a lift's piece).
    private func liftBox(_ p: Piece, outline: [SIMD2<Float>], crop: SIMD4<Float>) -> SIMD4<Float>? {
        let cut = Renderer.clip(outline, to: Renderer.canvasRect(p, crop))
        guard cut.count >= 3 else { return nil }
        let lo = cut.reduce(SIMD2<Float>(repeating: .infinity)) { pointwiseMin($0, $1) }
        let hi = cut.reduce(SIMD2<Float>(repeating: -.infinity)) { pointwiseMax($0, $1) }
        let x0 = max(Int(lo.x.rounded(.down)) - 1, 0), y0 = max(Int(lo.y.rounded(.down)) - 1, 0)
        let x1 = min(Int(hi.x.rounded(.up)) + 1, canvasWidth), y1 = min(Int(hi.y.rounded(.up)) + 1, canvasHeight)
        guard x1 - x0 >= 2, y1 - y0 >= 2 else { return nil }
        let o = p.origin
        let b = SIMD4<Float>(Float(max(x0 - o.x, 0)), Float(max(y0 - o.y, 0)),
                             min(Float(x1 - o.x), p.size.x), min(Float(y1 - o.y), p.size.y))
        return b.z - b.x >= 2 && b.w - b.y >= 2 ? b : nil
    }

    /// A polygon cut to a rectangle (x0, y0, x1, y1): Sutherland–Hodgman.
    static func clip(_ polygon: [SIMD2<Float>], to r: SIMD4<Float>) -> [SIMD2<Float>] {
        var out = polygon
        for (axis, bound, above) in [(0, r.x, true), (0, r.z, false), (1, r.y, true), (1, r.w, false)] {
            let input = out
            out = []
            guard var s = input.last else { break }
            func inside(_ q: SIMD2<Float>) -> Bool { above ? q[axis] >= bound : q[axis] <= bound }
            func crossing(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> SIMD2<Float> {
                let d = b[axis] - a[axis]
                let t = abs(d) > 1e-9 ? (bound - a[axis]) / d : 0
                return a + (b - a) * t
            }
            for e in input {
                if inside(e) {
                    if !inside(s) { out.append(crossing(s, e)) }
                    out.append(e)
                } else if inside(s) {
                    out.append(crossing(s, e))
                }
                s = e
            }
        }
        return out
    }

    /// The piece's pixels outside its crop: 1 outside, 0 inside (what a
    /// cropped cut leaves where it was).
    private func outsideCropTexture(for p: Piece) -> MTLTexture? {
        guard let crop = p.crop else { return nil }
        let w = Int(p.size.x), h = Int(p.size.y)
        guard w > 0, h > 0 else { return nil }
        var bytes = [UInt8](repeating: 255, count: w * h)
        let x0 = max(Int(crop.x), 0), y0 = max(Int(crop.y), 0), x1 = min(Int(crop.z), w), y1 = min(Int(crop.w), h)
        if x1 > x0 && y1 > y0 {
            for y in y0..<y1 { for x in x0..<x1 { bytes[y * w + x] = 0 } }
        }
        return bytes.withUnsafeBytes { b in uploadedTexture(.r8Unorm, w, h, bytes: b.baseAddress!, bytesPerRow: w) }
    }

    /// An image cut to `crop` (its pixels), and the tears moved with it.
    private static func croppedImage(_ image: PlacedImage, _ crop: SIMD4<Float>,
                                     tears: [TearStroke]) -> (PlacedImage, [TearStroke])? {
        guard let source = CGImageSourceCreateWithData(Data(image.data) as CFData, nil),
              let full = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        // In the image's own pixels, should it differ from its record.
        let kx = Float(full.width) / Float(max(image.width, 1)), ky = Float(full.height) / Float(max(image.height, 1))
        let rect = CGRect(x: CGFloat(crop.x * kx), y: CGFloat(crop.y * ky),
                          width: CGFloat((crop.z - crop.x) * kx), height: CGFloat((crop.w - crop.y) * ky)).integral
        guard let cut = full.cropping(to: rect),
              let placed = placedImage(cut, maxSide: max(Int(crop.z - crop.x), Int(crop.w - crop.y))) else { return nil }
        let moved = tears.map { t in
            TearStroke(points: t.points.map { SIMD3<Float>($0.x - crop.x, $0.y - crop.y, $0.z) }, scale: t.scale)
        }
        return (placed, moved)
    }

    /// The floating piece's corners in view points, clockwise from its top
    /// left (as it was before turning).
    func pieceCorners(scale: CGFloat) -> [CGPoint]? {
        guard let p = piece, p.ready else { return nil }
        return Renderer.corners(of: p, framed: true).map { viewPoint(fromCanvasPoint: $0, scale: scale) }
    }

    /// One of the floating piece's copies on screen (the piece is copy 0, 0).
    struct PieceCopyOnScreen {
        let column: Int
        let row: Int
        /// Its middle and its corners (clockwise from its top left), in
        /// view points.
        let centre: CGPoint
        let corners: [CGPoint]
    }

    /// The floating piece and each of its copies on screen, row by row.
    func pieceCopies(scale: CGFloat) -> [PieceCopyOnScreen] {
        guard let p = piece, p.ready else { return [] }
        let pose = p.pose
        let c = cos(pose.rotation) * pose.scale, s = sin(pose.rotation) * pose.scale
        func onCanvas(_ q: SIMD2<Float>) -> CGPoint {
            viewPoint(fromCanvasPoint: pose.center + SIMD2(c * q.x - s * q.y, s * q.x + c * q.y), scale: scale)
        }
        let h = p.tileSize * 0.5
        // A copy turned or sized at random keeps its place on the grid
        // here (the frame, outline and handles go by the grid's boxes).
        return p.copyPositions().map { k in
            let q = k.at + p.boxShift
            return PieceCopyOnScreen(column: k.column, row: k.row, centre: onCanvas(q),
                                     corners: [onCanvas(q + SIMD2(-h.x, -h.y)), onCanvas(q + SIMD2(h.x, -h.y)),
                                               onCanvas(q + SIMD2(h.x, h.y)), onCanvas(q + SIMD2(-h.x, h.y))])
        }
    }

    /// Copy (column, row)'s offset off the floating piece's grid, as a
    /// share of the piece's width and height (zero when none).
    func pieceCopyOffset(column: Int, row: Int) -> SIMD2<Float> {
        guard let p = piece, let g = p.style.grid, g.columns.contains(column), g.rows.contains(row),
              let w = p.copyWarp() else { return .zero }
        let k = (row - g.rows.lowerBound) * g.columns.count + (column - g.columns.lowerBound)
        guard k < w.count else { return .zero }
        return w[k] / pointwiseMax(p.tileSize, SIMD2<Float>(repeating: 1))
    }

    /// A move on screen (view points) as a move on the floating piece's
    /// axes, as a share of its width and height.
    func pieceShare(fromViewMove d: CGPoint, at p: CGPoint, scale: CGFloat) -> SIMD2<Float>? {
        guard let pc = piece, pc.ready else { return nil }
        let v = canvasPoint(fromViewPoint: CGPoint(x: p.x + d.x, y: p.y + d.y), scale: scale)
            - canvasPoint(fromViewPoint: p, scale: scale)
        let pose = pc.pose
        let k = 1 / max(pose.scale, 1e-4)
        let c = cos(pose.rotation), s = sin(pose.rotation)
        let local = SIMD2<Float>(c * v.x + s * v.y, -s * v.x + c * v.y) * k
        return local / pointwiseMax(pc.tileSize, SIMD2<Float>(repeating: 1))
    }

    /// A move on screen (view points) as a move on the floating piece's
    /// axes, in its pixels.
    func pieceLocal(fromViewMove d: CGPoint, at p: CGPoint, scale: CGFloat) -> SIMD2<Float>? {
        guard let pc = piece, pc.ready else { return nil }
        let v = canvasPoint(fromViewPoint: CGPoint(x: p.x + d.x, y: p.y + d.y), scale: scale)
            - canvasPoint(fromViewPoint: p, scale: scale)
        let pose = pc.pose
        let k = 1 / max(pose.scale, 1e-4)
        let c = cos(pose.rotation), s = sin(pose.rotation)
        return SIMD2<Float>(c * v.x + s * v.y, -s * v.x + c * v.y) * k
    }

    /// Places the floating piece where it sits, as one step Undo takes back.
    /// Cut marks that have not moved go back as they were (a copy on top
    /// of its original is dropped too).
    func commitPiece() {
        guard let p = piece else { return }
        guard p.ready else { cancelPiece(); return }
        tearEnded()
        if case .lift = p.source, p.pose == p.start, p.tears.isEmpty, p.style.isPlain { cancelPiece(); return }
        piece = nil
        tearing = nil
        let time = documentTime(CACurrentMediaTime())
        let k = document.scale
        // Cropped, it is recorded as the piece it was cut down to, whose
        // middle is the crop box's (with its frame drawn out past it, its
        // copies spaced to match: see recordedStyle).
        let center = Renderer.contentCenter(p, at: p.pose)
        let style = p.recordedStyle
        switch p.source {
        case .lift(let outline):
            let kept = p.crop.map { Renderer.clip(outline, to: Renderer.canvasRect(p, $0)) } ?? outline
            document.recordLift(outline: kept.map { $0 / k },
                                to: Placement(center: center / k, scale: p.pose.scale, rotation: p.pose.rotation,
                                              style: style),
                                mode: p.copied ? .copy : .move, tears: p.tears, time: time)
        case .image(let image):
            var placed = image, tears = p.tears, at = center
            if let crop = p.crop {
                if let cut = Renderer.croppedImage(image, crop, tears: p.tears) {
                    (placed, tears) = cut
                } else {
                    at = p.pose.center
                }
            }
            document.recordImage(placed, at: Placement(center: at / k, scale: p.pose.scale / k,
                                                       rotation: p.pose.rotation, style: style),
                                 tears: tears, time: time)
        }
        // A cropped cut: what lies outside the crop goes back where it was,
        // under what is placed.
        if case .lift = p.source, !p.copied, let rest = outsideCropTexture(for: p) {
            edits.append(.placeMasked(p, at: p.start, mask: rest))
        }
        edits.append(.place(p, at: p.pose, torn: true))
        needsPresent = true
        onPieceDone?()
    }

    /// Copy: the cut marks go back where they were, and a copy of them
    /// floats on, to be moved and placed (Cancel takes the copy away).
    /// Once per piece; not for a pasted image.
    func copyPiece() {
        guard let p = piece, p.ready, !p.isImage, !p.copied else { return }
        p.copied = true
        edits.append(.place(p, at: p.start, torn: false))
        needsPresent = true
    }

    /// Cut: a picture of the floating cut marks as they look now (torn and
    /// recoloured, without their copies) for the clipboard, then the marks
    /// come off the page as Remove takes them (after Copy, the copy goes
    /// and the original stays). `completion` (main queue) gets the
    /// picture; nil when it could not be made, and nothing is removed.
    func cutPiece(completion: @escaping (CGImage?) -> Void) {
        guard let p = piece, p.ready, !p.isImage, !p.isGuide else { completion(nil); return }
        tearEnded()
        edits.append(.pieceRaster(p, completion: { [weak self, weak p] picture in
            guard let self = self, let p = p, self.piece === p, let picture = picture else {
                completion(nil)
                return
            }
            self.removePiece()
            completion(picture)
        }))
        needsPresent = true
    }

    /// Remove: the cut marks come off the page, as one step Undo takes
    /// back. After Copy, the copy is dropped and the original stays.
    func removePiece() {
        guard let p = piece, p.ready, case .lift(let outline) = p.source else { return }
        if p.copied { cancelPiece(); return }
        piece = nil
        tearing = nil
        let k = document.scale
        let kept = p.crop.map { Renderer.clip(outline, to: Renderer.canvasRect(p, $0)) } ?? outline
        document.recordLift(outline: kept.map { $0 / k },
                            to: Placement(center: Renderer.contentCenter(p, at: p.start) / k, scale: 1, rotation: 0),
                            mode: .remove, time: documentTime(CACurrentMediaTime()))
        // The lift already took the marks off the canvas; nothing is placed
        // (cropped, the marks outside the crop go back).
        if let rest = outsideCropTexture(for: p) { edits.append(.placeMasked(p, at: p.start, mask: rest)) }
        needsPresent = true
        onPieceDone?()
    }

    /// Drops the floating piece: lifted marks go back as they were, a
    /// pasted image is not placed.
    func cancelPiece() {
        guard let p = piece else { return }
        piece = nil
        tearing = nil
        if case .lift = p.source { edits.append(.pieceAbort(p)) }
        needsPresent = true
        onPieceDone?()
    }

    // MARK: Tearing

    /// The tear tool at work on the floating piece: the pull in progress
    /// (tear units, with the radius at each point) and where the tool was.
    private final class TearSession {
        var pull: [SIMD3<Float>] = []
        var last: (point: CGPoint, time: TimeInterval)?
        var radius: Float = 0
        /// The tear scale this pull keeps from start to end.
        var scale: Float = 1
    }
    private var tearing: TearSession?

    /// The tear tool is on: the Pencil (or a finger) tears the floating
    /// piece where it passes, until `endTearing`.
    var isTearing: Bool { tearing != nil }

    /// How wide the tear tool tears at a medium press, in view points (the
    /// Size slider over Finish Tearing).
    var tearSize: Float = 12
    /// How large the torn edge's wander and fibres are, against the usual
    /// (the Tear scale slider); read as each pull starts.
    var tearScale: Float = 1

    /// Turns the tear tool on for the floating piece.
    func beginTearing() {
        guard let p = piece, p.ready, tearing == nil else { return }
        if p.tear == nil { p.tear = untornTexture(for: p) }
        guard p.tear != nil else { return }
        tearing = TearSession()
    }

    /// Turns the tear tool off; what it tore stays torn.
    func endTearing() {
        tearEnded()
        tearing = nil
    }

    /// The tear tool at a view point (a pull starts with its first point):
    /// `force` 0...1, `time` in seconds. Pressing harder tears a wider
    /// strip; moving fast, a narrower one.
    func tearMoved(toViewPoint v: CGPoint, force: Float, time: TimeInterval, scale: CGFloat) {
        guard let p = piece, let t = tearing, p.tear != nil else { return }
        let pose = p.pose
        let k = max(pose.scale, 1e-4)
        let d = canvasPoint(fromViewPoint: v, scale: scale) - pose.center
        let c = cos(pose.rotation), s = sin(pose.rotation)
        let local = SIMD2<Float>(c * d.x + s * d.y, -s * d.x + c * d.y) / k + p.size * 0.5
        let q = (local + p.tearOrigin) / p.tearUnit
        var speed: Float = 0
        if let last = t.last, time > last.time {
            speed = Float(hypot(v.x - last.point.x, v.y - last.point.y) / CGFloat(time - last.time))
        }
        t.last = (v, time)
        // tearSize points across at a medium press, in view points, then in tear units.
        if t.pull.isEmpty { t.scale = min(max(tearScale, 0.1), 10) }
        let points = tearSize * (0.4 + 1.2 * min(max(force, 0), 1)) / (1 + speed / 1800)
        let r = points * Float(scale) / max(displayMapping().scale, 1e-4) / k / p.tearUnit
        guard r.isFinite, q.x.isFinite, q.y.isFinite else { return }
        if t.pull.isEmpty { notePieceEdit() }
        t.radius = t.pull.isEmpty ? r : t.radius * 0.75 + r * 0.25
        let point = SIMD3<Float>(q.x, q.y, t.radius)
        if let prev = t.pull.last {
            guard simd_distance(SIMD2<Float>(prev.x, prev.y), q) >= max(0.25 * t.radius, 0.75) else { return }
            tear(p, from: prev, to: point, scale: t.scale)
        }
        t.pull.append(point)
    }

    /// The tool lifts: a touch that did not move tears where it was.
    func tearEnded() {
        guard let p = piece, let t = tearing, !t.pull.isEmpty else { return }
        if t.pull.count == 1 { tear(p, from: t.pull[0], to: t.pull[0], scale: t.scale) }
        p.tears.append(TearStroke(points: t.pull, scale: t.scale))
        t.pull = []
        t.last = nil
    }

    /// Tears a piece along recorded pulls (a redraw), before it is placed:
    /// queued before the edits that place it.
    private func applyTears(_ tears: [TearStroke], to p: Piece) {
        guard !tears.isEmpty || p.crop != nil, let tex = untornTexture(for: p) else { return }
        p.tear = tex
        p.tears = tears
        for pull in tears {
            guard let first = pull.points.first else { continue }
            if pull.points.count == 1 { tear(p, from: first, to: first, scale: pull.scale) }
            for (a, b) in zip(pull.points, pull.points.dropFirst()) { tear(p, from: a, to: b, scale: pull.scale) }
        }
    }

    /// A tear texture as large as the piece with nothing torn yet (and
    /// nothing outside its crop).
    private func untornTexture(for p: Piece) -> MTLTexture? {
        let w = Int(p.size.x), h = Int(p.size.y)
        guard w > 0, h > 0 else { return nil }
        var ones = [UInt8](repeating: 255, count: w * h)
        if let crop = p.crop {
            let x0 = max(Int(crop.x), 0), y0 = max(Int(crop.y), 0), x1 = min(Int(crop.z), w), y1 = min(Int(crop.w), h)
            for y in 0..<h {
                for x in 0..<w where y < y0 || y >= y1 || x < x0 || x >= x1 { ones[y * w + x] = 0 }
            }
        }
        return ones.withUnsafeBytes { b in
            uploadedTexture(.r8Unorm, w, h, bytes: b.baseAddress!, bytesPerRow: w, writable: true)
        }
    }

    /// One stretch of a pull, torn on the GPU with the next frame.
    private func tear(_ p: Piece, from a: SIMD3<Float>, to b: SIMD3<Float>, scale: Float) {
        guard let tex = p.tear else { return }
        enqueue(.tear(p, tex, from: a, to: b, scale: scale))
    }

    /// Tears the stretch of a pull from `a` to `b` (tear units: x, y and
    /// the tool's radius) out of the piece's tear with k_tear, keeping the
    /// least of what was left and what this leaves, so pulls and stretches
    /// can come in any order and tear the same (splat::tearLeft has the
    /// look). Over the piece pixels within its reach only.
    private func encodeTear(_ enc: MTLComputeCommandEncoder, piece p: Piece, into tex: MTLTexture,
                            from a: SIMD3<Float>, to b: SIMD3<Float>, scale: Float) {
        guard let r = Renderer.tearRect(width: tex.width, height: tex.height, unit: p.tearUnit,
                                                         origin: p.tearOrigin, from: a, to: b,
                                                         scale: scale) else { return }
        var T = SplatTearUniforms()
        T.a = SIMD4<Float>(a.x, a.y, a.z, 0)
        T.b = SIMD4<Float>(b.x, b.y, b.z, 0)
        T.origin = p.tearOrigin
        T.unit = p.tearUnit
        T.scale = scale
        T.rect = SIMD4<Int32>(Int32(r.x0), Int32(r.y0), Int32(r.x1), Int32(r.y1))
        enc.setBytes(&T, length: MemoryLayout<SplatTearUniforms>.stride, index: Int(BUF_TEAR))
        enc.setTexture(tex, index: Int(TEX_PIECE_TEAR))
        dispatchRect(enc, "k_tear", width: r.x1 - r.x0, height: r.y1 - r.y0)
        needsPresent = true
    }

    /// The piece pixels a stretch of a pull can change (x1, y1 past the
    /// end), nil when none: as far as splat::tearLeft reaches.
    static func tearRect(width w: Int, height h: Int, unit k: Float, origin: SIMD2<Float>,
                         from a: SIMD3<Float>, to b: SIMD3<Float>,
                         scale: Float = 1) -> (x0: Int, y0: Int, x1: Int, y1: Int)? {
        let rmax = max(a.z, b.z)
        guard k > 0, rmax > 0, rmax.isFinite, a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { return nil }
        // tearLeft's reach (r * 1.9 + 3 + 0.4 r, 6 to spare), its fixed
        // parts drawn at the tear scale as k_tear draws them.
        let reach = rmax * 2.3 + 9 * max(scale, 0.05)
        let lo = (pointwiseMin(SIMD2<Float>(a.x, a.y), SIMD2<Float>(b.x, b.y)) - reach) * k - origin
        let hi = (pointwiseMax(SIMD2<Float>(a.x, a.y), SIMD2<Float>(b.x, b.y)) + reach) * k - origin
        guard lo.x.isFinite, lo.y.isFinite, hi.x.isFinite, hi.y.isFinite else { return nil }
        let x0 = max(Int(max(lo.x, -1).rounded(.down)), 0), y0 = max(Int(max(lo.y, -1).rounded(.down)), 0)
        let x1 = min(Int(min(hi.x, Float(w)).rounded(.up)) + 1, w), y1 = min(Int(min(hi.y, Float(h)).rounded(.up)) + 1, h)
        guard x1 > x0, y1 > y0 else { return nil }
        return (x0, y0, x1, y1)
    }

    private func clampedPose(_ pose: PiecePose, for p: Piece) -> PiecePose {
        var out = pose
        let side = max(p.size.x, p.size.y, 1)
        let long = Float(max(canvasWidth, canvasHeight))
        let lo = 16 / side, hi = max(4 * long / side, 1)
        out.scale = min(max(pose.scale.isFinite ? pose.scale : 1, lo), hi)
        out.center = pose.center.clamped(lowerBound: SIMD2<Float>(0, 0),
                                         upperBound: SIMD2<Float>(Float(canvasWidth), Float(canvasHeight)))
        if !out.rotation.isFinite { out.rotation = 0 }
        return out
    }

    /// The piece's corners in canvas pixels, clockwise from its top left,
    /// where it sits or at `pose`.
    /// `framed`: the frame's (the crop's box) in place of the whole piece's.
    private static func corners(of p: Piece, at pose: PiecePose? = nil, grid: PieceGrid? = nil,
                                framed: Bool = false) -> [SIMD2<Float>] {
        let pose = pose ?? p.pose
        let c = cos(pose.rotation) * pose.scale, s = sin(pose.rotation) * pose.scale
        let h = p.size * 0.5
        var lo = -h, hi = h
        if framed {
            let b = p.box
            lo = SIMD2<Float>(b.x, b.y) - h
            hi = SIMD2<Float>(b.z, b.w) - h
        }
        if let g = grid, g.count > 1 {
            // The box round every copy, on the piece's axes.
            let at = g == p.style.grid ? p.copyPositions().map { $0.at } : g.copyPositions(size: p.tileSize)
            for q in at {
                lo = pointwiseMin(lo, q - h)
                hi = pointwiseMax(hi, q + h)
            }
            // Copies turned or sized at random reach past their boxes.
            let reach = g.jitterReach(size: p.size)
            lo -= SIMD2<Float>(repeating: reach)
            hi += SIMD2<Float>(repeating: reach)
        }
        return [SIMD2(lo.x, lo.y), SIMD2(hi.x, lo.y), SIMD2(hi.x, hi.y), SIMD2(lo.x, hi.y)].map { q in
            pose.center + SIMD2(c * q.x - s * q.y, s * q.x + c * q.y)
        }
    }

    /// The canvas pixels the piece placed at `pose` can touch.
    private func placedRect(_ p: Piece, at pose: PiecePose, styled: Bool = false) -> PixelRect {
        let pts = Renderer.corners(of: p, at: pose, grid: styled ? p.style.grid : nil)
        let lo = pts.reduce(SIMD2<Float>(repeating: .infinity)) { pointwiseMin($0, $1) }
        let hi = pts.reduce(SIMD2<Float>(repeating: -.infinity)) { pointwiseMax($0, $1) }
        guard lo.x.isFinite, hi.x.isFinite, lo.y.isFinite, hi.y.isFinite else {
            return PixelRect(x0: 0, y0: 0, x1: 0, y1: 0)
        }
        return PixelRect(x0: max(Int(lo.x.rounded(.down)) - 2, 0), y0: max(Int(lo.y.rounded(.down)) - 2, 0),
                         x1: min(Int(hi.x.rounded(.up)) + 2, canvasWidth),
                         y1: min(Int(hi.y.rounded(.up)) + 2, canvasHeight))
    }

    private func pieceUniforms(_ p: Piece, at pose: PiecePose? = nil, styled: Bool = false) -> SplatPieceUniforms {
        let pose = pose ?? p.pose
        var P = SplatPieceUniforms()
        let scale = max(pose.scale, 1e-4)
        let c = cos(pose.rotation) / scale, s = sin(pose.rotation) / scale
        P.center = pose.center
        P.axisX = SIMD2<Float>(c, s)
        P.axisY = SIMD2<Float>(-s, c)
        P.size = p.size
        P.origin = SIMD2<Int32>(Int32(p.origin.x), Int32(p.origin.y))
        P.taps = Int32(min(4, max(1, Int((1 / scale - 0.01).rounded(.up)))))
        P.image = p.isImage ? 1 : 0
        if styled {
            P.hue = p.style.hue
            P.tint = p.style.tint
            if let g = p.style.grid, g.count > 1 {
                let steps = g.steps(size: p.tileSize)
                P.stepX = steps.x
                P.stepY = steps.y
                P.grid = SIMD4<Int32>(Int32(g.columns.lowerBound), Int32(g.rows.lowerBound),
                                      Int32(g.columns.upperBound), Int32(g.rows.upperBound))
                if let w = p.copyWarp() {
                    let far = w.map { simd_length($0) }.max() ?? 0
                    P.warp = far.isFinite && far > 1e-3 ? far : 0
                }
                P.jitter = g.jitterCode
                P.jitterReach = g.jitterReach(size: p.size)
            }
        }
        return P
    }

    /// Each copy's offset off its grid, as SplatPieceWarp holds them (all
    /// zero unless the piece is placed or shown styled with a warped grid).
    private func pieceWarp(_ p: Piece?, styled: Bool) -> [SIMD2<Float>] {
        var out = [SIMD2<Float>](repeating: .zero, count: Int(SPLAT_PIECE_COPIES_MAX))
        if styled, let w = p?.copyWarp() {
            for (k, v) in w.prefix(out.count).enumerated() { out[k] = v }
        }
        return out
    }

    /// A texture filled from bytes on the CPU (read by kernels only, unless
    /// `writable`).
    private func uploadedTexture(_ format: MTLPixelFormat, _ w: Int, _ h: Int,
                                 bytes: UnsafeRawPointer, bytesPerRow: Int, writable: Bool = false) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = writable ? [.shaderRead, .shaderWrite] : [.shaderRead]
        #if os(macOS)
        d.storageMode = .managed
        #else
        d.storageMode = .shared
        #endif
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: bytesPerRow)
        return t
    }

    private func ensureEmptyPiece() {
        guard emptyPiece == nil else { return }
        var zero = [UInt16](repeating: 0, count: 4)
        emptyPiece = uploadedTexture(.rgba16Float, 1, 1, bytes: &zero, bytesPerRow: 8)
    }

    /// A tear that has taken nothing: stands in for a piece not torn.
    private lazy var untorn: MTLTexture? = {
        var one: UInt8 = 255
        return uploadedTexture(.r8Unorm, 1, 1, bytes: &one, bytesPerRow: 1)
    }()

    /// The piece an outline (canvas pixels) cuts out: its bounding box, a
    /// pixel more each way, on the canvas, and the outline's coverage of
    /// each of its pixels. The same outline always gives the same piece,
    /// live and when redrawn.
    private func makeLiftPiece(outline: [SIMD2<Float>]) -> Piece? {
        guard canvasWidth > 0, outline.count >= 3, outline.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            return nil
        }
        let lo = outline.reduce(SIMD2<Float>(repeating: .infinity)) { pointwiseMin($0, $1) }
        let hi = outline.reduce(SIMD2<Float>(repeating: -.infinity)) { pointwiseMax($0, $1) }
        let x0 = max(Int(lo.x.rounded(.down)) - 1, 0), y0 = max(Int(lo.y.rounded(.down)) - 1, 0)
        let x1 = min(Int(hi.x.rounded(.up)) + 1, canvasWidth), y1 = min(Int(hi.y.rounded(.up)) + 1, canvasHeight)
        let w = x1 - x0, h = y1 - y0
        guard w >= 2, h >= 2,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        // Rows top to bottom, as the canvas.
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: CGFloat(-x0), y: CGFloat(-y0))
        ctx.setShouldAntialias(true)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.move(to: CGPoint(x: CGFloat(outline[0].x), y: CGFloat(outline[0].y)))
        for q in outline.dropFirst() { ctx.addLine(to: CGPoint(x: CGFloat(q.x), y: CGFloat(q.y))) }
        ctx.closePath()
        ctx.fillPath()
        guard let data = ctx.data,
              let mask = uploadedTexture(.r8Unorm, w, h, bytes: data, bytesPerRow: ctx.bytesPerRow) else { return nil }
        ensureEmptyPiece()
        let size = SIMD2<Float>(Float(w), Float(h))
        return Piece(source: .lift(outline: outline),
                     base: makeTexture(.rgba16Float, w, h), surf: makeTexture(.rgba16Float, w, h),
                     stain: makeTexture(.rgba16Float, w, h), lead: makeTexture(.rgba16Float, w, h),
                     oil: makeTexture(.rgba16Float, w, h), mask: mask, size: size, origin: SIMD2<Int>(x0, y0),
                     pose: PiecePose(center: SIMD2<Float>(Float(x0), Float(y0)) + size * 0.5, scale: 1, rotation: 0))
    }

    /// An image as a piece: its pixels (sRGB, premultiplied) to upload and
    /// the base they become (k_pieceFromImage).
    private func makeImagePiece(_ placed: PlacedImage) -> (piece: Piece, texture: MTLTexture)? {
        guard let source = CGImageSourceCreateWithData(Data(placed.data) as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let rgba = Renderer.premultipliedPixels(image, width: placed.width, height: placed.height),
              let texture = rgba.withUnsafeBytes({ b in
                  uploadedTexture(.rgba8Unorm, placed.width, placed.height, bytes: b.baseAddress!,
                                  bytesPerRow: placed.width * 4)
              }) else { return nil }
        ensureEmptyPiece()
        let size = SIMD2<Float>(Float(placed.width), Float(placed.height))
        let p = Piece(source: .image(placed), base: makeTexture(.rgba16Float, placed.width, placed.height),
                      surf: nil, stain: nil, lead: nil, oil: nil, mask: nil, size: size, origin: SIMD2<Int>(0, 0),
                      pose: PiecePose(center: size * 0.5, scale: 1, rotation: 0))
        p.ready = true
        return (p, texture)
    }

    /// RGBA bytes of an image drawn at width x height (sRGB, alpha
    /// premultiplied, rows top to bottom).
    private static func premultipliedPixels(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = bytes.withUnsafeMutableBytes { b in
            guard let ctx = CGContext(data: b.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }

    /// A pasted image as the document keeps it: at most `maxSide` pixels
    /// across, PNG where any of it is see-through and JPEG otherwise.
    static func placedImage(_ image: CGImage, maxSide: Int) -> PlacedImage? {
        let w0 = image.width, h0 = image.height
        guard w0 > 0, h0 > 0, maxSide > 0 else { return nil }
        let k = min(1, Double(maxSide) / Double(max(w0, h0)))
        let w = max(1, Int((Double(w0) * k).rounded())), h = max(1, Int((Double(h0) * k).rounded()))
        guard var rgba = premultipliedPixels(image, width: w, height: h),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var clear = false
        for i in stride(from: 3, to: rgba.count, by: 4) where rgba[i] < 255 { clear = true; break }
        let made: CGImage? = rgba.withUnsafeMutableBytes { b in
            CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                      bitmapInfo: (clear ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)?.makeImage()
        }
        guard let flat = made else { return nil }
        let out = NSMutableData()
        let type = (clear ? "public.png" : "public.jpeg") as CFString
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type, 1, nil) else { return nil }
        let options: CFDictionary? = clear ? nil :
            [kCGImageDestinationLossyCompressionQuality as String: 0.92] as CFDictionary
        CGImageDestinationAddImage(dest, flat, options)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return PlacedImage(data: [UInt8](out as Data), width: w, height: h)
    }

    /// Takes back the latest stroke, Dry, move or placement. While a piece
    /// floats, its own changes instead; with none left, cut marks go back
    /// and a pasted image goes (the guide being moved stays).
    func undo() {
        if let p = piece {
            if !undoPieceEdit(), p.ready, !p.isGuide { cancelPiece() }
            return
        }
        guard replay == nil else { return }
        if strokes.isActive { strokeEnded(nil) }
        document.undo()
        enqueue(.undo)
    }

    /// Puts back what the latest Undo took back. While a piece floats, its
    /// own changes instead.
    func redo() {
        if piece != nil {
            redoPieceEdit()
            return
        }
        guard replay == nil else { return }
        if strokes.isActive { strokeEnded(nil) }
        guard document.canRedo else { return }
        document.redo()
        enqueue(.redo)
    }

    /// Shows `doc`: reallocates the canvas for its size and redraws its
    /// strokes (a replay on a simulated clock; see `isRedrawing`). The doc
    /// becomes the one new strokes are recorded into.
    func load(_ doc: StrokeDocument) {
        if strokes.isActive { strokeEnded(nil) }
        commitPiece()
        releaseGuide()
        if replay == nil { document.elapsed = documentTime(CACurrentMediaTime()) }
        replay = nil
        enqueue(.load(doc))
    }

    /// Shows `doc` from a canvas saved with it, with no redraw, when the
    /// snapshot is of this version of its strokes at this size; otherwise
    /// as `load`. Undo starts empty.
    func open(_ doc: StrokeDocument, snapshot: CanvasSnapshot?) {
        guard let snap = snapshot, canRestore(snap, for: doc) else { load(doc); return }
        if strokes.isActive { strokeEnded(nil) }
        commitPiece()
        releaseGuide()
        if replay == nil { document.elapsed = documentTime(CACurrentMediaTime()) }
        replay = nil
        enqueue(.restore(doc, snap))
    }

    private static let undoLayerBytes = 8 * 6 + 2
    /// Largest saved canvas: the GPU's buffer limit, and room left in
    /// memory for it beside the canvas (it is written out in pieces, so
    /// it is held once). It was a flat 768 MB, which a well-covered page
    /// at 2x went over, so such pages were redrawn every time they opened.
    private var maxSnapshotBytes: Int {
        var limit = device.maxBufferLength
        #if os(iOS)
        limit = min(limit, max(Int(os_proc_available_memory()) - (600 << 20), 0))
        #endif
        return limit
    }

    private func canRestore(_ snap: CanvasSnapshot, for doc: StrokeDocument) -> Bool {
        let size = doc.canvasSize
        let cs = Int(SPLAT_INK_COARSE)
        return snap.matches(doc) && snap.blockSize == undoBlockSize && snap.layerBytes == Self.undoLayerBytes &&
            snap.coarseW == (size.width + cs - 1) / cs && snap.coarseH == (size.height + cs - 1) / cs &&
            snap.payload.count <= device.maxBufferLength && snapshotFitsInMemory(snap.payload.count)
    }

    /// Room to copy a saved canvas of `bytes` in (it is read into memory
    /// first, then into a buffer for the GPU).
    private func snapshotFitsInMemory(_ bytes: Int) -> Bool {
        #if os(iOS)
        return bytes <= Int(os_proc_available_memory()) - (400 << 20)
        #else
        return true
        #endif
    }

    /// The canvas as it stands, to save beside its document so it opens
    /// without a redraw. Nil while a stroke, redraw or move is under way,
    /// or for a canvas too large to hold in memory twice. `completion`
    /// runs on the main queue with the document's id.
    func snapshot(completion: @escaping (UUID, CanvasSnapshot?) -> Void) {
        edits.append(.snapshot(completion: completion))
    }

    /// A new, empty document of `size` reference pixels (the screen's size
    /// when nil) at `scale` canvas pixels per reference pixel.
    func newDocument(scale: Float, name: String, size: SIMD2<Float>? = nil) -> StrokeDocument {
        let size = size ?? (baseSize.x > 0 ? baseSize : document.size)
        let doc = StrokeDocument(name: name, size: size, scale: scale, surface: surface.rawValue)
        doc.dryTime = document.currentDryTime
        load(doc)
        return doc
    }

    /// Bytes of GPU memory a canvas of this size needs (textures only;
    /// undo grows with the area each saved edit touches).
    static func canvasBytes(width: Int, height: Int) -> Int {
        // 8 RGBA16F layers + R16F soluble pencil + RGBA8 display + coarse
        // fields (4 x 8 bytes per 16 px).
        width * height * (8 * 8 + 2 + 4 + 2)
    }

    var canvasBytes: Int { canvasWidth > 0 ? Renderer.canvasBytes(width: canvasWidth, height: canvasHeight) : 0 }

    /// Largest texture side this GPU supports.
    var maxTextureSide: Int { device.supportsFamily(.apple3) ? 16384 : 8192 }

    // MARK: - Input (main thread)

    func strokeBegan(_ s: StylusSample) {
        guard replay == nil, piece == nil else { return }
        if strokes.isActive { strokeEnded(nil) }
        // The brush's centre stays in the well; the rest of it may go over
        // the rim, where nothing shows (the shader keeps marks in the well).
        wellReach = 0
        let s = keptInWell(s)
        // The size slider is in screen pixels on the paper: on a magnified
        // (cropped) document the stroke is recorded correspondingly smaller.
        var t = tool
        t.radius = tool.radius / document.magnification
        t.resScale = document.scale
        t.density = document.density
        // A freshly formed brush; a sponge whose pattern is kept presses the
        // same face (and outline) every time.
        t.seed = t.kind == .sponge ? (t.keptSeed ?? Float.random(in: 0..<1)) : Float.random(in: 0..<1)
        if t.kind == .sponge { lastSpongeSeed = t.seed }
        beginStroke(s, tool: t)
        document.beginStroke(tool: t.recorded, sample: documentSample(s))
        if mixes && t.kind != .sponge {
            mixColor = t.color
            mixPoint = s.position
            requestMixPick()
        }
    }

    func strokeMoved(_ s: StylusSample) {
        guard replay == nil, strokes.isActive else { return }
        let s = keptInWell(s)
        strokes.add(s)
        document.addSample(documentSample(s))
        if mixColor != nil {
            mixPoint = s.position
            requestMixPick()
        }
    }

    func strokeEnded(_ s: StylusSample?) {
        guard replay == nil else { return }
        let s = s.map(keptInWell)
        if let s = s, strokes.isActive { document.addSample(documentSample(s)) }
        document.endStroke()
        endStroke(s)
        finishMix()
    }

    // MARK: Mixing (the mixing tray)

    /// The mixing tray's well (canvas pixels: x0, y0, x1, y1, and its
    /// corner radius): the brush is kept inside it, off the rim, and marks
    /// outside it are not shown.
    var well: (box: SIMD4<Float>, radius: Float)? {
        didSet { needsPresent = true }
    }
    /// How far the brush's centre stays from the well's edge this stroke
    /// (none: up to the rim).
    private var wellReach: Float = 0

    /// `s` moved to the nearest point in the well.
    private func keptInWell(_ s: StylusSample) -> StylusSample {
        guard let w = well else { return s }
        var out = s
        out.position = Renderer.nearestInRoundedBox(s.position, box: w.box, radius: w.radius, inset: wellReach)
        return out
    }

    /// The nearest point to `p` in the rounded rectangle `box` (corner
    /// `radius`) shrunk by `inset` on every side (its middle when the
    /// inset leaves nothing).
    static func nearestInRoundedBox(_ p: SIMD2<Float>, box: SIMD4<Float>, radius: Float,
                                    inset: Float) -> SIMD2<Float> {
        let lo = SIMD2<Float>(box.x, box.y), hi = SIMD2<Float>(box.z, box.w)
        let mid = (lo + hi) * 0.5
        let half = pointwiseMax((hi - lo) * 0.5 - inset, SIMD2<Float>(0, 0))
        let r = min(max(radius - inset, 0), half.x, half.y)
        let d = p - mid
        var q = pointwiseMin(pointwiseMax(d, -half), half)
        // In a corner: onto its arc.
        let core = half - r
        let a = SIMD2<Float>(abs(q.x), abs(q.y))
        if r > 0, a.x > core.x, a.y > core.y {
            let sign = SIMD2<Float>(q.x < 0 ? -1 : 1, q.y < 0 ? -1 : 1)
            let c = core * sign
            let v = q - c
            let len = simd_length(v)
            if len > r { q = c + v / len * r }
        }
        return mid + q
    }

    /// The mixing tray: as the brush (ink or oil) moves through paint it
    /// takes on the colour there, so it lays the mix it is stirring. Each
    /// stroke starts from the tool's own colour, which the tray never
    /// changes.
    var mixes = false
    /// The brush's colour during a stroke (linear), nil when not mixing.
    private var mixColor: SIMD3<Float>?
    private var mixPoint: SIMD2<Float>?
    private var mixPickInFlight = false
    /// How fast the brush takes on the colour under it, per read (about one
    /// a frame), where the paint covers all of the spot read.
    private static let mixRate: Float = 0.12

    private var mixRadius: Int {
        min(max(Int((tool.radius * document.scale * 0.5).rounded()), 2), 24)
    }

    /// Reads the paint under the brush (one read at a time) and turns the
    /// brush's colour towards it.
    private func requestMixPick() {
        guard !mixPickInFlight, let p = mixPoint, canvasWidth > 0 else { return }
        mixPickInFlight = true
        let c = SIMD2<Int>(min(max(Int(p.x), 0), canvasWidth - 1), min(max(Int(p.y), 0), canvasHeight - 1))
        // Not enqueue: that would end the stroke.
        edits.append(.pickPaint(center: c, radius: mixRadius) { [weak self] colour, amount in
            guard let self = self else { return }
            self.mixPickInFlight = false
            guard let m = self.mixColor, let colour = colour else { return }
            let k = min(max(Renderer.mixRate * amount, 0), 1)
            self.mixColor = m + (Renderer.linear(colour) - m) * k
        })
    }

    /// The tray's eyedropper took over a stroke that had just begun: the
    /// stroke goes, with what it laid, and the brush carries nothing off.
    func dropStroke() {
        guard strokes.isActive else { return }
        mixColor = nil
        mixPoint = nil
        undo()
    }

    /// The stroke has lifted: the brush goes back to the tool's own colour.
    private func finishMix() {
        mixColor = nil
        mixPoint = nil
    }

    private static func linear(_ c: SIMD3<Float>) -> SIMD3<Float> {
        func f(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4) }
        return SIMD3<Float>(f(c.x), f(c.y), f(c.z))
    }

    private static func encoded(_ c: SIMD3<Float>) -> SIMD3<Float> {
        func f(_ v: Float) -> Float {
            let v = min(max(v, 0), 1)
            return v <= 0.0031308 ? v * 12.92 : 1.055 * powf(v, 1 / 2.4) - 0.055
        }
        return SIMD3<Float>(f(c.x), f(c.y), f(c.z))
    }

    private func documentSample(_ s: StylusSample) -> StylusSample {
        var r = s
        r.position = s.position / document.scale
        r.timestamp = documentTime(s.timestamp)
        return r
    }

    private func beginStroke(_ s: StylusSample, tool t: ToolState) {
        if strokes.isActive { endStroke(nil) }
        strokeTool = t
        touchdown = s.timestamp
        var config = t.brushConfig
        // The mixing tray's ink and oil never run out.
        if mixes && (t.kind == .ink || t.kind == .oil) && !t.erases { config.neverDry = true }
        strokes.begin(s, config: config)
    }

    private func endStroke(_ s: StylusSample?) {
        strokes.end(s)
        flushStrokeDabs()
        // A stroke that laid nothing (a tap inside the dead zone) still
        // opens its own, empty, undo level: the document records it as a
        // stroke, and the two must undo one to one.
        if let start = touchdown, let tool = strokeTool {
            edits.append(.stroke(Segment(touchdown: start, tool: tool, dabs: [])))
            touchdown = nil
        }
        strokeTool = nil
    }

    private func flushStrokeDabs() {
        guard let tool = strokeTool, strokes.hasPendingDabs else { return }
        edits.append(.stroke(Segment(touchdown: touchdown, tool: tool, dabs: strokes.drainDabs())))
        touchdown = nil
    }

    // MARK: - View transform (pinch zoom, two-finger pan)

    /// The middle of the area the canvas is fitted into (drawable
    /// pixels): what the page turns about.
    private func turnPivot() -> SIMD2<Float> { pageMiddle() }

    /// A drawable point as it would be with the page not turned.
    private func unturned(_ p: SIMD2<Float>) -> SIMD2<Float> {
        guard viewTurn != 0 else { return p }
        let o = turnPivot(), d = p - o
        let c = cos(viewTurn), s = sin(viewTurn)
        return o + SIMD2<Float>(c * d.x + s * d.y, -s * d.x + c * d.y)
    }

    /// A drawable point of the unturned page, where the turn puts it.
    private func turned(_ p: SIMD2<Float>) -> SIMD2<Float> {
        guard viewTurn != 0 else { return p }
        let o = turnPivot(), d = p - o
        let c = cos(viewTurn), s = sin(viewTurn)
        return o + SIMD2<Float>(c * d.x - s * d.y, s * d.x + c * d.y)
    }

    /// A direction on screen (the Pencil's azimuth) on the canvas.
    func canvasDirection(fromViewVector v: SIMD2<Float>) -> SIMD2<Float> {
        guard viewTurn != 0 else { return v }
        let c = cos(viewTurn), s = sin(viewTurn)
        return SIMD2<Float>(c * v.x + s * v.y, -s * v.x + c * v.y)
    }

    /// View point (UIKit points) -> canvas pixel.
    func canvasPoint(fromViewPoint p: CGPoint, scale: CGFloat) -> SIMD2<Float> {
        let m = displayMapping()
        let q = unturned(SIMD2<Float>(Float(p.x * scale), Float(p.y * scale)))
        return (q - m.offset) / m.scale
    }

    /// Canvas pixel -> view point (UIKit points).
    func viewPoint(fromCanvasPoint c: SIMD2<Float>, scale: CGFloat) -> CGPoint {
        let m = displayMapping()
        let q = turned(c * m.scale + m.offset)
        return CGPoint(x: CGFloat(q.x) / scale, y: CGFloat(q.y) / scale)
    }

    #if canImport(UIKit)
    /// The page's outline on screen (UIKit points, the canvas view's
    /// coordinates): where it lies at its zoom, turned with it, its
    /// corners rounded as shown. Nil before the
    /// canvas is laid out.
    func pageOutline(scale: CGFloat) -> UIBezierPath? {
        let f = displayFrame()
        guard f.z > f.x, f.w > f.y, scale > 0 else { return nil }
        let k = 1 / Float(scale)
        let rect = CGRect(x: CGFloat(f.x * k), y: CGFloat(f.y * k), width: CGFloat((f.z - f.x) * k),
                          height: CGFloat((f.w - f.y) * k))
        let r = min(CGFloat(cornerRadius * k), min(rect.width, rect.height) / 2)
        let path = UIBezierPath(roundedRect: rect, cornerRadius: max(r, 0))
        if viewTurn != 0 {
            let o = turnPivot() * k
            var t = CGAffineTransform(translationX: CGFloat(o.x), y: CGFloat(o.y))
            t = t.rotated(by: CGFloat(viewTurn))
            t = t.translatedBy(x: CGFloat(-o.x), y: CGFloat(-o.y))
            path.apply(t)
        }
        return path
    }
    #endif

    /// Zoom by `factor` keeping the canvas point under `viewPoint` fixed.
    func zoom(by factor: Float, around viewPoint: CGPoint, scale: CGFloat) {
        guard canvasWidth > 0 else { return }
        let was = viewZoom
        let c = pageMiddle(), from = shiftInView(viewShift)
        viewZoom = min(max(viewZoom * factor, 1), 16)
        let k = viewZoom / was
        // Keep the page point under `viewPoint` there: the page's middle
        // moves toward or away from it by the change in scale (the same
        // turned or not).
        let p = SIMD2<Float>(Float(viewPoint.x * scale), Float(viewPoint.y * scale))
        viewShift = shiftInView(from + (p - c) * (1 - k))
        needsPresent = true
    }

    /// One or two fingers dragging: the whole page slides on the screen,
    /// under the bars if need be, zoomed or not.
    func pan(by delta: CGPoint, scale: CGFloat) {
        guard canvasWidth > 0 else { return }
        let v = SIMD2<Float>(Float(delta.x * scale), Float(delta.y * scale))
        viewShift = shiftInView(shiftInView(viewShift) + v)
        needsPresent = true
    }

    /// Two fingers twisting: the page turns by `angle` (radians,
    /// clockwise) about the point between the fingers, so the paper under
    /// them stays under them, as a sheet turned on a desk. With the slide
    /// at its limit the page turns about its own middle instead.
    func turn(by angle: Float, around viewPoint: CGPoint, scale: CGFloat) {
        guard canvasWidth > 0, angle != 0 else { return }
        let c = pageMiddle(), from = shiftInView(viewShift)
        let p = SIMD2<Float>(Float(viewPoint.x * scale), Float(viewPoint.y * scale))
        let d = p - c
        let co = cos(angle), si = sin(angle)
        let turnedD = SIMD2<Float>(co * d.x - si * d.y, si * d.x + co * d.y)
        // The page's middle swings about p by the same angle.
        viewShift = shiftInView(from + d - turnedD)
        viewTurn += angle
        needsPresent = true
    }

    /// Zoomed in past the fit (the Zoom button shows it lit). Main thread.
    var isZoomedIn: Bool { viewZoom > 1.001 }

    /// The Zoom button: to 2x about the middle of the space between the
    /// bars (or the page's own middle when the page has slid away from
    /// it), and back the same way.
    func toggleZoom(scale: CGFloat) {
        guard canvasWidth > 0 else { return }
        let a = fitArea()
        let k = 1 / Float(max(scale, 1e-3))
        let mid = (a.origin + a.size * 0.5) * k
        var at = CGPoint(x: CGFloat(mid.x), y: CGFloat(mid.y))
        if !isInsideFrame(viewPoint: at, scale: scale) {
            let c = pageMiddle() * k
            at = CGPoint(x: CGFloat(c.x), y: CGFloat(c.y))
        }
        zoom(by: isZoomedIn ? 1 / viewZoom : 2 / viewZoom, around: at, scale: scale)
    }

    /// Back to the whole page fitted between the bars, not slid (the
    /// turn is left as it is).
    func resetView() {
        viewZoom = 1
        viewShift = SIMD2<Float>(0, 0)
        needsPresent = true
    }

    /// Canvas -> drawable mapping, before the turn: aspect fit into the
    /// area inside the insets, times the zoom, the page's middle at
    /// pageMiddle().
    private func displayMapping() -> (scale: Float, offset: SIMD2<Float>) {
        let dw = Float(drawableSize.width), dh = Float(drawableSize.height)
        guard canvasWidth > 0, dw > 0, dh > 0 else { return (1, SIMD2<Float>(0, 0)) }
        let s = fitScale(fitArea()) * viewZoom
        let centre = SIMD2<Float>(Float(canvasWidth), Float(canvasHeight)) * 0.5
        return (s, pageMiddle() - centre * s)
    }

    /// Drawable pixels per canvas pixel at zoom 1: the whole page, square
    /// to the screen, fits the area. Turning doesn't change it (a turned
    /// page's corners go under the bars).
    private func fitScale(_ area: (origin: SIMD2<Float>, size: SIMD2<Float>)) -> Float {
        let w = Float(canvasWidth), h = Float(canvasHeight)
        return min(area.size.x / max(w, 1), area.size.y / max(h, 1))
    }

    /// Where the page lies in the drawable (x0, y0, x1, y1), before the
    /// turn, at its zoom: nothing outside it is shown.
    private func displayFrame() -> SIMD4<Float> {
        let dw = Float(drawableSize.width), dh = Float(drawableSize.height)
        guard canvasWidth > 0, canvasHeight > 0, dw > 0, dh > 0 else { return SIMD4<Float>(0, 0, 0, 0) }
        let m = displayMapping()
        let size = SIMD2<Float>(Float(canvasWidth), Float(canvasHeight)) * m.scale
        return SIMD4<Float>(m.offset.x, m.offset.y, m.offset.x + size.x, m.offset.y + size.y)
    }

    /// Whether a view point (UIKit points) is on the page as it is shown.
    func isInsideFrame(viewPoint p: CGPoint, scale: CGFloat) -> Bool {
        let f = displayFrame()
        guard f.z > f.x else { return true }
        let q = unturned(SIMD2<Float>(Float(p.x * scale), Float(p.y * scale)))
        return q.x >= f.x && q.y >= f.y && q.x <= f.z && q.y <= f.w
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        drawableSize = size
        needsPresent = true
    }

    func draw(in view: MTKView) {
        draw(in: view, at: CACurrentMediaTime())
    }

    /// One display refresh. While a redraw is running, this advances the
    /// replay instead (as many simulated frames as fit in a refresh).
    func draw(in view: MTKView, at now: Double) {
        guard setupError == nil else { return }
        if drawableSize == .zero { drawableSize = view.drawableSize }
        guard ensureCanvas(for: view) else { return }
        if replay != nil {
            advanceReplay(view)
        } else {
            frame(view, now: now, present: true, waitForSlot: false)
        }
    }

    // MARK: - Redraw from recorded strokes

    private final class Replay {
        let doc: StrokeDocument
        let events: [DocumentEvent]
        let epoch: Double         // renderer time of document second 0
        let end: Double           // document time the redraw catches up to
        var next = 0
        var stroke: RecordedStroke?
        var sample = 0
        var clock: Double = 0
        var lastShown: Double = 0
        init(doc: StrokeDocument, epoch: Double, end: Double) {
            self.doc = doc
            self.events = doc.events.sorted { $0.time < $1.time }
            self.epoch = epoch
            self.end = end
        }
        var progress: Double {
            events.isEmpty ? 1 : min(Double(next) / Double(events.count), 1)
        }
    }

    /// Simulated frame interval of a redraw (the ink's full-rate step).
    private static let replayFrame = 1.0 / 60.0

    private func startReplay(_ doc: StrokeDocument) {
        let now = CACurrentMediaTime()
        // Simulated times stay in the past of the live clock, so live
        // scheduling continues normally afterwards.
        let end = max(doc.elapsed, doc.duration)
        let r = Replay(doc: doc, epoch: now - end - 120, end: end)
        if r.events.isEmpty {
            documentEpoch = now - end
            return
        }
        replay = r
        // The ink is stepped on the redraw's clock from here on.
        inkTiles.shiftClock(by: r.epoch - now)
        onRedrawProgress?(0)
    }

    private func replaySample(_ s: StylusSample, _ r: Replay) -> StylusSample {
        var out = s
        out.position = s.position * r.doc.scale
        out.timestamp = r.epoch + s.timestamp
        return out
    }

    /// Feed recorded input whose time has come, as the Pencil delivered it.
    private func feedReplay(_ r: Replay, upTo t: Double) {
        while true {
            if let s = r.stroke {
                while r.sample < s.samples.count && s.samples[r.sample].timestamp <= t {
                    strokes.add(replaySample(s.samples[r.sample], r))
                    r.sample += 1
                }
                if r.sample < s.samples.count { return }
                endStroke(nil)
                r.stroke = nil
                r.next += 1
                continue
            }
            guard r.next < r.events.count, r.events[r.next].time <= t else { return }
            switch r.events[r.next] {
            case .stroke(let s):
                guard let first = s.samples.first else { r.next += 1; continue }
                var t = ToolState(s.tool, for: r.doc)
                t.resume = s.resume.map { StrokeResume(reservoir: $0.reservoir, travel: $0.travel * r.doc.scale) }
                beginStroke(replaySample(first, r), tool: t)
                r.stroke = s
                r.sample = 1
            case .dry:
                enqueue(.dry)
                r.next += 1
            case .surface(let kind, _):
                enqueue(.surface(SurfaceKind(rawValue: kind) ?? .flat))
                r.next += 1
            case .dryTime(let seconds, _):
                enqueue(.dryTime(seconds))
                r.next += 1
            case .move(let offset, _):
                let d = (offset * r.doc.scale).rounded(.toNearestOrAwayFromZero)
                enqueue(.move(SIMD2<Int>(Int(d.x), Int(d.y))))
                r.next += 1
            case .image(let image, let at, let tears, _):
                if let made = makeImagePiece(image) {
                    made.piece.pose = PiecePose(center: at.center * r.doc.scale, scale: at.scale * r.doc.scale,
                                                rotation: at.rotation)
                    made.piece.style = at.style
                    made.piece.keepsPaintWet = at.keepsPaintWet
                    applyTears(tears, to: made.piece)
                    enqueue(.pieceImage(made.piece, image: made.texture))
                    enqueue(.place(made.piece, at: made.piece.pose, torn: true))
                }
                r.next += 1
            case .lift(let outline, let to, let mode, let tears, _):
                if let p = makeLiftPiece(outline: outline.map { $0 * r.doc.scale }) {
                    let pose = PiecePose(center: to.center * r.doc.scale, scale: to.scale, rotation: to.rotation)
                    p.tearUnit = r.doc.scale
                    p.style = to.style
                    p.keepsPaintWet = to.keepsPaintWet
                    applyTears(tears, to: p)
                    enqueue(.lift(p, completion: nil))
                    switch mode {
                    case .move:
                        enqueue(.place(p, at: pose, torn: true))
                    case .copy:
                        enqueue(.place(p, at: p.start, torn: false))
                        enqueue(.place(p, at: pose, torn: true))
                    case .remove:
                        break
                    }
                }
                r.next += 1
            case .stamp(let print, _):
                if let face = stampFaceTexture(print.face) {
                    enqueue(.stamp(press(print, scale: r.doc.scale), face: face))
                }
                r.next += 1
            }
        }
    }

    private func advanceReplay(_ view: MTKView) {
        let wallStart = CACurrentMediaTime()
        // Redrawing gets most of each refresh; the UI only shows progress.
        while let r = replay, CACurrentMediaTime() - wallStart < 0.028 {
            let busy = r.stroke != nil || !edits.isEmpty || strokes.isActive || strokes.hasPendingDabs ||
                inkTiles.isActive || !fastCompositeLater.indices.isEmpty
            if !busy {
                // Nothing wet or moving: jump to the next recorded event.
                guard r.next < r.events.count else { finishReplay(); break }
                r.clock = max(r.clock, r.events[r.next].time - Self.replayFrame)
            } else if r.next >= r.events.count && r.stroke == nil && r.clock >= r.end {
                // Caught up with the moment the redraw was asked for; any
                // ink still wet carries on live.
                finishReplay()
                break
            }
            r.clock += Self.replayFrame
            feedReplay(r, upTo: r.clock)
            strokes.tick(now: r.epoch + r.clock)
            frame(view, now: r.epoch + r.clock, present: false, waitForSlot: true)
        }
        guard let r = replay else { return }
        let wall = CACurrentMediaTime()
        if wall - r.lastShown > 0.25 {
            r.lastShown = wall
            needsFullComposite = true
            frame(view, now: r.epoch + r.clock, present: true, waitForSlot: true)
        }
        onRedrawProgress?(r.progress)
    }

    private func finishReplay() {
        guard let r = replay else { return }
        replay = nil
        r.doc.resetUndoToEnd(levels: undoStack.count)
        let now = CACurrentMediaTime()
        // Ink still wet at the end of the redraw carries on drying on the
        // live clock, from where the redraw left it.
        inkTiles.shiftClock(by: now - (r.epoch + r.clock))
        documentEpoch = now - max(r.clock, r.doc.duration) - 1
        needsFullComposite = true
        needsPresent = true
        onRedrawProgress?(nil)
    }

    // MARK: - Frame

    private func frame(_ view: MTKView, now: Double, present: Bool, waitForSlot: Bool) {
        let encodeStart = metrics == nil ? 0 : CACurrentMediaTime()
        if replay == nil { strokes.tick(now: now) }
        guard !edits.isEmpty || strokes.hasPendingDabs || needsPresent || needsFullComposite ||
                inkTiles.isActive || !fastCompositeLater.indices.isEmpty else { return }

        let timeout: DispatchTime = waitForSlot ? .now() + .milliseconds(250) : .now()
        guard inFlight.wait(timeout: timeout) == .success else { metrics?.missedSlot(); return }
        guard let cb = queue.makeCommandBuffer() else { inFlight.signal(); return }
        let fi = slot
        slot = (slot + 1) % Self.frameSlots
        inkTiles.collect(slot: fi, fineFlags: wetFlagBuffers[fi].contents().assumingMemoryBound(to: UInt8.self),
                         coarseFlags: coarseFlagBuffers[fi].contents().assumingMemoryBound(to: UInt8.self),
                         now: now)
        let sem = inFlight
        cb.addCompletedHandler { _ in sem.signal() }

        flushStrokeDabs()
        dirty.clear()
        lastCompositedTiles = 0
        var compute: MTLComputeCommandEncoder?
        func encoder() -> MTLComputeCommandEncoder {
            if let existing = compute { return existing }
            let next = cb.makeComputeCommandEncoder()!
            compute = next
            return next
        }

        // Edits may append more edits (a load starting a replay does not);
        // take the current list.
        let pending = edits
        edits.removeAll(keepingCapacity: true)
        for edit in pending {
            switch edit {
            case .undo:
                metrics?.touchdowns.removeAll()
                compute?.endEncoding()
                compute = nil
                undoLast(cb, now: now, keepRedo: true)
            case .redo:
                metrics?.touchdowns.removeAll()
                compute?.endEncoding()
                compute = nil
                redoLast(cb, now: now)
            case .surface(let next):
                // Only the paper changes; strokes, wet ink and undo remain.
                surface = next
                encodePaper(encoder())
                needsFullComposite = true
            case .dryTime(let seconds):
                dryTime = seconds
            case .clear:
                metrics?.touchdowns.removeAll()
                undoStack.forEach(recycle)
                undoStack.removeAll()
                dropRedo()
                encodeClear(encoder())
                inkTiles.reset()
                oilTiles.clear()
                solubleTiles.clear()
                contentBlocks.clear()
                needsFullComposite = true
            case .load(let doc):
                // A new canvas for the document: size, paper, empty layers,
                // then its strokes are redrawn on the following refreshes.
                metrics?.touchdowns.removeAll()
                compute?.endEncoding()
                compute = nil
                document = doc
                surface = SurfaceKind(rawValue: doc.surface) ?? .flat
                dryTime = doc.dryTime
                let size = doc.canvasSize
                if size.width != canvasWidth || size.height != canvasHeight {
                    allocateCanvas(width: size.width, height: size.height)
                }
                undoStack.forEach(recycle)
                undoStack.removeAll()
                dropRedo()
                encodePaper(encoder())
                encodeClear(encoder())
                inkTiles.reset()
                oilTiles.clear()
                solubleTiles.clear()
                contentBlocks.clear()
                movePaper = nil; moveMarks = nil; moveShift = nil
                viewZoom = 1
                viewShift = SIMD2<Float>(0, 0)
                needsFullComposite = true
                startReplay(doc)
            case .restore(let doc, let snap):
                // As .load, then the saved canvas instead of a redraw.
                metrics?.touchdowns.removeAll()
                compute?.endEncoding()
                compute = nil
                document = doc
                surface = SurfaceKind(rawValue: snap.surface) ?? .flat
                dryTime = doc.currentDryTime
                let size = doc.canvasSize
                if size.width != canvasWidth || size.height != canvasHeight {
                    allocateCanvas(width: size.width, height: size.height)
                }
                undoStack.forEach(recycle)
                undoStack.removeAll()
                dropRedo()
                encodePaper(encoder())
                encodeClear(encoder())
                compute?.endEncoding()
                compute = nil
                inkTiles.reset()
                oilTiles.clear()
                solubleTiles.clear()
                contentBlocks.clear()
                movePaper = nil; moveMarks = nil; moveShift = nil
                viewZoom = 1
                viewShift = SIMD2<Float>(0, 0)
                needsFullComposite = true
                needsPresent = true
                if encodeRestore(cb, snap, now: now) {
                    doc.clearUndo()
                    documentEpoch = CACurrentMediaTime() - max(doc.elapsed, doc.duration) - 1
                    onRedrawProgress?(nil)
                } else {
                    // Could not be copied in: redraw the strokes instead.
                    startReplay(doc)
                    if replay == nil { onRedrawProgress?(nil) }
                }
            case .snapshot(let completion):
                compute?.endEncoding()
                compute = nil
                encodeSnapshot(cb, completion: completion)
            case .export(let transparent, let completion):
                encodeExport(cb, compute: &compute, transparent: transparent, completion: completion)
            case .thumbnail(let maxSide, let completion):
                compute?.endEncoding()
                compute = nil
                encodeThumbnail(cb, maxSide: maxSide, completion: completion)
            case .paperSwatch(let width, let height, let completion):
                compute?.endEncoding()
                compute = nil
                encodePaperSwatch(cb, width: width, height: height, completion: completion)
            case .pick(let center, let radius, let completion):
                compute?.endEncoding()
                compute = nil
                encodePick(cb, center: center, radius: radius, completion: completion)
            case .region(let origin, let side, let completion):
                compute?.endEncoding()
                compute = nil
                encodeRegion(cb, origin: origin, side: side, completion: completion)
            case .pickPaint(let center, let radius, let completion):
                compute?.endEncoding()
                compute = nil
                encodePaintPick(cb, center: center, radius: radius, completion: completion)
            case .moveBegin:
                compute?.endEncoding()
                compute = nil
                encodeMovePreview(cb)
                needsPresent = true
            case .moveCancel:
                endMovePreview()
            case .move(let d):
                metrics?.touchdowns.removeAll()
                encodeMove(cb, compute: &compute, by: d, now: now)
                // The moved canvas is composited below, before this refresh
                // presents, so the preview gives way without a flash.
                endMovePreview()
            case .lift(let p, let completion):
                metrics?.touchdowns.removeAll()
                encodeLift(cb, compute: &compute, piece: p, completion: completion)
            case .pieceImage(let p, let image):
                encodePieceImage(encoder(), piece: p, image: image)
            case .pieceRaster(let p, let completion):
                compute?.endEncoding()
                compute = nil
                encodePieceRaster(cb, piece: p, completion: completion)
            case .tear(let p, let tex, let a, let b, let scale):
                encodeTear(encoder(), piece: p, into: tex, from: a, to: b, scale: scale)
            case .place(let p, let pose, let torn):
                metrics?.touchdowns.removeAll()
                encodePlace(cb, compute: &compute, piece: p, at: pose, torn: torn)
            case .placeMasked(let p, let pose, let mask):
                encodePlace(cb, compute: &compute, piece: p, at: pose, torn: false, mask: mask)
            case .stamp(let press, let face):
                metrics?.touchdowns.removeAll()
                encodeStamp(cb, compute: &compute, press, face: face)
            case .pieceAbort(let p):
                encodePieceAbort(cb, compute: &compute, piece: p, now: now)
            case .dry:
                // Dry writes only possible wet oil/ink. Snapshot and bake the
                // same domain; fibre moisture lives on the coarse grid.
                for tile in inkTiles.candidates { oilTiles.insert(tile) }
                let tiles = oilTiles.indices
                // A level even when nothing is wet, so Undo here and in the
                // document stay one to one.
                openUndoLevel()
                if !tiles.isEmpty {
                    markBlocks(for: tiles)
                    saveBlocks(cb: cb, compute: &compute)
                    encodeDryAll(encoder(), tiles: tiles)
                    for tile in tiles { grid.addHalo(around: tile, to: &dirty) }
                }
                encodeCoarseClear(encoder())
                inkTiles.reset()
                oilTiles.clear()
            case .stroke(let segment):
                if let start = segment.touchdown {
                    openUndoLevel()
                    metrics?.touchdowns.append(start)
                }
                pendingBlocks.clear()
                // An ink brush may also drag wet paint with the oil footprint.
                let kinds: [ToolKind] = segment.tool.kind == .ink ? [.ink, .oil] : [segment.tool.kind]
                for d in segment.dabs {
                    for kind in kinds {
                        let r = grid.contact(d, kind: kind, radius: segment.tool.canvasRadius,
                                                 pencilHardness: segment.tool.pencilReach)
                        blockGrid.forEachTile(r) { pendingBlocks.insert($0) }
                    }
                }
                for b in pendingBlocks.indices { contentBlocks.insert(b) }
                saveBlocks(cb: cb, compute: &compute)
                if !segment.dabs.isEmpty { encodeSegment(segment, enc: encoder(), now: now) }
            }
        }

        // Ink: fine + coarse passes over the scheduled tiles.
        let plan = inkTiles.plan(now: now, slot: fi)
        if !plan.isEmpty {
            markBlocks(for: plan.fine)
            saveBlocks(cb: cb, compute: &compute)
            // Spreading ink can reach blocks no stroke touched.
            for b in pendingBlocks.indices { contentBlocks.insert(b) }
            encodeInk(encoder(), plan: plan, slot: fi, now: now)
        }
        lastSimulatedTiles = plan.fine.count

        // Composite: direct edits, tiles stepped at full rate (skipped if
        // the fine pass found them dry and unchanged), and a slice of the
        // settled tiles stepped on the last slow step. A redraw composites
        // only when it shows its progress (then the whole canvas).
        composed.clear()
        var entries: [SIMD2<UInt32>] = []
        if replay != nil && !present {
            fastCompositeLater.clear()
        } else if needsFullComposite {
            for t in 0..<grid.count { entries.append(SIMD2(grid.packed(t), 0)) }
            fastCompositeLater.clear()
        } else {
            for t in dirty.indices {
                composed.insert(t)
                entries.append(SIMD2(grid.packed(t), 0))
            }
            if !plan.fast.isEmpty { fastCompositeDue.toggle() }
            if fastCompositeDue {
                for (i, t) in plan.fast.enumerated() where !composed.contains(t) {
                    composed.insert(t)
                    entries.append(SIMD2(grid.packed(t), UInt32(i + 1)))
                }
                for t in fastCompositeLater.indices where !composed.contains(t) {
                    composed.insert(t)
                    entries.append(SIMD2(grid.packed(t), 0))
                }
                fastCompositeLater.clear()
            } else {
                for t in plan.fast where !composed.contains(t) { fastCompositeLater.insert(t) }
            }
            for t in inkTiles.slowCompositeSlice(refreshesPerSlowStep: 6) where !composed.contains(t) {
                composed.insert(t)
                entries.append(SIMD2(grid.packed(t), 0))
            }
        }
        if !entries.isEmpty {
            encodeComposite(encoder(), slot: fi, entries: entries)
            needsFullComposite = false
            needsPresent = true
        }
        compute?.endEncoding()

        // Present when dirty. Retry on the next refresh if the drawable is unavailable.
        if present && needsPresent && !offscreen {
            if let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
               let pipe = displayPipeline,
               let re = cb.makeRenderCommandEncoder(descriptor: rpd) {
                let m = displayMapping()
                let preview = moveShift.flatMap { s in movePaper.flatMap { p in moveMarks.map { (s, p, $0) } } }
                var du = SplatDisplayUniforms()
                du.canvasSize = SIMD2<Float>(Float(canvasWidth), Float(canvasHeight))
                du.offset = m.offset
                du.scale = m.scale
                du.moving = preview == nil ? 0 : 1
                du.shift = preview?.0 ?? SIMD2<Float>(0, 0)
                du.fold = showsFold ? 1 : 0
                du.radius = cornerRadius
                if backdrop == nil { du.frame = displayFrame() }
                if viewTurn != 0 {
                    du.turn = SIMD2<Float>(cos(viewTurn), sin(viewTurn))
                    du.turnPivot = turnPivot()
                }
                if let w = well {
                    du.well = w.box
                    du.wellRadius = max(w.radius, 0.5)
                }
                let floating = piece.flatMap { p in emptyPiece.map { (p, $0) } }
                if let g = guide {
                    let G = pieceUniforms(g)
                    du.guide = 1
                    du.guideCenter = G.center
                    du.guideAxisX = G.axisX
                    du.guideAxisY = G.axisY
                    du.guideSize = G.size
                    du.guideOpacity = guideOpacity
                    if let t = guideTint { du.guideTint = SIMD4<Float>(Renderer.linear(t), 1) }
                }
                if let f = floating {
                    let P = pieceUniforms(f.0, styled: true)
                    du.floating = 1
                    du.pieceCenter = P.center
                    du.pieceAxisX = P.axisX
                    du.pieceAxisY = P.axisY
                    du.pieceSize = P.size
                    du.pieceTint = P.tint
                    du.pieceHue = P.hue
                    du.pieceStepX = P.stepX
                    du.pieceStepY = P.stepY
                    du.pieceWarp = P.warp
                    du.pieceGrid = P.grid
                    du.pieceJitter = P.jitter
                    du.pieceJitterReach = P.jitterReach
                }
                re.setRenderPipelineState(pipe)
                re.setFragmentBytes(&du, length: MemoryLayout<SplatDisplayUniforms>.stride, index: 0)
                let warp = pieceWarp(floating?.0, styled: true)
                warp.withUnsafeBytes { b in
                    re.setFragmentBytes(b.baseAddress!, length: MemoryLayout<SplatPieceWarp>.size, index: 1)
                }
                re.setFragmentTexture(display, index: 0)
                re.setFragmentTexture(preview?.1 ?? display, index: 1)
                re.setFragmentTexture(preview?.2 ?? display, index: 2)
                // Textures 3 to 6 are read only while a piece floats; the
                // empty piece stands in for an image's missing layers.
                let empty = floating?.1 ?? display!
                re.setFragmentTexture(floating?.0.base ?? empty, index: 3)
                re.setFragmentTexture(floating?.0.surf ?? empty, index: 4)
                re.setFragmentTexture(floating?.0.stain ?? empty, index: 5)
                re.setFragmentTexture(floating?.0.lead ?? empty, index: 6)
                re.setFragmentTexture(backdrop ?? display, index: 7)
                re.setFragmentTexture(floating?.0.tear ?? untorn, index: 8)
                re.setFragmentTexture(guide?.base ?? empty, index: 9)
                re.setFragmentTexture(guide?.tear ?? untorn, index: 10)
                re.setFragmentTexture(floating?.0.oil ?? empty, index: 11)
                // While moving in a layered scrap, the layers over the open
                // one stay on top of the dragged marks.
                let layers = preview == nil ? nil : shownLayers
                re.setFragmentTexture(layers?.over ?? display, index: 12)
                du.layers = layers == nil ? 0 : 1
                re.setFragmentBytes(&du, length: MemoryLayout<SplatDisplayUniforms>.stride, index: 0)
                du.backdrop = backdrop == nil ? 0 : 1
                if backdrop != nil {
                    re.setFragmentBytes(&du, length: MemoryLayout<SplatDisplayUniforms>.stride, index: 0)
                }
                re.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                re.endEncoding()
                metrics?.presenting(drawable)
                cb.present(drawable)
                needsPresent = false
            }
        }
        metrics?.encoded(cb, since: encodeStart, bytes: device.currentAllocatedSize)
        willCommit?(cb)
        cb.commit()
    }

    // MARK: - Dry time

    /// Seconds until the film of a typical ink stroke (radius 15, load 70%,
    /// water 50%, 100 px long) has gone, by drying multiplier k
    /// (SplatSurfaceDrying), measured in the harness for each paper.
    private static let dryingK: [Float] = [10, 4, 2, 1, 0.5, 0.25, 0.12, 0.05, 0.02, 0.01]
    private static let dryingSeconds: [SurfaceKind.Texture: [Float]] = [
        .flat:       [0.8, 1.8, 3.1, 5.4, 10.5, 17.4, 32.6, 72.9, 162.8, 288.4],
        .graph:      [0.6, 1.3, 2.3, 3.8, 6.8, 11.8, 21.0, 25.2, 59.2, 115.3],
        .dot:        [0.6, 1.3, 2.3, 3.8, 6.8, 11.8, 21.0, 25.2, 59.2, 115.3],
        .watercolor: [0.6, 1.2, 2.1, 3.7, 6.9, 11.4, 22.1, 49.5, 123.1, 227.9],
    ]

    /// Natural dry time of a typical stroke on this paper, in seconds.
    static func naturalDryTime(paper: SurfaceKind.Texture) -> Float {
        dryingSeconds[paper]?[3] ?? 5
    }

    /// The drying multiplier that makes a typical stroke on `paper` stay
    /// wet for `seconds` (log-log interpolation in the measured table).
    static func dryingMultiplier(seconds: Float, paper: SurfaceKind.Texture) -> Float {
        guard let table = dryingSeconds[paper] else { return 1 }
        let t = log(max(seconds, 0.05))
        var i = 0
        while i < table.count - 2 && t > log(table[i + 1]) { i += 1 }
        let t0 = log(table[i]), t1 = log(table[i + 1])
        let f = (t - t0) / max(t1 - t0, 1e-4)
        let k = exp(log(dryingK[i]) + f * (log(dryingK[i + 1]) - log(dryingK[i])))
        return min(max(k, 0.002), 20)
    }

    /// Drying sped up so ink stays wet about as long at any canvas
    /// density and in a magnified crop as on a 1x canvas. Without it the
    /// same strokes stayed wet 10-30% longer at 2x to 3x (Resize) and up
    /// to about twice as long magnified 2x to 4x (Crop), so strokes that
    /// met dry ink when they were drawn met wet ink in the redraw. Fitted
    /// in the harness on two test drawings (a single stroke and a page of
    /// strokes): redrawn or cropped at 2x and 3x, they now stay wet 18%
    /// shorter to 28% longer than at 1x. `run.cpp` applies the same factor.
    static func redrawDryingFactor(density: Float, magnification: Float) -> Float {
        let d = max(density, 0.01)
        let m = max(magnification, 1)
        return powf(d, d >= 1 ? 0.2 : 0.12) * powf(min(m, 4), 0.6)
    }

    // MARK: - Uniforms

    private func uniforms(tool t: ToolState? = nil) -> SplatUniforms {
        var u = SplatUniforms()
        u.canvasSize = SIMD2<Int32>(Int32(canvasWidth), Int32(canvasHeight))
        u.surfaceKind = surface.kind32
        u.patternFade = surface.patternFade
        u.dt = 1.0 / 120.0
        // Paper and the physical scale of the paint follow the canvas's
        // paper density (stroke geometry is already in canvas pixels).
        u.pxPerMM = 264.0 / 25.4 * document.density
        u.seed = Float.random(in: 0..<1)
        u.coarseW = Int32(coarseW)
        u.coarseH = Int32(coarseH)
        let L = simd_normalize(SIMD3<Float>(-0.45, -0.55, 0.70))
        u.light = SIMD4<Float>(L, 0)
        u.surface = SplatDefaultSurface(surface.kind32)
        var k = Renderer.redrawDryingFactor(density: document.density, magnification: document.magnification)
        if let seconds = dryTime { k *= Renderer.dryingMultiplier(seconds: seconds, paper: surface.texture) }
        // The mixing tray: nothing evaporates or soaks in, so its ink
        // stays wet and can be worked again at any time.
        if neverDries { k = 0 }
        if k != 1 { u.surface = SplatSurfaceDrying(u.surface, k) }
        // And what does lodge there, the brush works loose again.
        if neverDries { u.surface.tray = 1 }
        u.surface.resScale = document.density
        u.paperOrigin = document.paperOrigin * document.density
        u.tool = (t ?? tool).params
        // The mixing tray's ink is neat: full strength, flowing as freely
        // as its water says.
        if neverDries && u.tool.kind == Int32(SPLAT_TOOL_INK) && u.tool.erase < 0.5 { u.tool.neat = 1 }
        return u
    }

    private func setUniforms(_ enc: MTLComputeCommandEncoder, _ u: SplatUniforms) {
        var u = u
        enc.setBytes(&u, length: MemoryLayout<SplatUniforms>.stride, index: Int(BUF_UNIFORMS))
    }

    private func dispatchRect(_ enc: MTLComputeCommandEncoder, _ name: String, width: Int, height: Int) {
        guard width > 0, height > 0, let p = kernels[name] else { return }
        enc.setComputePipelineState(p)
        // Register-heavy kernels (the spectral paint mixing) may allow fewer
        // than 256 threads per threadgroup; size the group from the pipeline.
        let w = max(p.threadExecutionWidth, 1)
        let h = max(1, min(16, p.maxTotalThreadsPerThreadgroup / w))
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    /// As dispatchTiles, for a kernel that may allow fewer threads than a
    /// tile has pixels: each tile takes groups of a few full rows (the
    /// kernel offsets its rows by the group's y).
    private func dispatchTileRows(_ enc: MTLComputeCommandEncoder, _ name: String, count: Int) {
        guard count > 0, let p = kernels[name] else { return }
        let side = Int(SPLAT_TILE_SIZE)
        var rows = side
        while rows > 1 && side * rows > p.maxTotalThreadsPerThreadgroup { rows /= 2 }
        enc.setComputePipelineState(p)
        enc.dispatchThreadgroups(MTLSize(width: count, height: side / rows, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: side, height: rows, depth: 1))
    }

    private func dispatchTiles(_ enc: MTLComputeCommandEncoder, _ name: String, count: Int) {
        guard count > 0, let p = kernels[name] else { return }
        enc.setComputePipelineState(p)
        enc.dispatchThreadgroups(MTLSize(width: count, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: Int(SPLAT_TILE_SIZE),
                                                                height: Int(SPLAT_TILE_SIZE), depth: 1))
    }

    // MARK: - Clear / dry

    /// Paper for the current surface, fine and coarse.
    private func encodePaper(_ enc: MTLComputeCommandEncoder) {
        setUniforms(enc, uniforms())
        enc.setTexture(paper, index: Int(TEX_PAPER))
        dispatchRect(enc, "k_paperInit", width: canvasWidth, height: canvasHeight)
        enc.setTexture(cPaper, index: Int(TEX_CPAPER))
        dispatchRect(enc, "k_coarsePaper", width: coarseW, height: coarseH)
    }

    /// Empty every layer above the paper.
    private func encodeClear(_ enc: MTLComputeCommandEncoder) {
        setUniforms(enc, uniforms())
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(ink, index: Int(TEX_INK))
        enc.setTexture(inkNext, index: Int(TEX_INK_NEXT))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        enc.setTexture(lead, index: Int(TEX_LEAD))
        enc.setTexture(soluble, index: Int(TEX_SOLUBLE))
        dispatchRect(enc, "k_canvasClear", width: canvasWidth, height: canvasHeight)
        encodeCoarseClear(enc)
    }

    private func encodeCoarseClear(_ enc: MTLComputeCommandEncoder) {
        setUniforms(enc, uniforms())
        enc.setTexture(cWater, index: Int(TEX_CWATER))
        enc.setTexture(cField, index: Int(TEX_CFIELD))
        enc.setTexture(cFieldNext, index: Int(TEX_CFIELD_NEXT))
        dispatchRect(enc, "k_coarseClear", width: coarseW, height: coarseH)
    }

    /// `inkOnly`: wet paint stays wet (SPLAT_DRY_INK_ONLY).
    private func encodeDryAll(_ enc: MTLComputeCommandEncoder, tiles: [Int], inkOnly: Bool = false) {
        var u = uniforms()
        u.flags = Int32(inkOnly ? SPLAT_DRY_INK_ONLY : SPLAT_DRY_ALL)
        setUniforms(enc, u)
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(ink, index: Int(TEX_INK))
        enc.setTexture(inkNext, index: Int(TEX_INK_NEXT))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        enc.setTexture(lead, index: Int(TEX_LEAD))
        upload(tiles.map { grid.packed($0) }, to: enc, index: Int(BUF_TILES))
        dispatchTiles(enc, "k_dryAll", count: tiles.count)
    }

    // MARK: - Tools

    private func toSplat(_ d: Dab) -> SplatDab {
        var s = SplatDab()
        s.pos = d.pos
        s.dir = d.dir
        s.azimuth = d.azimuth
        s.pressure = d.pressure
        s.altitude = d.altitude
        s.dt = d.dt
        s.ds = d.ds
        s.speed = d.speed
        s.reservoir = d.reservoir
        s.seed = d.seed
        s.strokeTime = d.strokeTime
        s.travel = d.travel
        return s
    }

    private func encodeSegment(_ seg: Segment, enc: MTLComputeCommandEncoder, now: Double) {
        var seg = seg
        // The mixing tray: the brush lays the colour it has taken on.
        if let m = mixColor, seg.tool.kind != .sponge { seg.tool.color = m }
        let t = seg.tool

        if seg.begins && t.kind != .pencil && !t.erases {
            // Fresh brush: oil loaded with the current colour; the ink brush
            // with no paint and its tip full of its own ink (or water); the
            // sponge clean.
            // Load: full at the start of a stroke; a redraw continuing part of
            // a stroke starts with the load the brush had there.
            var loaded = t
            let reservoir = seg.dabs.first?.reservoir ?? 1
            if t.kind == .oil { loaded.load = t.load * min(1, reservoir / max(t.load, 0.05)) }
            var u = uniforms(tool: loaded)
            u.dab.seed = t.seed
            u.dab.reservoir = reservoir
            u.flags = exchangeMode(t.kind)
            setUniforms(enc, u)
            enc.setTexture(brushA, index: Int(TEX_BRUSH_OUT))
            enc.setTexture(brushInkA, index: Int(TEX_BRUSH_INK_OUT))
            enc.setTexture(brushLeadA, index: Int(TEX_BRUSH_LEAD_OUT))
            dispatchRect(enc, "k_oilBrushLoad", width: Int(SPLAT_BRUSH_RES), height: Int(SPLAT_BRUSH_RES))
            oilStrokeCarriesInk = false
            inkStrokeMixes = false
            spongeCarriesPaint = false
            if t.kind == .ink { inkTiles.snapshotTracked(into: &inkStrokeOrigin) }
        }
        guard !seg.dabs.isEmpty else { return }

        if t.erases {
            // The eraser ends trade nothing with a brush: the pencil and ink
            // kernels take away in place, the solvent lifts paint.
            if t.kind == .oil {
                encodeSolvent(seg.dabs, tool: t, enc: enc)
            } else {
                encodeDabTiles(seg, enc: enc, now: now)
            }
            return
        }

        switch t.kind {
        case .pencil:
            encodeDabTiles(seg, enc: enc, now: now)
            if t.soluble {
                for d in seg.dabs {
                    grid.forEachTile(grid.contact(d, kind: .pencil, radius: t.canvasRadius, pencilHardness: t.pencilReach)) { solubleTiles.insert($0) }
                }
            }

        case .ink:
            // The brush lays its own ink (the decal). Once it reaches ink or
            // paint that was there before the stroke, or soluble pencil, its tip also mixes
            // with wet ink (a clean wet brush blends) and drags wet paint,
            // for the rest of the stroke.
            encodeDabTiles(seg, enc: enc, now: now)
            let mixing = seg.dabs.filter { d in
                if !inkStrokeMixes {
                    grid.forEachTile(grid.contact(d, kind: .oil, radius: t.canvasRadius)) {
                        if inkStrokeOrigin.contains($0) || oilTiles.contains($0) || solubleTiles.contains($0) {
                            inkStrokeMixes = true
                        }
                    }
                }
                return inkStrokeMixes
            }
            if !mixing.isEmpty {
                encodeBrushExchange(mixing, tool: t, mode: Int32(SPLAT_EXCHANGE_INK), enc: enc, now: now)
            }

        case .oil:
            encodeBrushExchange(seg.dabs, tool: t, mode: Int32(SPLAT_EXCHANGE_OIL), enc: enc, now: now)

        case .sponge:
            // k_inkDeposit drinks the wet ink under it (U.tool.kind); the
            // exchange then smears wet ink and paint and smudges pencil.
            encodeDabTiles(seg, enc: enc, now: now)
            encodeBrushExchange(seg.dabs, tool: t, mode: Int32(SPLAT_EXCHANGE_SPONGE), enc: enc, now: now)
        }
    }

    // Solvent on the oil brush: each dab lifts paint from what the last left.
    private func encodeSolvent(_ dabs: [Dab], tool t: ToolState, enc: MTLComputeCommandEncoder) {
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        for d in dabs {
            let r = grid.contact(d, kind: .oil, radius: t.canvasRadius)
            if r.isEmpty { continue }
            var u = uniforms(tool: t)
            u.dab = toSplat(d)
            u.rectOrigin = SIMD2<Int32>(Int32(r.x0), Int32(r.y0))
            u.rectSize = SIMD2<Int32>(Int32(r.width), Int32(r.height))
            setUniforms(enc, u)
            dispatchRect(enc, "k_solvent", width: r.width, height: r.height)
            grid.forEachTile(r, margin: 1) { dirty.insert($0) }
        }
    }

    private func exchangeMode(_ kind: ToolKind) -> Int32 {
        switch kind {
        case .ink: return Int32(SPLAT_EXCHANGE_INK)
        case .sponge: return Int32(SPLAT_EXCHANGE_SPONGE)
        default: return Int32(SPLAT_EXCHANGE_OIL)
        }
    }

    // Sequential: each dab trades paint (and wet ink) with the result of the last.
    private func encodeBrushExchange(_ dabs: [Dab], tool t: ToolState, mode: Int32,
                                     enc: MTLComputeCommandEncoder, now: Double) {
        let oilMode = mode == Int32(SPLAT_EXCHANGE_OIL)
        let spongeMode = mode == Int32(SPLAT_EXCHANGE_SPONGE)
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(ink, index: Int(TEX_INK))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        enc.setTexture(lead, index: Int(TEX_LEAD))
        enc.setTexture(cField, index: Int(TEX_CFIELD))
        enc.setTexture(soluble, index: Int(TEX_SOLUBLE))
        for d in dabs {
            var u = uniforms(tool: t)
            u.flags = mode
            u.dab = toSplat(d)
            let r = grid.contact(d, kind: .oil, radius: t.canvasRadius)
            u.rectOrigin = SIMD2<Int32>(Int32(r.x0), Int32(r.y0))
            u.rectSize = SIMD2<Int32>(Int32(max(r.width, 0)), Int32(max(r.height, 0)))
            setUniforms(enc, u)

            enc.setTexture(brushA, index: Int(TEX_BRUSH_IN))
            enc.setTexture(brushB, index: Int(TEX_BRUSH_OUT))
            enc.setTexture(brushInkA, index: Int(TEX_BRUSH_INK_IN))
            enc.setTexture(brushInkB, index: Int(TEX_BRUSH_INK_OUT))
            enc.setTexture(brushLeadA, index: Int(TEX_BRUSH_LEAD_IN))
            enc.setTexture(brushLeadB, index: Int(TEX_BRUSH_LEAD_OUT))
            dispatchRect(enc, "k_oilBrush", width: Int(SPLAT_BRUSH_RES), height: Int(SPLAT_BRUSH_RES))
            if !r.isEmpty {
                dispatchRect(enc, "k_oilCanvas", width: r.width, height: r.height)
                // The sponge lays paint only where it has picked some up.
                if spongeMode && !spongeCarriesPaint {
                    grid.forEachTile(r) { if oilTiles.contains($0) { spongeCarriesPaint = true } }
                }
                if oilMode || spongeCarriesPaint { grid.forEachTile(r) { oilTiles.insert($0) } }
                grid.forEachTile(r, margin: 1) { dirty.insert($0) }
                // Wet ink this brush moves (or carries onward) keeps flowing
                // and drying; plain paint strokes leave the ink passes idle.
                if !oilStrokeCarriesInk && inkTiles.touchesTracked(r) { oilStrokeCarriesInk = true }
                if oilStrokeCarriesInk || !oilMode { grid.forEachTile(r) { inkTiles.markFresh($0, now: now) } }
            }
            swap(&brushA, &brushB)
            swap(&brushInkA, &brushInkB)
            swap(&brushLeadA, &brushLeadB)
        }
    }

    private func encodeDabTiles(_ seg: Segment, enc: MTLComputeCommandEncoder, now: Double) {
        let t = seg.tool
        // The sponge works on the ink layer through the same kernel.
        let isInk = t.kind == .ink || t.kind == .sponge
        setUniforms(enc, uniforms(tool: t))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        if isInk {
            enc.setTexture(ink, index: Int(TEX_INK))
            enc.setTexture(stain, index: Int(TEX_STAIN))
            enc.setTexture(lead, index: Int(TEX_LEAD))
            enc.setTexture(cField, index: Int(TEX_CFIELD))   // .a: puddle stir
        } else {
            enc.setTexture(oil, index: Int(TEX_OIL))
            enc.setTexture(surf, index: Int(TEX_SURF))
            enc.setTexture(lead, index: Int(TEX_LEAD))
            enc.setTexture(soluble, index: Int(TEX_SOLUBLE))
        }

        var dabs: [SplatDab] = []
        var bins: [SIMD2<UInt32>] = []
        // Each bit selects one dab for this 16x16 tile. The shader visits
        // set bits from low to high so wet deposition sees earlier dabs.
        let batchSize = UInt32.bitWidth
        for start in stride(from: 0, to: seg.dabs.count, by: batchSize) {
            dabs.removeAll(keepingCapacity: true)
            bins.removeAll(keepingCapacity: true)
            for d in seg.dabs[start..<min(start + batchSize, seg.dabs.count)] {
                let bit = UInt32(1) << dabs.count
                let r = grid.contact(d, kind: t.kind, radius: t.canvasRadius, pencilHardness: t.pencilReach)
                dabs.append(toSplat(d))
                grid.forEachTile(r) { dabBins.insert(tile: $0, bit: bit) }
                grid.forEachTile(r, margin: 1) { dirty.insert($0) }
            }
            dabBins.drain { tile, mask in
                // Bit 31: the tile was wet when this ink stroke began, so
                // ink laid here may stir the puddle (k_inkDeposit).
                let stirs: UInt32 = t.kind == .ink && !t.erases && inkStrokeOrigin.contains(tile) ? 0x8000_0000 : 0
                bins.append(SIMD2<UInt32>(grid.packed(tile) | stirs, mask))
                if isInk { inkTiles.markFresh(tile, now: now) }
            }
            guard !bins.isEmpty else { continue }
            upload(dabs, to: enc, index: Int(BUF_DABS))
            upload(bins, to: enc, index: Int(BUF_TILES))
            dispatchTiles(enc, isInk ? "k_inkDeposit" : "k_pencil", count: bins.count)
        }
    }

    // Small arguments are copied into the encoder. A long sweep or a
    // canvas-wide Dry can exceed Metal's 4 KiB inline argument limit.
    private func upload<T>(_ values: [T], to enc: MTLComputeCommandEncoder, index: Int) {
        values.withUnsafeBytes { bytes in
            if bytes.count <= 4096 {
                enc.setBytes(bytes.baseAddress!, length: bytes.count, index: index)
            } else {
                let buffer = device.makeBuffer(length: bytes.count, options: .storageModeShared)!
                buffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
                enc.setBuffer(buffer, offset: 0, index: index)
            }
        }
    }

    // MARK: - Ink simulation

    private func encodeInk(_ enc: MTLComputeCommandEncoder, plan: InkScheduler.Plan, slot fi: Int, now: Double) {
        // Per-tile timestep for this pass; tiles absent from it are walls.
        let dtTable = tileDtBuffers[fi].contents().assumingMemoryBound(to: Float.self)
        for t in tileDtWritten[fi] { dtTable[t] = 0 }
        tileDtWritten[fi].removeAll(keepingCapacity: true)
        for (t, d) in zip(plan.fine, plan.fineDt) { dtTable[t] = d; tileDtWritten[fi].append(t) }
        for (t, d) in zip(plan.coarseOnly, plan.coarseOnlyDt) { dtTable[t] = d; tileDtWritten[fi].append(t) }

        let fineList = fineListBuffers[fi].contents().assumingMemoryBound(to: UInt32.self)
        for (i, t) in plan.fine.enumerated() { fineList[i] = grid.packed(t) }
        // Bit 31: the fine pass ran on this tile, so its absorbed water is new.
        let coarseList = coarseListBuffers[fi].contents().assumingMemoryBound(to: UInt32.self)
        var coarseCount = 0
        for t in plan.fine { coarseList[coarseCount] = grid.packed(t) | 0x8000_0000; coarseCount += 1 }
        for t in plan.coarseOnly { coarseList[coarseCount] = grid.packed(t); coarseCount += 1 }

        // Eddies in standing water follow the document's clock, so a
        // redraw stirs the ink as it was stirred when it was painted.
        var u = uniforms()
        u.time = Float(replay.map { now - $0.epoch } ?? documentTime(now))
        setUniforms(enc, u)
        enc.setBuffer(tileDtBuffers[fi], offset: 0, index: Int(BUF_TILE_DT))
        if !plan.fine.isEmpty {
            enc.setBuffer(fineListBuffers[fi], offset: 0, index: Int(BUF_TILES))
            enc.setBuffer(wetFlagBuffers[fi], offset: 0, index: Int(BUF_WET_FLAGS))
            enc.setTexture(paper, index: Int(TEX_PAPER))
            enc.setTexture(surf, index: Int(TEX_SURF))
            enc.setTexture(oil, index: Int(TEX_OIL))
            enc.setTexture(ink, index: Int(TEX_INK))
            enc.setTexture(inkNext, index: Int(TEX_INK_NEXT))
            enc.setTexture(cField, index: Int(TEX_CFIELD))
            enc.setTexture(cWater, index: Int(TEX_CWATER))
            enc.setTexture(stain, index: Int(TEX_STAIN))
            enc.setTexture(cPaper, index: Int(TEX_CPAPER))
            enc.setTexture(lead, index: Int(TEX_LEAD))
            enc.setTexture(soluble, index: Int(TEX_SOLUBLE))
            dispatchTiles(enc, "k_inkFine", count: plan.fine.count)
            dispatchTiles(enc, "k_inkCopy", count: plan.fine.count)
        }
        enc.setBuffer(coarseListBuffers[fi], offset: 0, index: Int(BUF_TILES))
        enc.setBuffer(coarseFlagBuffers[fi], offset: 0, index: Int(BUF_WET_FLAGS))
        enc.setTexture(cWater, index: Int(TEX_CWATER))
        enc.setTexture(cPaper, index: Int(TEX_CPAPER))
        enc.setTexture(cField, index: Int(TEX_CFIELD))
        enc.setTexture(cFieldNext, index: Int(TEX_CFIELD_NEXT))
        dispatchCoarse(enc, "k_inkCoarse", count: coarseCount)
        dispatchCoarse(enc, "k_coarseCopy", count: coarseCount)
    }

    /// One 4 x 4 threadgroup per listed tile: its coarse ink cells.
    private func dispatchCoarse(_ enc: MTLComputeCommandEncoder, _ name: String, count: Int) {
        guard count > 0, let p = kernels[name] else { return }
        let side = Int(SPLAT_TILE_SIZE / SPLAT_INK_COARSE)
        enc.setComputePipelineState(p)
        enc.dispatchThreadgroups(MTLSize(width: count, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: side, height: side, depth: 1))
    }

    // MARK: - Composite

    private func encodeComposite(_ enc: MTLComputeCommandEncoder, slot fi: Int, entries: [SIMD2<UInt32>]) {
        let list = compositeListBuffers[fi].contents().assumingMemoryBound(to: SIMD2<UInt32>.self)
        for (i, e) in entries.enumerated() { list[i] = e }
        lastCompositedTiles = entries.count
        var u = uniforms()
        u.tileCount = Int32(entries.count)
        // Over a backdrop: the marks alone, on white, alpha = cover.
        if backdrop != nil { u.flags = Int32(SPLAT_COMPOSITE_CLEAR) }
        let layers = backdrop == nil ? shownLayers : nil
        if layers != nil {
            u.flags = Int32(SPLAT_COMPOSITE_VIEW | SPLAT_COMPOSITE_LAYERS)
            u.layerOpacity = layerOpacity
        }
        setUniforms(enc, u)
        enc.setBuffer(compositeListBuffers[fi], offset: 0, index: Int(BUF_TILES))
        enc.setBuffer(wetFlagBuffers[fi], offset: 0, index: Int(BUF_WET_FLAGS))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(ink, index: Int(TEX_INK))
        enc.setTexture(cField, index: Int(TEX_CFIELD))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        enc.setTexture(lead, index: Int(TEX_LEAD))
        enc.setTexture(display, index: Int(TEX_DISPLAY))
        bindLayers(enc, layers)
        dispatchTiles(enc, "k_composite", count: entries.count)
    }

    // MARK: - Export

    private func encodeExport(_ cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?,
                              transparent: Bool, completion: @escaping (Data?) -> Void) {
        let w = canvasWidth, h = canvasHeight
        if exportImage == nil { exportImage = makeTexture(.rgba8Unorm, w, h) }
        if exportList == nil { exportList = device.makeBuffer(length: grid.count * 8, options: .storageModeShared) }
        let rowBytes = w * 4
        guard let image = exportImage, let list = exportList,
              let pixels = device.makeBuffer(length: rowBytes * h, options: .storageModeShared) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        let entries = list.contents().assumingMemoryBound(to: SIMD2<UInt32>.self)
        for t in 0..<grid.count { entries[t] = SIMD2(grid.packed(t), 0) }

        let enc: MTLComputeCommandEncoder
        if let existing = compute { enc = existing } else { enc = cb.makeComputeCommandEncoder()! }
        var u = uniforms()
        u.tileCount = Int32(grid.count)
        u.flags = transparent ? Int32(SPLAT_COMPOSITE_CLEAR) : Int32(SPLAT_COMPOSITE_VIEW)
        // A layered scrap's picture with its paper is every layer, as
        // shown; transparent, the open layer alone (it is kept so).
        let layers = transparent ? nil : shownLayers
        if layers != nil {
            u.flags = Int32(SPLAT_COMPOSITE_VIEW | SPLAT_COMPOSITE_LAYERS)
            u.layerOpacity = layerOpacity
        }
        setUniforms(enc, u)
        enc.setBuffer(list, offset: 0, index: Int(BUF_TILES))
        enc.setBuffer(wetFlagBuffers[0], offset: 0, index: Int(BUF_WET_FLAGS))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(ink, index: Int(TEX_INK))
        enc.setTexture(cField, index: Int(TEX_CFIELD))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        enc.setTexture(lead, index: Int(TEX_LEAD))
        enc.setTexture(image, index: Int(TEX_DISPLAY))
        bindLayers(enc, layers)
        dispatchTiles(enc, "k_composite", count: grid.count)
        enc.endEncoding()
        compute = nil

        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: image, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: pixels, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * h)
        blit.endEncoding()
        cb.addCompletedHandler { _ in
            DispatchQueue.global(qos: .userInitiated).async {
                let data = ImageExport.encode(pixels.contents(), width: w, height: h, transparent: transparent)
                DispatchQueue.main.async { completion(data) }
            }
        }
    }

    // MARK: - Thumbnail

    private func encodeThumbnail(_ cb: MTLCommandBuffer, maxSide: Int,
                                 completion: @escaping (Data?, Int, Int) -> Void) {
        let w = canvasWidth, h = canvasHeight
        let s = min(Float(maxSide) / Float(max(w, h, 1)), 1)
        let tw = max(1, Int(Float(w) * s)), th = max(1, Int(Float(h) * s))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: tw, height: th, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        let rowBytes = tw * 4
        guard w > 0, let pipe = displayPipeline, let target = device.makeTexture(descriptor: d),
              let pixels = device.makeBuffer(length: rowBytes * th, options: .storageModeShared) else {
            DispatchQueue.main.async { completion(nil, 0, 0) }
            return
        }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let re = cb.makeRenderCommandEncoder(descriptor: rpd) else {
            DispatchQueue.main.async { completion(nil, 0, 0) }
            return
        }
        // Exactly the canvas: pixel centres map inside it at this scale.
        // Nothing moving or floating: the other fields stay zero.
        var du = SplatDisplayUniforms()
        du.canvasSize = SIMD2<Float>(Float(w), Float(h))
        du.scale = Float(tw) / Float(w)
        re.setRenderPipelineState(pipe)
        re.setFragmentBytes(&du, length: MemoryLayout<SplatDisplayUniforms>.stride, index: 0)
        // No piece: the copies' warp is all zero, but f_display reads it.
        let warp = pieceWarp(nil, styled: false)
        warp.withUnsafeBytes { b in
            re.setFragmentBytes(b.baseAddress!, length: MemoryLayout<SplatPieceWarp>.size, index: 1)
        }
        for i in 0...12 { re.setFragmentTexture(display, index: i) }
        re.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        re.endEncoding()
        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: tw, height: th, depth: 1), to: pixels, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * th)
        blit.endEncoding()
        cb.addCompletedHandler { _ in
            let data = Data(bytes: pixels.contents(), count: rowBytes * th)
            DispatchQueue.main.async { completion(data, tw, th) }
        }
    }

    // MARK: - Paper swatch

    /// The paper alone (as the move preview), composited over the tiles at
    /// the canvas's top left into a texture just that big, and read back.
    private func encodePaperSwatch(_ cb: MTLCommandBuffer, width: Int, height: Int,
                                   completion: @escaping (CGImage?) -> Void) {
        let w = min(width, canvasWidth), h = min(height, canvasHeight)
        guard w > 0, h > 0, paper != nil, !wetFlagBuffers.isEmpty else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        var tiles: [UInt32] = []
        grid.forEachTile(PixelRect(x0: 0, y0: 0, x1: w, y1: h)) { tiles.append(grid.packed($0)) }
        // Whole tiles from the corner, so every pixel written is inside.
        let side = grid.side
        let tw = min((w + side - 1) / side * side, canvasWidth)
        let th = min((h + side - 1) / side * side, canvasHeight)
        let rowBytes = tw * 4
        guard !tiles.isEmpty,
              let list = device.makeBuffer(length: tiles.count * 8, options: .storageModeShared),
              let pixels = device.makeBuffer(length: rowBytes * th, options: .storageModeShared),
              let enc = cb.makeComputeCommandEncoder() else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        let target = makeTexture(.rgba8Unorm, tw, th)
        let entries = list.contents().assumingMemoryBound(to: SIMD2<UInt32>.self)
        for (i, t) in tiles.enumerated() { entries[i] = SIMD2<UInt32>(t, 0) }
        var u = uniforms()
        u.tileCount = Int32(tiles.count)
        u.flags = Int32(SPLAT_COMPOSITE_PAPER)
        setUniforms(enc, u)
        enc.setBuffer(list, offset: 0, index: Int(BUF_TILES))
        enc.setBuffer(wetFlagBuffers[0], offset: 0, index: Int(BUF_WET_FLAGS))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(ink, index: Int(TEX_INK))
        enc.setTexture(cField, index: Int(TEX_CFIELD))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        enc.setTexture(lead, index: Int(TEX_LEAD))
        enc.setTexture(target, index: Int(TEX_DISPLAY))
        bindLayers(enc, nil)
        dispatchTiles(enc, "k_composite", count: tiles.count)
        enc.endEncoding()
        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: tw, height: th, depth: 1), to: pixels, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * th)
        blit.endEncoding()
        cb.addCompletedHandler { _ in
            // sRGB RGBA bytes, opaque; the part asked for.
            let data = Data(bytes: pixels.contents(), count: rowBytes * th)
            var image: CGImage?
            if let provider = CGDataProvider(data: data as CFData),
               let space = CGColorSpace(name: CGColorSpace.sRGB),
               let full = CGImage(width: tw, height: th, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: rowBytes, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) {
                image = full.cropping(to: CGRect(x: 0, y: 0, width: w, height: h))
            }
            DispatchQueue.main.async { completion(image) }
        }
    }

    // MARK: - Eyedropper

    private func encodePick(_ cb: MTLCommandBuffer, center: SIMD2<Int>, radius r: Int,
                            completion: @escaping (SIMD3<Float>?) -> Void) {
        let x0 = max(center.x - r, 0), y0 = max(center.y - r, 0)
        let x1 = min(center.x + r, canvasWidth - 1), y1 = min(center.y + r, canvasHeight - 1)
        let w = x1 - x0 + 1, h = y1 - y0 + 1
        // At most 49 pixels a row (radius 24): 256-byte rows suit every GPU.
        let rowBytes = 256
        guard w > 0, h > 0, let image = display,
              let pixels = device.makeBuffer(length: rowBytes * h, options: .storageModeShared),
              let blit = cb.makeBlitCommandEncoder() else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        blit.copy(from: image, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: x0, y: y0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: pixels, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * h)
        blit.endEncoding()
        cb.addCompletedHandler { _ in
            // The display texture is sRGB RGBA bytes; average in linear light.
            func linear(_ v: UInt8) -> Float {
                let c = Float(v) / 255
                return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
            }
            func encoded(_ v: Float) -> Float {
                let c = min(max(v, 0), 1)
                return c <= 0.0031308 ? c * 12.92 : 1.055 * powf(c, 1 / 2.4) - 0.055
            }
            let px = pixels.contents().assumingMemoryBound(to: UInt8.self)
            let reach = (Float(r) + 0.5) * (Float(r) + 0.5)
            var sum = SIMD3<Float>(0, 0, 0)
            var n: Float = 0
            for j in 0..<h {
                for i in 0..<w {
                    let dx = Float(x0 + i - center.x), dy = Float(y0 + j - center.y)
                    guard dx * dx + dy * dy <= reach else { continue }
                    let o = j * rowBytes + i * 4
                    sum += SIMD3<Float>(linear(px[o]), linear(px[o + 1]), linear(px[o + 2]))
                    n += 1
                }
            }
            let colour = n > 0 ? SIMD3<Float>(encoded(sum.x / n), encoded(sum.y / n), encoded(sum.z / n)) : nil
            DispatchQueue.main.async { completion(colour) }
        }
    }

    /// The paint at a spot (the mixing tray's marks over white): its
    /// colour, averaged in linear light with each pixel counting as much as
    /// there is paint on it (how much it hides the paper, or how far from
    /// white it is, for ink the paper shows through), and how much paint
    /// there is, 0...1 (0: bare; the colour is nil).
    private func encodePaintPick(_ cb: MTLCommandBuffer, center: SIMD2<Int>, radius r: Int,
                                 completion: @escaping (SIMD3<Float>?, Float) -> Void) {
        let x0 = max(center.x - r, 0), y0 = max(center.y - r, 0)
        let x1 = min(center.x + r, canvasWidth - 1), y1 = min(center.y + r, canvasHeight - 1)
        let w = x1 - x0 + 1, h = y1 - y0 + 1
        let rowBytes = 256
        guard w > 0, h > 0, w * 4 <= rowBytes, let image = display,
              let pixels = device.makeBuffer(length: rowBytes * h, options: .storageModeShared),
              let blit = cb.makeBlitCommandEncoder() else {
            DispatchQueue.main.async { completion(nil, 0) }
            return
        }
        blit.copy(from: image, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: x0, y: y0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: pixels, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * h)
        blit.endEncoding()
        cb.addCompletedHandler { _ in
            func linear(_ v: UInt8) -> Float {
                let c = Float(v) / 255
                return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
            }
            let px = pixels.contents().assumingMemoryBound(to: UInt8.self)
            let reach = (Float(r) + 0.5) * (Float(r) + 0.5)
            var sum = SIMD3<Float>(0, 0, 0)
            var weight: Float = 0, n: Float = 0
            for j in 0..<h {
                for i in 0..<w {
                    let dx = Float(x0 + i - center.x), dy = Float(y0 + j - center.y)
                    guard dx * dx + dy * dy <= reach else { continue }
                    let o = j * rowBytes + i * 4
                    let lowest = Float(min(px[o], px[o + 1], px[o + 2])) / 255
                    let paint = max(Float(px[o + 3]) / 255, min((1 - lowest) / 0.15, 1))
                    n += 1
                    guard paint > 0.03 else { continue }
                    sum += SIMD3<Float>(linear(px[o]), linear(px[o + 1]), linear(px[o + 2])) * paint
                    weight += paint
                }
            }
            let amount = n > 0 ? weight / n : 0
            let mean: SIMD3<Float>? = weight > 0 ? sum / weight : nil
            let colour = mean.map { Renderer.encoded($0) }
            DispatchQueue.main.async { completion(colour, amount) }
        }
    }

    // MARK: - Move

    /// The move preview: the paper alone and the marks on white (alpha =
    /// paint hiding the paper), each composited once over the whole canvas.
    private func encodeMovePreview(_ cb: MTLCommandBuffer) {
        let w = canvasWidth, h = canvasHeight
        if exportList == nil { exportList = device.makeBuffer(length: grid.count * 8, options: .storageModeShared) }
        guard w > 0, let list = exportList, let enc = cb.makeComputeCommandEncoder() else {
            moveShift = nil
            return
        }
        let paperOnly = makeTexture(.rgba8Unorm, w, h)
        let marks = makeTexture(.rgba8Unorm, w, h)
        let entries = list.contents().assumingMemoryBound(to: SIMD2<UInt32>.self)
        for t in 0..<grid.count { entries[t] = SIMD2(grid.packed(t), 0) }
        // In a layered scrap the still part is the paper with the layers
        // under the open one (those over it are laid on top as it shows).
        let layers = shownLayers
        let still = layers == nil ? SPLAT_COMPOSITE_PAPER : SPLAT_COMPOSITE_PAPER | SPLAT_COMPOSITE_LAYERS
        for (target, flags) in [(paperOnly, still), (marks, SPLAT_COMPOSITE_CLEAR)] {
            var u = uniforms()
            u.tileCount = Int32(grid.count)
            u.flags = Int32(flags)
            setUniforms(enc, u)
            enc.setBuffer(list, offset: 0, index: Int(BUF_TILES))
            enc.setBuffer(wetFlagBuffers[0], offset: 0, index: Int(BUF_WET_FLAGS))
            enc.setTexture(paper, index: Int(TEX_PAPER))
            enc.setTexture(base, index: Int(TEX_BASE))
            enc.setTexture(surf, index: Int(TEX_SURF))
            enc.setTexture(oil, index: Int(TEX_OIL))
            enc.setTexture(ink, index: Int(TEX_INK))
            enc.setTexture(cField, index: Int(TEX_CFIELD))
            enc.setTexture(stain, index: Int(TEX_STAIN))
            enc.setTexture(lead, index: Int(TEX_LEAD))
            enc.setTexture(target, index: Int(TEX_DISPLAY))
            bindLayers(enc, flags == still ? layers : nil)
            dispatchTiles(enc, "k_composite", count: grid.count)
        }
        enc.endEncoding()
        movePaper = paperOnly
        moveMarks = marks
    }

    /// Moves the marks by `d` canvas pixels; the paper stays. Wet ink and
    /// paint dry first (as Dry), so only the dry layers move. One undo level
    /// holds the blocks that may hold marks and the blocks they land on.
    private func encodeMove(_ cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?,
                            by d: SIMD2<Int>, now: Double) {
        let w = canvasWidth, h = canvasHeight
        guard w > 0 else { return }
        let ratio = undoBlockSize / grid.side
        func block(ofTile t: Int) -> Int {
            ((t / grid.columns) / ratio) * blockGrid.columns + (t % grid.columns) / ratio
        }
        // Ink may have spread a little past the blocks its strokes touched:
        // take one block more around each.
        var held = contentBlocks.indices
        for t in inkTiles.candidates { held.append(block(ofTile: t)) }
        for t in oilTiles.indices { held.append(block(ofTile: t)) }
        pendingBlocks.clear()
        for b in held {
            let r = blockRegion(b)
            let x0 = r.origin.x, y0 = r.origin.y
            let rect = PixelRect(x0: x0, y0: y0, x1: x0 + r.size.width, y1: y0 + r.size.height)
            blockGrid.forEachTile(rect, margin: undoBlockSize) { pendingBlocks.insert($0) }
            let moved = PixelRect(x0: max(rect.x0 + d.x, 0), y0: max(rect.y0 + d.y, 0),
                                  x1: min(rect.x1 + d.x, w), y1: min(rect.y1 + d.y, h))
            if !moved.isEmpty { blockGrid.forEachTile(moved, margin: undoBlockSize) { pendingBlocks.insert($0) } }
        }
        let blocks = pendingBlocks.indices
        openUndoLevel()
        saveBlocks(cb: cb, compute: &compute)
        for b in blocks { contentBlocks.insert(b) }

        // Dry everything first.
        if compute == nil { compute = cb.makeComputeCommandEncoder()! }
        for t in inkTiles.candidates { oilTiles.insert(t) }
        let wetTiles = oilTiles.indices
        if !wetTiles.isEmpty { encodeDryAll(compute!, tiles: wetTiles) }
        encodeCoarseClear(compute!)
        inkTiles.reset()
        oilTiles.clear()
        compute?.endEncoding()
        compute = nil
        guard !blocks.isEmpty else { needsFullComposite = true; return }

        // The 16 px tiles of those blocks.
        var tiles: [UInt32] = []
        for b in blocks {
            let r = blockRegion(b)
            let rect = PixelRect(x0: r.origin.x, y0: r.origin.y,
                                 x1: r.origin.x + r.size.width, y1: r.origin.y + r.size.height)
            grid.forEachTile(rect) { tiles.append(grid.packed($0)) }
        }
        // Each layer is copied aside, then moved back in from the copy.
        // Uncovered pixels take the layer's cleared value (k_canvasClear).
        let wide = makeTexture(.rgba16Float, w, h)
        let narrow = makeTexture(.r16Float, w, h)
        let layers: [(MTLTexture, MTLTexture, SIMD4<Float>)] = [
            (base!, wide, SIMD4<Float>(1, 1, 1, 1)), (surf!, wide, .zero), (stain!, wide, .zero),
            (lead!, wide, .zero), (soluble!, narrow, .zero),
        ]
        for (layer, copy, cleared) in layers {
            let blit = cb.makeBlitCommandEncoder()!
            blit.copy(from: layer, to: copy)
            blit.endEncoding()
            let enc = cb.makeComputeCommandEncoder()!
            var u = uniforms()
            u.rectOrigin = SIMD2<Int32>(Int32(d.x), Int32(d.y))
            u.tool.color = cleared
            setUniforms(enc, u)
            upload(tiles, to: enc, index: Int(BUF_TILES))
            enc.setTexture(copy, index: Int(TEX_SHIFT_SRC))
            enc.setTexture(layer, index: Int(TEX_SHIFT_DST))
            dispatchTiles(enc, "k_shiftLayer", count: tiles.count)
            enc.endEncoding()
        }
        // Water-soluble pencil moves with the rest.
        for t in solubleTiles.indices {
            let x = (t % grid.columns) * grid.side + d.x, y = (t / grid.columns) * grid.side + d.y
            let rect = PixelRect(x0: max(x, 0), y0: max(y, 0), x1: min(x + grid.side, w), y1: min(y + grid.side, h))
            if !rect.isEmpty { grid.forEachTile(rect) { solubleTiles.insert($0) } }
        }
        needsFullComposite = true
    }

    // MARK: - Pieces

    /// Dries everything wet (as Dry) and saves into the newest undo level
    /// the blocks that changes and the blocks of `rect`.
    private func encodeDryEverything(_ cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?,
                                     saving rect: PixelRect) {
        for t in inkTiles.candidates { oilTiles.insert(t) }
        let wet = oilTiles.indices
        markBlocks(for: wet)
        if !rect.isEmpty { blockGrid.forEachTile(rect) { pendingBlocks.insert($0) } }
        for b in pendingBlocks.indices { contentBlocks.insert(b) }
        saveBlocks(cb: cb, compute: &compute)
        if compute == nil { compute = cb.makeComputeCommandEncoder()! }
        if !wet.isEmpty {
            encodeDryAll(compute!, tiles: wet)
            for t in wet { grid.addHalo(around: t, to: &dirty) }
        }
        encodeCoarseClear(compute!)
        inkTiles.reset()
        oilTiles.clear()
    }

    /// As encodeDryEverything, for a piece that keeps wet paint wet: only
    /// the ink dries.
    private func encodeDryInk(_ cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?,
                              saving rect: PixelRect) {
        let wet = inkTiles.candidates
        markBlocks(for: wet)
        if !rect.isEmpty { blockGrid.forEachTile(rect) { pendingBlocks.insert($0) } }
        for b in pendingBlocks.indices { contentBlocks.insert(b) }
        saveBlocks(cb: cb, compute: &compute)
        if compute == nil { compute = cb.makeComputeCommandEncoder()! }
        if !wet.isEmpty {
            encodeDryAll(compute!, tiles: wet, inkOnly: true)
            for t in wet { grid.addHalo(around: t, to: &dirty) }
        }
        encodeCoarseClear(compute!)
        // An ink brush can drag wet paint: its tiles may still hold some.
        for t in wet { oilTiles.insert(t) }
        inkTiles.reset()
    }

    /// Dries what a piece's lift or placing dries (see Piece.keepsPaintWet).
    private func encodeDry(for p: Piece, _ cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?,
                           saving rect: PixelRect) {
        if p.keepsPaintWet {
            encodeDryInk(cb, compute: &compute, saving: rect)
        } else {
            encodeDryEverything(cb, compute: &compute, saving: rect)
        }
    }

    private func bindPiece(_ enc: MTLComputeCommandEncoder, _ p: Piece, at pose: PiecePose? = nil,
                           styled: Bool = false) {
        var P = pieceUniforms(p, at: pose, styled: styled)
        enc.setBytes(&P, length: MemoryLayout<SplatPieceUniforms>.stride, index: Int(BUF_PIECE))
        let warp = pieceWarp(p, styled: styled)
        warp.withUnsafeBytes { b in
            enc.setBytes(b.baseAddress!, length: MemoryLayout<SplatPieceWarp>.size, index: Int(BUF_PIECE_WARP))
        }
        let empty = emptyPiece ?? p.base
        enc.setTexture(p.base, index: Int(TEX_PIECE_BASE))
        enc.setTexture(p.surf ?? empty, index: Int(TEX_PIECE_SURF))
        enc.setTexture(p.stain ?? empty, index: Int(TEX_PIECE_STAIN))
        enc.setTexture(p.lead ?? empty, index: Int(TEX_PIECE_LEAD))
        enc.setTexture(p.oil ?? empty, index: Int(TEX_PIECE_OIL))
    }

    private func bindPieceCanvas(_ enc: MTLComputeCommandEncoder) {
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        enc.setTexture(lead, index: Int(TEX_LEAD))
        enc.setTexture(soluble, index: Int(TEX_SOLUBLE))
        enc.setTexture(oil, index: Int(TEX_OIL))
    }

    /// The scissors: one undo level opens, the ink dries (and, redrawing
    /// older drawings, the paint), and the marks inside the outline move
    /// from the canvas into the piece, wet paint and all.
    /// `completion` (when given) learns whether any marks were lifted.
    private func encodeLift(_ cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?, piece p: Piece,
                            completion: ((Bool) -> Void)?) {
        guard let mask = p.mask, canvasWidth > 0 else {
            if let completion = completion { DispatchQueue.main.async { completion(false) } }
            return
        }
        let rect = PixelRect(x0: p.origin.x, y0: p.origin.y,
                             x1: p.origin.x + Int(p.size.x), y1: p.origin.y + Int(p.size.y))
        p.evictedUndo = undoStack.count >= maxUndo
        openUndoLevel()
        encodeDry(for: p, cb, compute: &compute, saving: rect)
        p.unsaved = undoStack.isEmpty
        grid.forEachTile(rect) {
            if solubleTiles.contains($0) { p.soluble = true }
            if oilTiles.contains($0) { p.oily = true }
        }

        let count = device.makeBuffer(length: 4, options: .storageModeShared)!
        count.contents().storeBytes(of: UInt32(0), as: UInt32.self)
        let enc = compute!
        setUniforms(enc, uniforms())
        bindPiece(enc, p)
        enc.setBuffer(count, offset: 0, index: Int(BUF_COUNT))
        enc.setTexture(mask, index: Int(TEX_PIECE_MASK))
        bindPieceCanvas(enc)
        dispatchRect(enc, "k_liftPiece", width: rect.width, height: rect.height)
        grid.forEachTile(rect, margin: 1) { dirty.insert($0) }
        if let completion = completion {
            cb.addCompletedHandler { _ in
                let n = count.contents().load(as: UInt32.self)
                DispatchQueue.main.async { completion(n > 0) }
            }
        }
    }

    /// A pasted image's pixels become its piece.
    private func encodePieceImage(_ enc: MTLComputeCommandEncoder, piece p: Piece, image: MTLTexture) {
        var P = pieceUniforms(p)
        enc.setBytes(&P, length: MemoryLayout<SplatPieceUniforms>.stride, index: Int(BUF_PIECE))
        enc.setTexture(image, index: Int(TEX_PIECE_IMAGE))
        enc.setTexture(p.base, index: Int(TEX_PIECE_BASE))
        dispatchRect(enc, "k_pieceFromImage", width: Int(p.size.x), height: Int(p.size.y))
    }

    /// Lays the piece on the canvas at `pose`. A lift adds to the undo
    /// level its lifting opened (Copy's put-back and the copy both go
    /// there); an image opens one (everything wet dries first, as for a
    /// lift).
    private func encodePlace(_ cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?, piece p: Piece,
                             at pose: PiecePose, torn: Bool, mask: MTLTexture? = nil) {
        guard canvasWidth > 0 else { return }
        if p.isImage { openUndoLevel() }
        // Where it is placed (torn), with its colour and repeats; put back
        // (Copy's original, Cancel), as it was.
        let rect = placedRect(p, at: pose, styled: torn)
        encodeDry(for: p, cb, compute: &compute, saving: rect)
        guard !rect.isEmpty else { return }
        var tiles: [UInt32] = []
        grid.forEachTile(rect) { tiles.append(grid.packed($0)) }
        let enc = compute!
        setUniforms(enc, uniforms())
        bindPiece(enc, p, at: pose, styled: torn)
        enc.setTexture(mask ?? (torn ? p.tear ?? untorn : untorn), index: Int(TEX_PIECE_TEAR))
        bindPieceCanvas(enc)
        upload(tiles, to: enc, index: Int(BUF_TILES))
        dispatchTiles(enc, "k_placePiece", count: tiles.count)
        if p.soluble { grid.forEachTile(rect) { solubleTiles.insert($0) } }
        // Its wet paint lands wet (and the sponge and Dry find it there).
        if p.oily { grid.forEachTile(rect) { oilTiles.insert($0) } }
        grid.forEachTile(rect, margin: 1) { dirty.insert($0) }
    }

    // MARK: - Stamps

    /// Presses a stamp onto the page (one step Undo takes back). Main thread.
    func printStamp(_ print: StampPrint) {
        guard replay == nil, canvasWidth > 0, let face = stampFaceTexture(print.face) else { return }
        if strokes.isActive { strokeEnded(nil) }
        document.recordStamp(print, time: documentTime(CACurrentMediaTime()))
        enqueue(.stamp(press(print, scale: document.scale), face: face))
        needsPresent = true
    }

    private func press(_ p: StampPrint, scale k: Float) -> StampPress {
        StampPress(center: p.center * k, side: p.side * k, rotation: p.rotation, color: p.color,
                   ink: p.ink, seed: p.seed, refScale: k)
    }

    /// A stamp's face as the GPU samples it: one channel, 1 where the
    /// rubber stands (the dark of the picture).
    private func stampFaceTexture(_ face: PlacedImage) -> MTLTexture? {
        if let f = stampFace, f.data == face.data { return f.texture }
        let w = face.width, h = face.height
        guard w > 0, h > 0, let source = CGImageSourceCreateWithData(Data(face.data) as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var gray = [UInt8](repeating: 255, count: w * h)
        let drawn: Bool = gray.withUnsafeMutableBytes { b in
            guard let ctx = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            // See-through counts as paper.
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        for i in gray.indices { gray[i] = 255 - gray[i] }
        guard let t = gray.withUnsafeBytes({ b in
            uploadedTexture(.r8Unorm, w, h, bytes: b.baseAddress!, bytesPerRow: w)
        }) else { return nil }
        stampFace = (face.data, t)
        return t
    }

    /// The stamp: one undo level opens, the ink dries (wet paint stays
    /// wet), and the rubber's ink goes into the stain where it touches the
    /// paper (k_stamp).
    private func encodeStamp(_ cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?, _ s: StampPress,
                             face: MTLTexture) {
        guard canvasWidth > 0, s.side > 0, s.side.isFinite, s.rotation.isFinite,
              s.center.x.isFinite, s.center.y.isFinite else { return }
        openUndoLevel()
        // The turned square, and a little past it for ink squeezed out.
        let reach = s.side * 0.5 * (abs(cos(s.rotation)) + abs(sin(s.rotation))) + 4 * s.refScale + 2
        let rect = PixelRect(x0: max(0, Int((s.center.x - reach).rounded(.down))),
                             y0: max(0, Int((s.center.y - reach).rounded(.down))),
                             x1: min(canvasWidth, Int((s.center.x + reach).rounded(.up))),
                             y1: min(canvasHeight, Int((s.center.y + reach).rounded(.up))))
        encodeDryInk(cb, compute: &compute, saving: rect)
        guard !rect.isEmpty else { return }
        var tiles: [UInt32] = []
        grid.forEachTile(rect) { tiles.append(grid.packed($0)) }
        let enc = compute!
        setUniforms(enc, uniforms())
        // Canvas pixels to face pixels, turned back by the stamp's turn.
        let k = s.side / Float(face.width)
        let c = cos(s.rotation), sn = sin(s.rotation)
        var S = SplatStampUniforms()
        S.center = s.center
        S.axisX = SIMD2<Float>(c, sn) / k
        S.axisY = SIMD2<Float>(-sn, c) / k
        S.size = SIMD2<Float>(Float(face.width), Float(face.height))
        let density = SIMD3<Float>(-log(max(s.color.x, 0.003)), -log(max(s.color.y, 0.003)), -log(max(s.color.z, 0.003)))
        let lum = 0.2126 * s.color.x + 0.7152 * s.color.y + 0.0722 * s.color.z
        let t = min(max((lum - 0.06) / (0.80 - 0.06), 0), 1)
        S.density = SIMD4<Float>(density.x, density.y, density.z, t * t * (3 - 2 * t))
        // The hand leans a little, a different way each press.
        let lean = s.seed * 37.7
        S.tilt = SIMD2<Float>(cos(lean), sin(lean)) * (0.08 + 0.1 * (s.seed * 13.1).truncatingRemainder(dividingBy: 1))
        S.ink = s.ink
        S.seed = s.seed
        S.refScale = s.refScale
        S.faceScale = Float(face.width) / (s.side / s.refScale)
        enc.setBytes(&S, length: MemoryLayout<SplatStampUniforms>.stride, index: Int(BUF_STAMP))
        enc.setTexture(face, index: Int(TEX_STAMP_FACE))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        upload(tiles, to: enc, index: Int(BUF_TILES))
        dispatchTileRows(enc, "k_stamp", count: tiles.count)
        grid.forEachTile(rect, margin: 1) { dirty.insert($0) }
    }

    /// A lift taken back: its undo level is undone, which also brings back
    /// the paint the lift dried (and takes away Copy's put-back). Without
    /// one (undo storage ran out), the piece goes back where it came from,
    /// unless Copy already put it there.
    private func encodePieceAbort(_ cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?, piece p: Piece,
                                  now: Double) {
        if p.unsaved || undoStack.isEmpty {
            if !p.copied { encodePlace(cb, compute: &compute, piece: p, at: p.start, torn: false) }
            return
        }
        compute?.endEncoding()
        compute = nil
        undoLast(cb, now: now)
        // Opening the lift's level let go of the oldest; the document,
        // which never recorded the lift, lets go of its oldest too.
        if p.evictedUndo { document.dropOldestUndo() }
    }

    // MARK: - Undo

    // Bytes per pixel and order match the private canvas textures above.
    private var undoLayers: [(texture: MTLTexture, bytes: Int)] {
        [(base, 8), (surf, 8), (oil, 8), (ink, 8), (stain, 8), (lead, 8), (soluble, 2)]
    }

    private func markBlocks(for tiles: [Int]) {
        pendingBlocks.clear()
        let ratio = undoBlockSize / grid.side
        for i in tiles {
            let x = (i % grid.columns) / ratio, y = (i / grid.columns) / ratio
            pendingBlocks.insert(y * blockGrid.columns + x)
        }
    }

    /// Less than 300 MB left before iPadOS would stop the app.
    private static var memoryIsShort: Bool {
        #if os(iOS)
        return os_proc_available_memory() < 300 << 20
        #else
        return false
        #endif
    }

    private func openUndoLevel() {
        // Something new: what was undone can't come back.
        if !redoStack.isEmpty {
            dropRedo()
            document.clearRedo()
        }
        if undoStack.count >= maxUndo { recycle(undoStack.removeFirst()) }
        undoStack.append(UndoLevel(blocks: Array(repeating: nil, count: blockGrid.count)))
    }

    private func saveBlocks(cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?) {
        guard !undoStack.isEmpty else { return }
        let level = undoStack.count - 1
        var blit: MTLBlitCommandEncoder?
        let layers = undoLayers
        for block in pendingBlocks.indices where undoStack[level].blocks[block] == nil {
            if blit == nil {
                compute?.endEncoding()
                compute = nil
                blit = cb.makeBlitCommandEncoder()!
            }
            // Full-size blocks so any spare fits any block, edge blocks included.
            let bytes = layers.reduce(0) { $0 + $1.bytes } * undoBlockSize * undoBlockSize
            guard let buffer = spareBlocks.popLast() ?? device.makeBuffer(length: bytes, options: .storageModePrivate) else {
                // An incomplete snapshot cannot be restored safely.
                undoStack.forEach(recycle)
                undoStack.removeAll()
                dropRedo()
                document.dropOldestUndo(Int.max)
                document.clearRedo()
                break
            }
            undoStack[level].saved.append(block)
            undoStack[level].blocks[block] = buffer
            undoStack[level].bytes += bytes
            transferBlock(block, buffer: buffer, layers: layers, blit: blit!, restore: false)
        }
        blit?.endEncoding()
        // Over budget: let go of the oldest levels, and tell the document,
        // whose undoable events match these levels oldest to newest.
        // Short of memory, they are freed rather than kept as spares.
        var total = undoStack.reduce(0) { $0 + $1.bytes }
        // Redo's copies go first.
        if !redoStack.isEmpty, Self.memoryIsShort || total + redoStack.reduce(0, { $0 + $1.bytes }) > undoBudget {
            dropRedo()
            document.clearRedo()
        }
        while undoStack.count > 1 {
            let short = Self.memoryIsShort
            guard short || total > undoBudget else { break }
            let oldest = undoStack.removeFirst()
            total -= oldest.bytes
            if short { spareBlocks.removeAll() } else { recycle(oldest) }
            document.dropOldestUndo()
        }
    }

    private func blockRegion(_ block: Int) -> (origin: MTLOrigin, size: MTLSize) {
        let x = (block % blockGrid.columns) * undoBlockSize
        let y = (block / blockGrid.columns) * undoBlockSize
        return (MTLOrigin(x: x, y: y, z: 0),
                MTLSize(width: min(undoBlockSize, canvasWidth - x),
                        height: min(undoBlockSize, canvasHeight - y), depth: 1))
    }

    private func transferBlock(_ block: Int, buffer: MTLBuffer, offset start: Int = 0,
                               layers: [(texture: MTLTexture, bytes: Int)],
                               blit: MTLBlitCommandEncoder, restore: Bool) {
        let region = blockRegion(block)
        var offset = start
        for layer in layers {
            let stride = undoBlockSize * layer.bytes
            let bytes = stride * region.size.height
            if restore {
                blit.copy(from: buffer, sourceOffset: offset, sourceBytesPerRow: stride, sourceBytesPerImage: bytes,
                          sourceSize: region.size, to: layer.texture, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: region.origin)
            } else {
                blit.copy(from: layer.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: region.origin,
                          sourceSize: region.size, to: buffer, destinationOffset: offset,
                          destinationBytesPerRow: stride, destinationBytesPerImage: bytes)
            }
            offset += bytes
        }
    }

    /// Undo: the newest level's blocks go back as they were. With
    /// `keepRedo` (the user's Undo, not a lift taken back), those blocks
    /// as they are now are kept first, for Redo.
    private func undoLast(_ cb: MTLCommandBuffer, now: Double, keepRedo: Bool = false) {
        guard let level = undoStack.popLast() else { return }
        if keepRedo {
            if let back = copyBlocks(level.saved, cb: cb) {
                redoStack.append(back)
            } else {
                dropRedo()
                document.clearRedo()
            }
        }
        restoreBlocks(of: level, cb: cb, now: now)
        // The restore copies are encoded before these buffers can be reused.
        recycle(level)
    }

    /// Redo: the blocks the latest Undo restored go back to how they were
    /// before it, and an undo level holding them as they are now opens
    /// again (the document has put the event back as undoable).
    private func redoLast(_ cb: MTLCommandBuffer, now: Double) {
        guard let level = redoStack.popLast() else { return }
        if let back = copyBlocks(level.saved, cb: cb) {
            if undoStack.count >= maxUndo { recycle(undoStack.removeFirst()) }
            undoStack.append(back)
        } else {
            // No room to keep Undo in step: none of it is kept.
            undoStack.forEach(recycle)
            undoStack.removeAll()
            document.dropOldestUndo(Int.max)
        }
        restoreBlocks(of: level, cb: cb, now: now)
        recycle(level)
    }

    private func dropRedo() {
        redoStack.forEach(recycle)
        redoStack.removeAll()
    }

    /// A level holding `blocks` of the canvas as they are now; nil when
    /// there is no memory for it.
    private func copyBlocks(_ blocks: [Int], cb: MTLCommandBuffer) -> UndoLevel? {
        var level = UndoLevel(blocks: Array(repeating: nil, count: blockGrid.count))
        let layers = undoLayers
        let bytes = layers.reduce(0) { $0 + $1.bytes } * undoBlockSize * undoBlockSize
        for block in blocks where level.blocks[block] == nil {
            guard let buffer = spareBlocks.popLast() ?? device.makeBuffer(length: bytes, options: .storageModePrivate) else {
                recycle(level)
                return nil
            }
            level.saved.append(block)
            level.blocks[block] = buffer
            level.bytes += bytes
        }
        guard !level.saved.isEmpty, let blit = cb.makeBlitCommandEncoder() else { return level }
        for block in level.saved {
            transferBlock(block, buffer: level.blocks[block]!, layers: layers, blit: blit, restore: false)
        }
        blit.endEncoding()
        return level
    }

    /// Copies a level's blocks back onto the canvas (in an encoder of its
    /// own, after any copy just made of the same blocks).
    private func restoreBlocks(of level: UndoLevel, cb: MTLCommandBuffer, now: Double) {
        guard !level.saved.isEmpty else { return }
        let layers = undoLayers
        let blit = cb.makeBlitCommandEncoder()!
        for block in level.saved {
            transferBlock(block, buffer: level.blocks[block]!, layers: layers, blit: blit, restore: true)
            // Restored blocks may contain wet oil or an earlier ink state.
            // Seed them until fresh feedback arrives and repaint the lighting halo.
            let region = blockRegion(block)
            let rect = PixelRect(x0: region.origin.x, y0: region.origin.y,
                                 x1: region.origin.x + region.size.width, y1: region.origin.y + region.size.height)
            grid.forEachTile(rect) { inkTiles.markFresh($0, now: now); oilTiles.insert($0) }
            grid.forEachTile(rect, margin: 1) { dirty.insert($0) }
        }
        blit.endEncoding()
    }

    // MARK: - Saved canvas

    private func encodeSnapshot(_ cb: MTLCommandBuffer, completion: @escaping (UUID, CanvasSnapshot?) -> Void) {
        let doc = document
        let id = doc.id
        func fail() { DispatchQueue.main.async { completion(id, nil) } }
        guard canvasWidth > 0, replay == nil, !strokes.isActive, !strokes.hasPendingDabs, moveShift == nil,
              piece == nil else {
            fail(); return
        }
        // The blocks that may hold marks, wet paint or pencil.
        let ratio = undoBlockSize / grid.side
        func block(ofTile t: Int) -> Int {
            ((t / grid.columns) / ratio) * blockGrid.columns + (t % grid.columns) / ratio
        }
        var held = Set(contentBlocks.indices)
        for t in inkTiles.candidates { held.insert(block(ofTile: t)) }
        for t in oilTiles.indices { held.insert(block(ofTile: t)) }
        for t in solubleTiles.indices { held.insert(block(ofTile: t)) }
        let blocks = held.sorted()
        let layers = undoLayers
        let layerBytes = layers.reduce(0) { $0 + $1.bytes }
        let blockBytes = layerBytes * undoBlockSize * undoBlockSize
        let coarseRow = CanvasSnapshot.coarseRowBytes(coarseW)
        let coarseBytes = coarseRow * coarseH
        let total = blocks.count * blockBytes + 2 * coarseBytes
        guard layerBytes == Self.undoLayerBytes, total <= maxSnapshotBytes,
              let buffer = device.makeBuffer(length: total, options: .storageModeShared),
              let blit = cb.makeBlitCommandEncoder() else { fail(); return }
        for (i, b) in blocks.enumerated() {
            transferBlock(b, buffer: buffer, offset: i * blockBytes, layers: layers, blit: blit, restore: false)
        }
        let coarseStart = blocks.count * blockBytes
        for (j, tex) in [cWater!, cField!].enumerated() {
            blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: coarseW, height: coarseH, depth: 1), to: buffer,
                      destinationOffset: coarseStart + j * coarseBytes, destinationBytesPerRow: coarseRow,
                      destinationBytesPerImage: coarseBytes)
        }
        blit.endEncoding()
        var snap = CanvasSnapshot(modified: doc.modified.timeIntervalSince1970, eventCount: doc.events.count,
                                  width: canvasWidth, height: canvasHeight, blockSize: undoBlockSize,
                                  layerBytes: layerBytes, coarseW: coarseW, coarseH: coarseH,
                                  surface: surface.rawValue, wet: inkTiles.isActive,
                                  blocks: blocks.map { UInt32($0) },
                                  solubleTiles: solubleTiles.indices.map { UInt32($0) },
                                  oilTiles: oilTiles.indices.map { UInt32($0) }, payload: Data())
        cb.addCompletedHandler { _ in
            // The payload reads the shared buffer in place; it keeps the buffer alive.
            snap.payload = Data(bytesNoCopy: buffer.contents(), count: total, deallocator: .custom { _, _ in
                _ = buffer
            })
            DispatchQueue.main.async { completion(id, snap) }
        }
    }

    /// Copies a saved canvas into the cleared layers (see `open`); false if
    /// it could not be (nothing was copied).
    private func encodeRestore(_ cb: MTLCommandBuffer, _ snap: CanvasSnapshot, now: Double) -> Bool {
        let layers = undoLayers
        let blockBytes = snap.blockBytes
        guard snap.payload.count == snap.expectedPayload, snap.payload.count > 0,
              let buffer = snap.payload.withUnsafeBytes({ raw in
                  device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
              }),
              let blit = cb.makeBlitCommandEncoder() else { return false }
        for (i, b) in snap.blocks.enumerated() where Int(b) < blockGrid.count {
            let block = Int(b)
            transferBlock(block, buffer: buffer, offset: i * blockBytes, layers: layers, blit: blit, restore: true)
            contentBlocks.insert(block)
            if snap.wet {
                // Wet ink resumes drying where it was left.
                let region = blockRegion(block)
                let rect = PixelRect(x0: region.origin.x, y0: region.origin.y,
                                     x1: region.origin.x + region.size.width, y1: region.origin.y + region.size.height)
                grid.forEachTile(rect) { inkTiles.markFresh($0, now: now) }
            }
        }
        let coarseStart = snap.blocks.count * blockBytes
        let coarseRow = CanvasSnapshot.coarseRowBytes(coarseW)
        for (j, tex) in [cWater!, cField!].enumerated() {
            blit.copy(from: buffer, sourceOffset: coarseStart + j * snap.coarseBytes, sourceBytesPerRow: coarseRow,
                      sourceBytesPerImage: snap.coarseBytes, sourceSize: MTLSize(width: coarseW, height: coarseH, depth: 1),
                      to: tex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        }
        blit.endEncoding()
        for t in snap.solubleTiles where Int(t) < grid.count { solubleTiles.insert(Int(t)) }
        for t in snap.oilTiles where Int(t) < grid.count { oilTiles.insert(Int(t)) }
        return true
    }
}
