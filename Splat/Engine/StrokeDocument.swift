// StrokeDocument.swift
//
// A drawing kept as the strokes that made it, in reference units, so it can
// be redrawn at any canvas resolution (Resize) or for any region (Crop,
// New). Pure Swift: no UIKit or Metal, so the harness can test it on Linux.
//
// Reference units: pixels at 264 ppi (the iPad Pro display), the density at
// which the paint physics is tuned. A canvas renders a document at `scale`
// canvas pixels per reference pixel: stroke positions and brush sizes.
// Separately, `density` is the canvas's pixels per reference pixel of the
// paper itself: paper grain, and everything physical (ink flow distances,
// hair spacing, graphite tooth) follows it (SplatSurfaceParams.resScale).
// A resize changes both together. A crop magnifies the strokes (scale)
// but keeps the paper at the canvas's density, so the strokes are drawn
// larger on the same paper rather than the paper being enlarged.

import Foundation

/// Tool settings of a recorded stroke. Sizes are in reference pixels.
public struct RecordedTool {
    public var kind: ToolKind
    public var radius: Float
    public var load: Float
    public var water: Float
    public var presence: Float
    /// Oil: 0 = soft paint that levels smooth .. 1 = stiff impasto.
    public var paintDensity: Float
    /// Linear-light RGB.
    public var color: SIMD3<Float>
    /// The stroke's brush form (bristle clumps, hair pattern, nib shape).
    public var seed: Float
    /// Sponge outline: 0 = roughly round, 1 = roughly square, 2 = torn.
    public var shape: Float
    /// Pencil: a water-soluble lead.
    public var soluble: Bool
    /// The other end of the tool (a double tap on the Pencil's barrel):
    /// the pencil and ink brush erase, the oil brush carries solvent.
    public var erase: Bool
    /// Pencil: its grade (PencilGrade.hardness, 0 = 8B ... 1 = 6H); nil for
    /// strokes older versions recorded, which redraw as the pencil was then.
    public var hardness: Float?

    public init(kind: ToolKind, radius: Float, load: Float, water: Float, presence: Float,
                paintDensity: Float = 0.5, color: SIMD3<Float>, seed: Float, shape: Float = 0,
                soluble: Bool = false, erase: Bool = false, hardness: Float? = nil) {
        self.kind = kind
        self.radius = radius
        self.load = load
        self.water = water
        self.presence = presence
        self.paintDensity = paintDensity
        self.color = color
        self.seed = seed
        self.shape = shape
        self.soluble = soluble
        self.erase = erase
        self.hardness = kind == .pencil ? hardness.map { min(max($0, 0), 1) } : nil
    }
}

/// Art pencil grades, soft to hard: 8B ... B, HB, F, H ... 6H. A pencil's
/// hardness is its grade's place along the list, 0 (8B) to 1 (6H).
public enum PencilGrade {
    public static let names = ["8B", "7B", "6B", "5B", "4B", "3B", "2B", "B", "HB", "F",
                               "H", "2H", "3H", "4H", "5H", "6H"]
    /// The pencil's grade before there were grades, and a new pencil's.
    public static let defaultHardness = hardness(ofIndex: 4)

    public static func hardness(ofIndex i: Int) -> Float {
        Float(min(max(i, 0), names.count - 1)) / Float(names.count - 1)
    }

    public static func index(of hardness: Float) -> Int {
        Int((min(max(hardness, 0), 1) * Float(names.count - 1)).rounded())
    }

    /// The nearest grade's hardness.
    public static func snapped(_ hardness: Float) -> Float { self.hardness(ofIndex: index(of: hardness)) }

    public static func name(of hardness: Float) -> String { names[index(of: hardness)] }
}

/// Stylus samples in reference pixels; timestamps in document seconds.
public struct RecordedStroke {
    public var tool: RecordedTool
    public var samples: [StylusSample]
    /// Set when the stroke is a part of a longer one: the brush starts
    /// with the load and travel it had at the first sample.
    public var resume: StrokeResume?

    public init(tool: RecordedTool, samples: [StylusSample], resume: StrokeResume? = nil) {
        self.tool = tool
        self.samples = samples
        self.resume = resume
    }
}

/// Where a piece lands: its centre in reference pixels, its scale and how
/// far it is turned (radians, clockwise on screen), and how it was
/// recoloured and repeated.
public struct Placement: Equatable {
    public var center: SIMD2<Float>
    /// Lifted marks: times their size. An image: reference pixels per
    /// image pixel.
    public var scale: Float
    public var rotation: Float
    public var style: PieceStyle
    /// Wet paint stays wet when the marks are lifted and placed (only the
    /// ink dries). False for what older versions recorded, which dried
    /// everything first; their drawings redraw that way.
    public var keepsPaintWet: Bool

    public init(center: SIMD2<Float>, scale: Float, rotation: Float, style: PieceStyle = PieceStyle(),
                keepsPaintWet: Bool = true) {
        self.center = center
        self.scale = scale
        self.rotation = rotation
        self.style = style
        self.keepsPaintWet = keepsPaintWet
    }
}

/// The transform tools' colour change and repeats for a placed piece. Once
/// placed, the copies are marks like any others.
public struct PieceStyle: Equatable {
    /// How far its colours turn round the wheel (turns, -0.5...0.5;
    /// positive goes red to yellow to green).
    public var hue: Float
    /// A tint (sRGB) and how far it goes (w, 0...1): its middle tones take
    /// the tint, its darks stay dark and its lights light.
    public var tint: SIMD4<Float>
    /// Copies laid in a grid with the piece, nil: the piece alone.
    public var grid: PieceGrid?

    public init(hue: Float = 0, tint: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 0), grid: PieceGrid? = nil) {
        self.hue = hue
        self.tint = tint
        self.grid = grid
    }

    public var isPlain: Bool { hue == 0 && tint.w == 0 && grid == nil }
}

/// A grid of copies of a piece, on the piece's own axes (turned with it):
/// columns `columns` (0 is the piece itself; negative ones to its left)
/// and rows `rows` (negative ones above it), `gap` apart as fractions of
/// the piece's width and height. Copies may overlap, each laid over the
/// one before it, row by row.
///
/// The grid can be reshaped by dragging its copies (the blue dots):
/// `skewX` and `skewY` are added to the step from one column to the next
/// and from one row to the next (fractions of the piece's width and
/// height, on its axes), so the grid leans and spreads as a whole (Skew).
/// In Distort, `pins` hold copies dragged off that grid, and the copies
/// between them follow smoothly (see `warpOffsets`); the piece itself and
/// the grid's corner copies stay put unless dragged.
public struct PieceGrid: Equatable {
    public var columns: ClosedRange<Int>
    public var rows: ClosedRange<Int>
    public var gap: SIMD2<Float>
    public var skewX = SIMD2<Float>(0, 0)
    public var skewY = SIMD2<Float>(0, 0)
    /// What dragging a copy does (a grid written without one, square and
    /// unpinned, opens in Transform).
    public var mode = Mode.transform
    /// Copies dragged in Distort, first dragged first.
    public var pins: [Pin] = []
    /// Each copy turned at random (Rotate), and sized at random a little
    /// larger or smaller (Scale), about its middle; `seed` picks the turns
    /// and sizes, so they stay as they are while the grid changes.
    public var rotates = false
    public var scales = false
    public var seed: UInt32 = 0

    public enum Mode: UInt8 {
        /// The whole grid leans from one dragged copy.
        case skew = 0
        /// Copies are dragged one by one and the grid bends between them.
        case distort = 1
        /// The grid spreads or closes up from one dragged copy, across and
        /// down (its spacing, as the old sliders set it), staying square.
        case transform = 2
    }

    /// A copy dragged in Distort: `offset` from where the skewed grid
    /// would put it, as fractions of the piece's width and height.
    public struct Pin: Equatable {
        public var column: Int
        public var row: Int
        public var offset: SIMD2<Float>

        public init(column: Int, row: Int, offset: SIMD2<Float>) {
            self.column = column
            self.row = row
            self.offset = offset
        }
    }

    public init(columns: ClosedRange<Int>, rows: ClosedRange<Int>, gap: SIMD2<Float>) {
        self.columns = columns
        self.rows = rows
        self.gap = gap
    }

    public var count: Int { columns.count * rows.count }
    /// The most the copies overlap with the old spacing sliders: a
    /// quarter of the piece apart (files before version 10).
    public static let minGap: Float = -0.75
    /// The widest Transform spreads them: ten pieces apart.
    public static let maxGap: Float = 10
    /// The most copies a grid holds (the piece among them).
    public static let maxCopies = 400

    /// Reshaped by dragging: skewed, or with copies pinned.
    public var isShaped: Bool { skewX != .zero || skewY != .zero || !pins.isEmpty }

    /// Copies turned or sized at random.
    public var isJittered: Bool { rotates || scales }

    /// The seeds a grid's turns and sizes may use (they travel to the GPU
    /// in a float, with the flags, exactly).
    public static let seedLimit: UInt32 = 1 << 20

    /// The copies' turns and sizes as the shaders read them: seed * 4 +
    /// flags (1 turned, 2 sized), 0 for neither (splat::pieceCopyJitter).
    public var jitterCode: Float {
        guard isJittered else { return 0 }
        return Float((seed % Self.seedLimit) * 4 + (rotates ? 1 : 0) + (scales ? 2 : 0))
    }

    /// How far a copy turned and sized at random can reach past its box
    /// (piece pixels), for a piece `size` piece pixels.
    public func jitterReach(size: SIMD2<Float>) -> Float {
        let grow = scales ? 1 + Self.jitterScale : 1
        if rotates { return max((size * size).sum().squareRoot() * 0.5 * grow - min(size.x, size.y) * 0.5, 0) }
        return scales ? max(size.x, size.y) * 0.5 * Self.jitterScale : 0
    }

    /// The most a copy is made larger or smaller (Scale): a share of its
    /// size (splat::PIECE_JITTER_SCALE).
    public static let jitterScale: Float = 0.02

    /// Copy (column, row)'s turn (radians, clockwise on screen) and size,
    /// as splat::pieceCopyJitter picks them.
    public func copyJitter(column: Int, row: Int) -> (angle: Float, scale: Float) {
        guard isJittered else { return (0, 1) }
        func mix(_ h0: UInt32) -> UInt32 {
            var h = h0
            h ^= h >> 16
            h = h &* 0x7feb_352d
            h ^= h >> 15
            h = h &* 0x846c_a68b
            h ^= h >> 16
            return h
        }
        let s = seed % Self.seedLimit
        let kx = UInt32(bitPattern: Int32(truncatingIfNeeded: column))
        let ky = UInt32(bitPattern: Int32(truncatingIfNeeded: row))
        let h = mix((kx &* 0x8da6_b343) ^ (ky &* 0xd816_3841) ^ (s &* 0xcb1a_b31f))
        let angle = rotates ? Float(h & 0xFFFF) * (6.2831853 / 65536) : 0
        let h2 = mix(h ^ 0x9e37_79b9)
        let scale = scales ? 1 + Self.jitterScale * (Float(h2 & 0xFFFF) * (2 / 65535) - 1) : 1
        return (angle, scale)
    }

    /// The same copies, in the same places, for a piece whose tile is
    /// `to` where it was `from` (piece pixels): the spacing, lean and pins
    /// are shares of the tile, so they scale by from / to.
    public func rescaled(from: SIMD2<Float>, to: SIMD2<Float>) -> PieceGrid {
        guard to.x > 0, to.y > 0 else { return self }
        let r = from / to
        var g = self
        g.gap = (SIMD2<Float>(1, 1) + gap) * r - 1
        g.skewX = skewX * r
        g.skewY = skewY * r
        g.pins = pins.map { Pin(column: $0.column, row: $0.row, offset: $0.offset * r) }
        return g
    }

    /// The steps from one column to the next and one row to the next, in
    /// piece pixels on the piece's axes, for a piece `size` piece pixels.
    public func steps(size: SIMD2<Float>) -> (x: SIMD2<Float>, y: SIMD2<Float>) {
        (SIMD2<Float>(size.x * (1 + gap.x), 0) + skewX * size,
         SIMD2<Float>(0, size.y * (1 + gap.y)) + skewY * size)
    }

    /// Where copy (column, row) sits on the grid before any pin, in piece
    /// pixels from the piece (its top left from the piece's top left).
    public func latticePosition(column: Int, row: Int, size: SIMD2<Float>) -> SIMD2<Float> {
        let s = steps(size: size)
        return s.x * Float(column) + s.y * Float(row)
    }

    /// The pins still inside the grid, and only in Distort.
    public var livePins: [Pin] {
        guard mode == .distort else { return [] }
        return pins.filter { columns.contains($0.column) && rows.contains($0.row) && ($0.column != 0 || $0.row != 0) }
    }

    /// The offset of copy (column, row) from the skewed grid (piece
    /// pixels), one for each copy row by row from the first, or nil when
    /// nothing is pinned. A thin-plate spline through the pins, the piece
    /// itself and the grid's corner copies (each held where the grid puts
    /// it unless pinned): the smoothest bend that passes through them all.
    public func warpOffsets(size: SIMD2<Float>) -> [SIMD2<Float>]? {
        let pins = livePins
        guard !pins.isEmpty, count <= Self.maxCopies else { return nil }
        // Control points: lattice positions (piece pixels) and offsets.
        var pts: [(i: Int, j: Int, v: SIMD2<Double>)] = []
        func add(_ i: Int, _ j: Int, _ v: SIMD2<Double>) {
            if !pts.contains(where: { $0.i == i && $0.j == j }) { pts.append((i, j, v)) }
        }
        for p in pins {
            add(p.column, p.row, SIMD2<Double>(Double(p.offset.x * size.x), Double(p.offset.y * size.y)))
        }
        for (i, j) in [(0, 0), (columns.lowerBound, rows.lowerBound), (columns.upperBound, rows.lowerBound),
                       (columns.upperBound, rows.upperBound), (columns.lowerBound, rows.upperBound)] {
            add(i, j, .zero)
        }
        let s = steps(size: size)
        let sx = SIMD2<Double>(Double(s.x.x), Double(s.x.y)), sy = SIMD2<Double>(Double(s.y.x), Double(s.y.y))
        // Measured in steps, so the numbers stay near 1.
        let unit = max((sx * sx).sum().squareRoot(), (sy * sy).sum().squareRoot(), 1e-3)
        func at(_ i: Int, _ j: Int) -> SIMD2<Double> { (sx * Double(i) + sy * Double(j)) / unit }
        // All in a line (one row or column): a point off it, held, so the
        // spline's tilt across the line is settled.
        func collinear() -> Bool {
            guard pts.count >= 3 else { return true }
            let a = at(pts[0].i, pts[0].j)
            var far = 0.0
            for k in 1..<pts.count {
                let b = at(pts[k].i, pts[k].j) - a
                for m in (k + 1)..<max(pts.count, k + 1) {
                    let c = at(pts[m].i, pts[m].j) - a
                    far = max(far, abs(b.x * c.y - b.y * c.x))
                }
            }
            return far < 1e-6
        }
        if collinear() {
            for (i, j) in [(0, 1), (1, 0), (0, -1), (-1, 0)] where !pts.contains(where: { $0.i == i && $0.j == j }) {
                pts.append((i, j, .zero))
                if !collinear() { break }
                pts.removeLast()
            }
        }
        guard let solve = Self.thinPlate(pts.map { at($0.i, $0.j) }, pts.map(\.v)) else { return nil }
        var out: [SIMD2<Float>] = []
        out.reserveCapacity(count)
        for j in rows {
            for i in columns {
                let v = solve(at(i, j))
                out.append(SIMD2<Float>(Float(v.x), Float(v.y)))
            }
        }
        return out
    }

    /// Where each copy sits (its top left, piece pixels from the piece's
    /// top left), row by row from the first.
    public func copyPositions(size: SIMD2<Float>) -> [SIMD2<Float>] {
        let warp = warpOffsets(size: size)
        var out: [SIMD2<Float>] = []
        var k = 0
        for j in rows {
            for i in columns {
                out.append(latticePosition(column: i, row: j, size: size) + (warp?[k] ?? .zero))
                k += 1
            }
        }
        return out
    }

    /// The grid as Skew shows it: the first pin (if any) folded into the
    /// skew, so the whole grid leans to pass through it, and the other
    /// pins gone.
    public func skewedFromFirstPin(size: SIMD2<Float>) -> PieceGrid {
        var g = self
        g.mode = .skew
        if let p = livePins.first {
            g.lean(column: p.column, row: p.row, by: p.offset)
        }
        g.pins = []
        return g
    }

    /// Spreads or closes the grid so copy (column, row) moves by `d`
    /// (fractions of the piece's size) as near as its spacing can take it:
    /// the step across changes by d.x over its column, the step down by
    /// d.y over its row (a copy in the piece's own column or row changes
    /// only the other), down to copies overlapping by `minGap`.
    public mutating func stretch(column i: Int, row j: Int, by d: SIMD2<Float>) {
        if i != 0 { gap.x = min(max(gap.x + d.x / Float(i), Self.minGap), Self.maxGap) }
        if j != 0 { gap.y = min(max(gap.y + d.y / Float(j), Self.minGap), Self.maxGap) }
    }

    /// Leans the whole grid so copy (column, row) moves by `d` (fractions
    /// of the piece's size) and the piece stays put: the least change to
    /// the two steps that does it.
    public mutating func lean(column i: Int, row j: Int, by d: SIMD2<Float>) {
        let n = Float(i * i + j * j)
        guard n > 0 else { return }
        skewX += d * (Float(i) / n)
        skewY += d * (Float(j) / n)
    }

    /// A thin-plate spline through `pts` (each with a value `v`): the
    /// function, or nil when the points don't settle one.
    static func thinPlate(_ pts: [SIMD2<Double>], _ v: [SIMD2<Double>]) -> ((SIMD2<Double>) -> SIMD2<Double>)? {
        let n = pts.count
        guard n >= 3 else { return nil }
        func u(_ r2: Double) -> Double { r2 > 1e-12 ? 0.5 * r2 * log(r2) : 0 }
        let m = n + 3
        var a = [Double](repeating: 0, count: m * m)
        var bx = [Double](repeating: 0, count: m), by = bx
        for r in 0..<n {
            for c in 0..<n {
                let d = pts[r] - pts[c]
                a[r * m + c] = u((d * d).sum())
            }
            a[r * m + n] = 1; a[r * m + n + 1] = pts[r].x; a[r * m + n + 2] = pts[r].y
            a[n * m + r] = 1; a[(n + 1) * m + r] = pts[r].x; a[(n + 2) * m + r] = pts[r].y
            bx[r] = v[r].x; by[r] = v[r].y
        }
        // Gaussian elimination with partial pivoting, both sides at once.
        for col in 0..<m {
            var best = col
            for r in (col + 1)..<max(m, col + 1) where abs(a[r * m + col]) > abs(a[best * m + col]) { best = r }
            guard abs(a[best * m + col]) > 1e-12 else { return nil }
            if best != col {
                for c in 0..<m { a.swapAt(col * m + c, best * m + c) }
                bx.swapAt(col, best); by.swapAt(col, best)
            }
            let p = a[col * m + col]
            for r in (col + 1)..<max(m, col + 1) {
                let f = a[r * m + col] / p
                if f == 0 { continue }
                for c in col..<m { a[r * m + c] -= f * a[col * m + c] }
                bx[r] -= f * bx[col]; by[r] -= f * by[col]
            }
        }
        var wx = [Double](repeating: 0, count: m), wy = wx
        for r in stride(from: m - 1, through: 0, by: -1) {
            var sx = bx[r], sy = by[r]
            for c in (r + 1)..<max(m, r + 1) { sx -= a[r * m + c] * wx[c]; sy -= a[r * m + c] * wy[c] }
            wx[r] = sx / a[r * m + r]; wy[r] = sy / a[r * m + r]
        }
        guard wx.allSatisfy({ $0.isFinite }), wy.allSatisfy({ $0.isFinite }) else { return nil }
        return { q in
            var x = wx[n] + wx[n + 1] * q.x + wx[n + 2] * q.y
            var y = wy[n] + wy[n + 1] * q.x + wy[n + 2] * q.y
            for k in 0..<n {
                let d = q - pts[k]
                let w = u((d * d).sum())
                x += wx[k] * w; y += wy[k] * w
            }
            return SIMD2<Double>(x, y)
        }
    }
}

/// What the scissors did with the marks they lifted.
public enum LiftMode: UInt8 {
    /// Placed again where `to` says.
    case move = 0
    /// Put back where they were, and a copy placed where `to` says.
    case copy = 1
    /// Taken off the page (`to` is unused).
    case remove = 2
}

/// A pasted or dropped image, as its encoded file (PNG or JPEG).
public struct PlacedImage {
    public var data: [UInt8]
    public var width: Int
    public var height: Int

    public init(data: [UInt8], width: Int, height: Int) {
        self.data = data
        self.width = width
        self.height = height
    }
}

/// One pull of the tear tool across a floating piece: its path, and the
/// tool's radius at each point (x, y, radius). In the units of the piece
/// it tore: a lift's outline (reference pixels), an image's pixels.
/// Where it passed the piece is gone; its edges look torn (see
/// Renderer.tear). The same strokes always tear the same way.
public struct TearStroke: Equatable {
    public var points: [SIMD3<Float>]
    /// How large the torn edge's wander and fibres are, against the
    /// usual (1): the Tear scale slider.
    public var scale: Float

    public init(points: [SIMD3<Float>], scale: Float = 1) {
        self.points = points
        self.scale = scale
    }
}

/// A stamp pressed onto the page (the stamp tool; see Renderer.printStamp).
public struct StampPrint {
    /// The stamp's face: a square picture (PNG), dark where the rubber
    /// stands.
    public var face: PlacedImage
    /// Where its middle landed (reference pixels), how wide it is
    /// (reference pixels) and how far it is turned (radians).
    public var center: SIMD2<Float>
    public var side: Float
    public var rotation: Float
    /// The ink: its colour (linear RGB), how much of it the pad gave the
    /// rubber (0...1), and the seed of the press's lean, grit and mottle.
    public var color: SIMD3<Float>
    public var ink: Float
    public var seed: Float

    public init(face: PlacedImage, center: SIMD2<Float>, side: Float, rotation: Float, color: SIMD3<Float>,
                ink: Float, seed: Float) {
        self.face = face
        self.center = center
        self.side = side
        self.rotation = rotation
        self.color = color
        self.ink = ink
        self.seed = seed
    }
}

public enum DocumentEvent {
    case stroke(RecordedStroke)
    case dry(time: Double)
    case surface(kind: Int, time: Double)
    /// How long a typical ink stroke stays wet from here on, in seconds
    /// (nil: the paper's natural drying).
    case dryTime(seconds: Float?, time: Double)
    /// The move tool: everything dries, then the marks slide by `offset`
    /// reference pixels over the paper (what passes the edge is cut off).
    case move(offset: SIMD2<Float>, time: Double)
    /// An image placed on the page: the ink dries (and the paint, if
    /// `at.keepsPaintWet` is false; otherwise only the paint under the
    /// image dries), then it is printed over the marks (opaque where it is
    /// opaque), less what was torn off it.
    case image(PlacedImage, at: Placement, tears: [TearStroke], time: Double)
    /// The scissors: the ink dries (and the paint, if `to.keepsPaintWet` is
    /// false; otherwise wet paint is lifted and placed wet, mixing into wet
    /// paint where it lands), the marks inside `outline`
    /// (reference pixels) are lifted and placed again (or copied, or
    /// removed: see `LiftMode`). The piece is the outline's bounding box, a
    /// canvas pixel more each way, cut to the canvas; its centre lands at
    /// `to.center`. What `tears` took off the piece is not placed (it
    /// leaves the page), and a copy's original goes back whole.
    case lift(outline: [SIMD2<Float>], to: Placement, mode: LiftMode, tears: [TearStroke], time: Double)
    /// A stamp printed over the marks (the ink dries first).
    case stamp(StampPrint, time: Double)

    /// Document time at which the event starts.
    public var time: Double {
        switch self {
        case .stroke(let s): return s.samples.first?.timestamp ?? 0
        case .dry(let t): return t
        case .surface(_, let t): return t
        case .dryTime(_, let t): return t
        case .move(_, let t): return t
        case .image(_, _, _, let t): return t
        case .lift(_, _, _, _, let t): return t
        case .stamp(_, let t): return t
        }
    }

    /// Carries marks to places a crop cannot follow (turned, scaled or
    /// from anywhere on the page).
    var placesMarks: Bool {
        switch self {
        case .image, .lift: return true
        default: return false
        }
    }
}

public final class StrokeDocument {
    /// Identifies the document's file in the library.
    public var id = UUID()
    /// When the drawing last changed.
    public var modified = Date()
    /// Size in reference pixels.
    public var size: SIMD2<Float>
    /// Where this document sits on the (unbounded) sheet of paper, in
    /// reference pixels. Cropping moves it, so the paper grain stays put.
    public var paperOrigin: SIMD2<Float>
    /// Paper at the start of the document (later changes are events).
    public var surface: Int
    /// Dry time at the start of the document (later changes are events).
    public var dryTime: Float?
    /// Dry time after the last change.
    public var currentDryTime: Float? {
        for e in events.reversed() { if case .dryTime(let s, _) = e { return s } }
        return dryTime
    }
    /// Paper after the last change.
    public var currentSurface: Int {
        for e in events.reversed() { if case .surface(let k, _) = e { return k } }
        return surface
    }
    /// Canvas pixels per reference pixel when rendered: stroke geometry.
    public private(set) var scale: Float
    /// Canvas pixels per reference pixel of paper: paper grain and the
    /// physical scale of the paint. Equal to `scale` unless cropped.
    public private(set) var density: Float
    /// How much larger the strokes are drawn than on the paper they were
    /// made on (1 except after a magnifying crop).
    public var magnification: Float { scale / density }
    public var name: String
    /// Document time when it was last shown (a redraw catches up to it).
    public var elapsed: Double = 0

    public private(set) var events: [DocumentEvent] = []
    private var ids: [Int] = []
    private var nextID = 0
    // Events Undo can still remove, most recent last (the renderer keeps
    // up to this many undo levels, a stroke, Dry or move each, fewer when
    // they hold more than its memory budget).
    private var undoable: [Int] = []
    /// What Undo took away, newest last, with where it stood (Redo puts
    /// it back); anything new that Undo could take clears it.
    private var redoable: [(index: Int, id: Int, event: DocumentEvent)] = []
    public static let undoLevels = 50
    private var openStroke: Int?

    public init(name: String, size: SIMD2<Float>, scale: Float, surface: Int,
                paperOrigin: SIMD2<Float> = SIMD2<Float>(0, 0), density: Float? = nil) {
        self.name = name
        self.size = size
        self.scale = scale
        self.density = density ?? scale
        self.surface = surface
        self.paperOrigin = paperOrigin
    }

    /// Render at a new scale (Resize): the paper's density changes with it,
    /// so the result looks the same, with more or fewer pixels.
    public func setScale(_ s: Float) {
        modified = Date()
        density *= s / scale
        scale = s
    }

    /// Canvas size in pixels at the document's scale.
    public var canvasSize: (width: Int, height: Int) {
        StrokeDocument.canvasSize(size: size, scale: scale)
    }

    public static func canvasSize(size: SIMD2<Float>, scale: Float) -> (width: Int, height: Int) {
        (max(1, Int((size.x * scale).rounded())), max(1, Int((size.y * scale).rounded())))
    }

    public var isEmpty: Bool { events.isEmpty }
    public var duration: Double {
        events.reduce(0) { t, e in
            if case .stroke(let s) = e { return max(t, s.samples.last?.timestamp ?? 0) }
            return max(t, e.time)
        }
    }

    // MARK: Recording (reference pixels, document seconds)

    private func append(_ e: DocumentEvent, undoable isUndoable: Bool) {
        modified = Date()
        events.append(e)
        ids.append(nextID)
        if isUndoable {
            undoable.append(nextID)
            if undoable.count > StrokeDocument.undoLevels { undoable.removeFirst() }
            redoable.removeAll()
        }
        nextID += 1
    }

    public func beginStroke(tool: RecordedTool, sample: StylusSample) {
        endStroke()
        append(.stroke(RecordedStroke(tool: tool, samples: [sample])), undoable: true)
        openStroke = events.count - 1
    }

    public func addSample(_ sample: StylusSample) {
        guard let i = openStroke, case .stroke(var s) = events[i] else { return }
        modified = Date()
        s.samples.append(sample)
        events[i] = .stroke(s)
    }

    public func endStroke() { openStroke = nil }

    public func recordDry(time: Double) {
        endStroke()
        append(.dry(time: time), undoable: true)
    }

    public func recordSurface(_ kind: Int, time: Double) {
        endStroke()
        // A slider dragged in the canvas settings changes the paper many
        // times over: nothing came between, so the last change gives way.
        if case .surface = events.last {
            modified = Date()
            events[events.count - 1] = .surface(kind: kind, time: time)
            return
        }
        append(.surface(kind: kind, time: time), undoable: false)
    }

    public func recordMove(_ offset: SIMD2<Float>, time: Double) {
        endStroke()
        append(.move(offset: offset, time: time), undoable: true)
    }

    public func recordImage(_ image: PlacedImage, at placement: Placement, tears: [TearStroke] = [],
                            time: Double) {
        endStroke()
        append(.image(image, at: placement, tears: tears, time: time), undoable: true)
    }

    public func recordLift(outline: [SIMD2<Float>], to placement: Placement, mode: LiftMode = .move,
                           tears: [TearStroke] = [], time: Double) {
        endStroke()
        append(.lift(outline: outline, to: placement, mode: mode, tears: tears, time: time), undoable: true)
    }

    public func recordStamp(_ print: StampPrint, time: Double) {
        endStroke()
        append(.stamp(print, time: time), undoable: true)
    }

    public func recordDryTime(_ seconds: Float?, time: Double) {
        endStroke()
        append(.dryTime(seconds: seconds, time: time), undoable: false)
    }

    /// Mirrors the renderer's Undo: removes the latest stroke, Dry, move or placement that
    /// is still within the undo levels.
    public func undo() {
        endStroke()
        guard let id = undoable.popLast(), let i = ids.firstIndex(of: id) else { return }
        modified = Date()
        redoable.append((i, id, events[i]))
        events.remove(at: i)
        ids.remove(at: i)
    }

    /// Whether Undo has something to take back.
    public var canUndo: Bool { !undoable.isEmpty }

    /// Whether Redo has something to put back.
    public var canRedo: Bool { !redoable.isEmpty }

    /// Mirrors the renderer's Redo: puts back what the latest Undo took,
    /// where it stood (only paper and dry-time changes, which Undo passes
    /// over, can have come since), undoable again.
    public func redo() {
        endStroke()
        guard let r = redoable.popLast() else { return }
        modified = Date()
        let i = min(r.index, events.count)
        events.insert(r.event, at: i)
        ids.insert(r.id, at: i)
        undoable.append(r.id)
        if undoable.count > StrokeDocument.undoLevels { undoable.removeFirst() }
    }

    /// The renderer could not keep what Redo needs: nothing to redo here
    /// either.
    public func clearRedo() { redoable.removeAll() }

    public func clear() {
        modified = Date()
        dryTime = currentDryTime
        events.removeAll()
        ids.removeAll()
        undoable.removeAll()
        redoable.removeAll()
        openStroke = nil
    }

    /// After a redraw the renderer's undo levels hold the last strokes or
    /// Dry of the replay; make Undo here match them.
    public func resetUndoToEnd(levels: Int = StrokeDocument.undoLevels) {
        undoable = []
        redoable = []
        guard levels > 0 else { return }
        for (i, e) in events.enumerated().reversed() {
            switch e {
            case .surface, .dryTime: continue
            default: break
            }
            undoable.insert(ids[i], at: 0)
            if undoable.count == min(levels, StrokeDocument.undoLevels) { break }
        }
    }

    /// The renderer let go of its oldest undo levels (to stay within its
    /// memory budget): the oldest events here stop being undoable too.
    public func dropOldestUndo(_ count: Int = 1) {
        undoable.removeFirst(min(count, undoable.count))
    }

    /// Opened from a saved canvas: the renderer has no undo levels yet, so
    /// nothing from before is undoable here either.
    public func clearUndo() {
        endStroke()
        undoable.removeAll()
        redoable.removeAll()
    }

    // MARK: New resolutions and regions

    /// Same document redrawn so that it fits `width` x `height` canvas
    /// pixels, keeping its aspect ratio (the tighter side wins).
    public func scaleToFit(width: Int, height: Int) -> Float {
        min(Float(width) / size.x, Float(height) / size.y)
    }

    /// A document showing only `rect` (reference pixels, in this document's
    /// frame) whose long edge is rendered at `longEdge` canvas pixels.
    /// The paper keeps the density it has on a canvas of `longEdge` pixels
    /// for this whole document, so only the strokes are magnified.
    ///
    /// `onlyInside` (faster): each stroke keeps just the stretches that
    /// pass near the region, resumed with the brush load and travel they
    /// had there; strokes that never come near are left out. Paint or ink
    /// carried in from far outside the region is then missing. Otherwise
    /// every stroke is redrawn whole.
    public func cropped(origin: SIMD2<Float>, size cropSize: SIMD2<Float>, longEdge: Int,
                        name: String, onlyInside: Bool = true) -> StrokeDocument {
        let s = Float(longEdge) / max(cropSize.x, cropSize.y)
        let fullLong = Float(max(canvasSize.width, canvasSize.height))
        let doc = StrokeDocument(name: name, size: cropSize, scale: s, surface: surface,
                                 paperOrigin: paperOrigin + origin,
                                 density: density * Float(longEdge) / fullLong)
        doc.dryTime = dryTime
        // How far later moves carry each event's marks: a stroke moved into
        // the region counts as near it.
        var later = [SIMD2<Float>](repeating: SIMD2<Float>(0, 0), count: events.count)
        var carried = SIMD2<Float>(0, 0)
        for i in events.indices.reversed() {
            later[i] = carried
            if case .move(let offset, _) = events[i] { carried += offset }
        }
        // Marks lifted or turned into the region can come from anywhere
        // before it: strokes up to the last placement are kept whole.
        let lastPlacement = events.lastIndex(where: { $0.placesMarks }) ?? -1
        for (i, e) in events.enumerated() {
            switch e {
            case .stroke(let stroke):
                var parts = [stroke]
                if onlyInside && i > lastPlacement {
                    let here = StrokeDocument.parts(of: stroke, near: origin, size: cropSize)
                    var there: [RecordedStroke] = []
                    if later[i] != SIMD2<Float>(0, 0) {
                        var moved = stroke
                        for j in moved.samples.indices { moved.samples[j].position += later[i] }
                        there = StrokeDocument.parts(of: moved, near: origin, size: cropSize)
                        for k in there.indices {
                            for j in there[k].samples.indices { there[k].samples[j].position -= later[i] }
                        }
                    }
                    // Near the region both before and after a move: keep it whole.
                    parts = there.isEmpty ? here : here.isEmpty ? there : [stroke]
                }
                for var part in parts {
                    for i in part.samples.indices { part.samples[i].position -= origin }
                    doc.append(.stroke(part), undoable: false)
                }
            case .dry, .surface, .dryTime, .move:
                doc.append(e, undoable: false)
            case .image(let image, var at, let tears, let time):
                at.center -= origin
                doc.append(.image(image, at: at, tears: tears, time: time), undoable: false)
            case .lift(let outline, var to, let mode, let tears, let time):
                to.center -= origin
                // A lift's tears are in the outline's units, so they move with it.
                let moved = tears.map { t in
                    TearStroke(points: t.points.map { SIMD3<Float>($0.x - origin.x, $0.y - origin.y, $0.z) },
                               scale: t.scale)
                }
                doc.append(.lift(outline: outline.map { $0 - origin }, to: to, mode: mode, tears: moved,
                                 time: time), undoable: false)
            case .stamp(var print, let time):
                print.center -= origin
                doc.append(.stamp(print, time: time), undoable: false)
            }
        }
        doc.resetUndoToEnd()
        return doc
    }

    /// The stretches of `stroke` within reach of a region: runs of samples
    /// inside it (plus a margin for the brush and a little ink flow), each
    /// with one sample before and after so it enters and leaves along its
    /// path. A stretch that does not start at the stroke's beginning resumes
    /// with the brush load and travel the whole stroke had there.
    static func parts(of stroke: RecordedStroke, near origin: SIMD2<Float>,
                      size: SIMD2<Float>) -> [RecordedStroke] {
        let margin = stroke.tool.radius * 3 + 40
        let lo = origin - margin, hi = origin + size + margin
        let samples = stroke.samples
        func near(_ p: StylusSample) -> Bool {
            p.position.x > lo.x && p.position.y > lo.y && p.position.x < hi.x && p.position.y < hi.y
        }
        var runs: [ClosedRange<Int>] = []
        var start: Int?
        for i in samples.indices {
            if near(samples[i]) {
                if start == nil { start = i }
            } else if let s0 = start {
                runs.append(s0...(i - 1))
                start = nil
            }
        }
        if let s0 = start { runs.append(s0...(samples.count - 1)) }
        guard !runs.isEmpty else { return [] }
        if runs.count == 1 && runs[0] == samples.indices.lowerBound...(samples.count - 1) { return [stroke] }

        // Brush state along the stroke, from the same stroke engine the
        // renderer uses (load drains with distance and, for ink, time).
        let engine = StrokeEngine()
        let config = BrushConfig(kind: stroke.tool.kind, radius: stroke.tool.radius,
                                 load: stroke.tool.kind == .ink ? max(stroke.tool.load, stroke.tool.water) : stroke.tool.load,
                                 seed: stroke.tool.seed, resume: stroke.resume,
                                 neverDry: stroke.tool.kind == .ink && StrokeEngine.inkNeverDries(load: stroke.tool.load))
        var state: [StrokeResume] = []
        engine.begin(samples[0], config: config)
        state.append(StrokeResume(reservoir: engine.currentReservoir, travel: engine.currentTravel))
        for p in samples.dropFirst() {
            engine.add(p)
            _ = engine.drainDabs()
            state.append(StrokeResume(reservoir: engine.currentReservoir, travel: engine.currentTravel))
        }
        return runs.map { run in
            let a = max(run.lowerBound - 1, 0), b = min(run.upperBound + 1, samples.count - 1)
            return RecordedStroke(tool: stroke.tool, samples: Array(samples[a...b]),
                                  resume: a == 0 ? stroke.resume : state[a])
        }
    }
}

// MARK: - Files

/// A document's file: a small binary header, then its events. Little
/// endian throughout. Undo is not kept; a document opened from a file can
/// undo its last strokes as after a redraw.
extension StrokeDocument {
    private static let magic: UInt32 = 0x544C_5053   // "SPLT"
    // 2: move events. 3: eraser and solvent strokes (bit 1 of the tool flags).
    // 4: placed images and the scissors. 5: the scissors' Copy and Remove
    // (event 7: a lift with its mode; a plain move is still event 6).
    // 6: torn pieces (events 8 and 9: an image or a lift with its tears).
    // 7: each pull's tear scale (an f32 after its point count).
    // 8: recoloured and repeated pieces (events 10 and 11: an image or a
    // lift with its tears and its style; see write(_ style:)).
    // 9: wet paint kept wet by the scissors and placed images (events 12
    // and 13: as 10 and 11; events 5 to 11 dried everything first), and
    // copies that overlap (a negative gap).
    // 10: grids of copies reshaped by dragging them (skewed, or pinned in
    // Distort; a style's grid flag 2, see write(_ style:)).
    // 11: a paper whose printed pattern is faded (its opacity below 100%):
    // the kind's bits above 32 as a byte after each surface kind.
    // 12: pencil grades (flag 4 of a stroke's tool).
    // 13: stamps (event 14: a stamp with its face; event 15: a stamp whose
    // face is an earlier stamp's, by that event's number).
    // 14: copies turned or sized at random (a style's grid kind 3, see
    // write(_ style:)).
    // A document with no tears is still written as version 5, so the
    // versions before tearing still open it.
    private static let fileVersion: UInt32 = 14

    public enum FileError: Error { case notADocument, newerVersion, damaged }

    public func encoded() -> Data {
        var w = ByteWriter()
        let torn = events.contains { e in
            switch e {
            case .image(_, _, let tears, _), .lift(_, _, _, let tears, _): return !tears.isEmpty
            default: return false
            }
        }
        let styled = events.contains { e in
            switch e {
            case .image(_, let at, _, _), .lift(_, let at, _, _, _): return !at.style.isPlain
            default: return false
            }
        }
        let wet = events.contains { e in
            switch e {
            case .image(_, let at, _, _), .lift(_, let at, _, _, _): return at.keepsPaintWet
            default: return false
            }
        }
        let overlapping = events.contains { e in
            switch e {
            case .image(_, let at, _, _), .lift(_, let at, _, _, _):
                guard let g = at.style.grid else { return false }
                return g.gap.x < 0 || g.gap.y < 0
            default: return false
            }
        }
        let shaped = events.contains { e in
            switch e {
            case .image(_, let at, _, _), .lift(_, let at, _, _, _): return at.style.grid?.isShaped == true
            default: return false
            }
        }
        // A surface kind past 32 bits (a faded pattern).
        let faded = surface >> 32 != 0 || events.contains { e in
            if case .surface(let k, _) = e { return k >> 32 != 0 }
            return false
        }
        // Pencil strokes with a grade (flag 4, the grade in the paint
        // density's place).
        let graded = events.contains { e in
            if case .stroke(let s) = e { return s.tool.hardness != nil }
            return false
        }
        let stamped = events.contains { e in
            if case .stamp = e { return true }
            return false
        }
        let jittered = events.contains { e in
            switch e {
            case .image(_, let at, _, _), .lift(_, let at, _, _, _): return at.style.grid?.isJittered == true
            default: return false
            }
        }
        let version: UInt32 = jittered ? 14 : stamped ? 13 : graded ? 12 : faded ? 11 : shaped ? 10 : wet || overlapping ? 9 : styled ? 8 : torn ? 7 : 5
        func writeSurface(_ k: Int) {
            w.i32(Int32(truncatingIfNeeded: k))
            if version >= 11 { w.u8(UInt8(truncatingIfNeeded: (k >> 32) & 0xFF)) }
        }
        w.u32(Self.magic)
        w.u32(version)
        withUnsafeBytes(of: id.uuid) { w.data.append(contentsOf: $0) }
        w.f64(modified.timeIntervalSince1970)
        w.string(name)
        w.f32(size.x); w.f32(size.y)
        w.f32(paperOrigin.x); w.f32(paperOrigin.y)
        writeSurface(surface)
        w.f32(dryTime ?? .nan)
        w.f32(scale); w.f32(density)
        w.f64(elapsed)
        w.u32(UInt32(events.count))
        // Each stamp face once: later prints of it name the first.
        var faces: [[UInt8]: Int] = [:]
        for (index, e) in events.enumerated() {
            switch e {
            case .stroke(let s):
                w.u8(0)
                let t = s.tool
                w.u8(UInt8(t.kind.rawValue))
                for v in [t.radius, t.load, t.water, t.presence, t.hardness ?? t.paintDensity,
                          t.color.x, t.color.y, t.color.z, t.seed, t.shape] { w.f32(v) }
                w.u8((t.soluble ? 1 : 0) | (t.erase ? 2 : 0) | (t.hardness != nil ? 4 : 0))
                if let r = s.resume { w.u8(1); w.f32(r.reservoir); w.f32(r.travel) } else { w.u8(0) }
                w.u32(UInt32(s.samples.count))
                for p in s.samples {
                    w.f32(p.position.x); w.f32(p.position.y); w.f32(p.force); w.f32(p.altitude)
                    w.f32(p.azimuth.x); w.f32(p.azimuth.y); w.f64(p.timestamp)
                }
            case .dry(let time):
                w.u8(1); w.f64(time)
            case .surface(let kind, let time):
                w.u8(2); writeSurface(kind); w.f64(time)
            case .dryTime(let seconds, let time):
                w.u8(3); w.f32(seconds ?? .nan); w.f64(time)
            case .move(let offset, let time):
                w.u8(4); w.f32(offset.x); w.f32(offset.y); w.f64(time)
            case .image(let image, let at, let tears, let time) where at.keepsPaintWet || !at.style.isPlain:
                w.u8(at.keepsPaintWet ? 12 : 10); Self.write(at, to: &w); Self.write(at.style, to: &w)
                w.u32(UInt32(image.width)); w.u32(UInt32(image.height))
                w.u32(UInt32(image.data.count)); w.data.append(contentsOf: image.data)
                Self.write(tears, to: &w)
                w.f64(time)
            case .lift(let outline, let to, let mode, let tears, let time) where to.keepsPaintWet || !to.style.isPlain:
                w.u8(to.keepsPaintWet ? 13 : 11); w.u8(mode.rawValue)
                Self.write(to, to: &w); Self.write(to.style, to: &w)
                w.u32(UInt32(outline.count))
                for p in outline { w.f32(p.x); w.f32(p.y) }
                Self.write(tears, to: &w)
                w.f64(time)
            case .image(let image, let at, let tears, let time):
                w.u8(tears.isEmpty ? 5 : 8); Self.write(at, to: &w)
                w.u32(UInt32(image.width)); w.u32(UInt32(image.height))
                w.u32(UInt32(image.data.count)); w.data.append(contentsOf: image.data)
                if !tears.isEmpty { Self.write(tears, to: &w) }
                w.f64(time)
            case .lift(let outline, let to, let mode, let tears, let time):
                if !tears.isEmpty {
                    w.u8(9); w.u8(mode.rawValue)
                } else if mode == .move {
                    w.u8(6)
                } else {
                    w.u8(7); w.u8(mode.rawValue)
                }
                Self.write(to, to: &w)
                w.u32(UInt32(outline.count))
                for p in outline { w.f32(p.x); w.f32(p.y) }
                if !tears.isEmpty { Self.write(tears, to: &w) }
                w.f64(time)
            case .stamp(let s, let time):
                let earlier = faces[s.face.data]
                w.u8(earlier == nil ? 14 : 15)
                for v in [s.center.x, s.center.y, s.side, s.rotation, s.color.x, s.color.y, s.color.z, s.ink, s.seed] {
                    w.f32(v)
                }
                if let i = earlier {
                    w.u32(UInt32(i))
                } else {
                    faces[s.face.data] = index
                    w.u32(UInt32(s.face.width)); w.u32(UInt32(s.face.height))
                    w.u32(UInt32(s.face.data.count)); w.data.append(contentsOf: s.face.data)
                }
                w.f64(time)
            }
        }
        return w.data
    }

    public static func decode(_ data: Data) throws -> StrokeDocument {
        var r = ByteReader(data)
        guard try r.u32() == magic else { throw FileError.notADocument }
        let version = try r.u32()
        guard version <= fileVersion else { throw FileError.newerVersion }
        let idBytes = try r.bytes(16)
        let uuid: uuid_t = idBytes.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
        let modified = Date(timeIntervalSince1970: try r.f64())
        let name = try r.string()
        let size = SIMD2<Float>(try r.f32(), try r.f32())
        let origin = SIMD2<Float>(try r.f32(), try r.f32())
        // The low 32 bits as a non-negative Int (bit 31 is never set), then
        // from version 11 the bits above.
        func readSurface() throws -> Int {
            let low = Int(try r.i32())
            return version >= 11 ? low | Int(try r.u8()) << 32 : low
        }
        let surface = try readSurface()
        let dry = try r.f32()
        let scale = try r.f32(), density = try r.f32()
        let elapsed = try r.f64()
        guard size.x > 0, size.y > 0, scale > 0, density > 0 else { throw FileError.damaged }
        let doc = StrokeDocument(name: name, size: size, scale: scale, surface: surface,
                                 paperOrigin: origin, density: density)
        doc.id = UUID(uuid: uuid)
        doc.dryTime = dry.isNaN ? nil : dry
        doc.elapsed = elapsed
        let count = Int(try r.u32())
        var faces: [Int: PlacedImage] = [:]
        for index in 0..<count {
            let tag = try r.u8()
            switch tag {
            case 0:
                guard let kind = ToolKind(rawValue: Int(try r.u8())) else { throw FileError.damaged }
                var v: [Float] = []
                for _ in 0..<10 { v.append(try r.f32()) }
                let flags = try r.u8()
                let graded = flags & 4 != 0 && kind == .pencil
                let tool = RecordedTool(kind: kind, radius: v[0], load: v[1], water: v[2], presence: v[3],
                                        paintDensity: graded ? 0.5 : v[4], color: SIMD3(v[5], v[6], v[7]),
                                        seed: v[8], shape: v[9], soluble: flags & 1 != 0, erase: flags & 2 != 0,
                                        hardness: graded ? v[4] : nil)
                var resume: StrokeResume?
                if try r.u8() != 0 { resume = StrokeResume(reservoir: try r.f32(), travel: try r.f32()) }
                let n = Int(try r.u32())
                guard n <= r.remaining / 32 else { throw FileError.damaged }
                var samples: [StylusSample] = []
                samples.reserveCapacity(n)
                for _ in 0..<n {
                    let p = SIMD2<Float>(try r.f32(), try r.f32())
                    let force = try r.f32(), altitude = try r.f32()
                    let az = SIMD2<Float>(try r.f32(), try r.f32())
                    samples.append(StylusSample(position: p, force: force, altitude: altitude,
                                                azimuth: az, timestamp: try r.f64()))
                }
                doc.append(.stroke(RecordedStroke(tool: tool, samples: samples, resume: resume)), undoable: false)
            case 1:
                doc.append(.dry(time: try r.f64()), undoable: false)
            case 2:
                let kind = try readSurface()
                doc.append(.surface(kind: kind, time: try r.f64()), undoable: false)
            case 3:
                let s = try r.f32()
                doc.append(.dryTime(seconds: s.isNaN ? nil : s, time: try r.f64()), undoable: false)
            case 4:
                let offset = SIMD2<Float>(try r.f32(), try r.f32())
                guard offset.x.isFinite, offset.y.isFinite else { throw FileError.damaged }
                doc.append(.move(offset: offset, time: try r.f64()), undoable: false)
            case 5, 8, 10, 12:
                guard tag < 12 || version >= 9 else { throw FileError.damaged }
                var at = try readPlacement(&r)
                if tag >= 10 { at.style = try readStyle(&r) }
                at.keepsPaintWet = tag == 12
                let width = Int(try r.u32()), height = Int(try r.u32())
                let n = Int(try r.u32())
                guard width > 0, height > 0, n <= r.remaining else { throw FileError.damaged }
                let image = PlacedImage(data: try r.bytes(n), width: width, height: height)
                let tears = tag != 5 ? try readTears(&r, scaled: version >= 7) : []
                doc.append(.image(image, at: at, tears: tears, time: try r.f64()), undoable: false)
            case 6, 7, 9, 11, 13:
                guard tag < 13 || version >= 9 else { throw FileError.damaged }
                var mode = LiftMode.move
                if tag != 6 {
                    guard let m = LiftMode(rawValue: try r.u8()) else { throw FileError.damaged }
                    mode = m
                }
                var to = try readPlacement(&r)
                if tag >= 11 { to.style = try readStyle(&r) }
                to.keepsPaintWet = tag == 13
                let n = Int(try r.u32())
                guard n >= 3, n <= r.remaining / 8 else { throw FileError.damaged }
                var outline: [SIMD2<Float>] = []
                outline.reserveCapacity(n)
                for _ in 0..<n {
                    let p = SIMD2<Float>(try r.f32(), try r.f32())
                    guard p.x.isFinite, p.y.isFinite else { throw FileError.damaged }
                    outline.append(p)
                }
                let tears = tag >= 9 ? try readTears(&r, scaled: version >= 7) : []
                doc.append(.lift(outline: outline, to: to, mode: mode, tears: tears, time: try r.f64()),
                           undoable: false)
            case 14, 15:
                guard version >= 13 else { throw FileError.damaged }
                var v: [Float] = []
                for _ in 0..<9 { v.append(try r.f32()) }
                guard v.allSatisfy({ $0.isFinite }), v[2] > 0 else { throw FileError.damaged }
                let face: PlacedImage
                if tag == 15 {
                    guard let f = faces[Int(try r.u32())] else { throw FileError.damaged }
                    face = f
                } else {
                    let width = Int(try r.u32()), height = Int(try r.u32())
                    let n = Int(try r.u32())
                    guard width > 0, height > 0, n <= r.remaining else { throw FileError.damaged }
                    face = PlacedImage(data: try r.bytes(n), width: width, height: height)
                    faces[index] = face
                }
                let print = StampPrint(face: face, center: SIMD2(v[0], v[1]), side: v[2], rotation: v[3],
                                       color: SIMD3(v[4], v[5], v[6]), ink: v[7], seed: v[8])
                doc.append(.stamp(print, time: try r.f64()), undoable: false)
            default:
                throw FileError.damaged
            }
        }
        doc.resetUndoToEnd()
        doc.modified = modified
        return doc
    }
}

extension StrokeDocument {
    fileprivate static func write(_ p: Placement, to w: inout ByteWriter) {
        w.f32(p.center.x); w.f32(p.center.y); w.f32(p.scale); w.f32(p.rotation)
    }

    /// The hue (f32), the tint (4 f32), then a u8: 1 when a grid follows
    /// (its first and last column and row, 4 i32, and its gap, 2 f32), 2
    /// when a reshaped grid follows (the same, then its skew, 4 f32, its
    /// mode, a u8, and its pins: a u32 count, then each pin's column and
    /// row, 2 i32, and offset, 2 f32), 3 when a grid with copies turned or
    /// sized at random follows (as 2, then a u8, 1 turned and 2 sized, and
    /// the seed, a u32).
    fileprivate static func write(_ style: PieceStyle, to w: inout ByteWriter) {
        w.f32(style.hue)
        for i in 0..<4 { w.f32(style.tint[i]) }
        if let g = style.grid {
            w.u8(g.isJittered ? 3 : g.isShaped ? 2 : 1)
            for v in [g.columns.lowerBound, g.columns.upperBound, g.rows.lowerBound, g.rows.upperBound] {
                w.i32(Int32(v))
            }
            w.f32(g.gap.x); w.f32(g.gap.y)
            if g.isShaped || g.isJittered {
                w.f32(g.skewX.x); w.f32(g.skewX.y); w.f32(g.skewY.x); w.f32(g.skewY.y)
                w.u8(g.mode.rawValue)
                w.u32(UInt32(g.pins.count))
                for p in g.pins {
                    w.i32(Int32(p.column)); w.i32(Int32(p.row))
                    w.f32(p.offset.x); w.f32(p.offset.y)
                }
            }
            if g.isJittered {
                w.u8((g.rotates ? 1 : 0) | (g.scales ? 2 : 0))
                w.u32(g.seed % PieceGrid.seedLimit)
            }
        } else {
            w.u8(0)
        }
    }

    fileprivate static func readStyle(_ r: inout ByteReader) throws -> PieceStyle {
        var style = PieceStyle()
        style.hue = try r.f32()
        for i in 0..<4 { style.tint[i] = try r.f32() }
        guard style.hue.isFinite, style.tint.x.isFinite, style.tint.y.isFinite, style.tint.z.isFinite,
              style.tint.w.isFinite else { throw FileError.damaged }
        let kind = try r.u8()
        if kind != 0 {
            guard kind <= 3 else { throw FileError.damaged }
            let c0 = Int(try r.i32()), c1 = Int(try r.i32()), r0 = Int(try r.i32()), r1 = Int(try r.i32())
            let gap = SIMD2<Float>(try r.f32(), try r.f32())
            guard c0 <= 0, c1 >= 0, r0 <= 0, r1 >= 0, c1 - c0 < PieceGrid.maxCopies, r1 - r0 < PieceGrid.maxCopies,
                  (c1 - c0 + 1) * (r1 - r0 + 1) <= PieceGrid.maxCopies,
                  gap.x.isFinite, gap.y.isFinite, gap.x >= PieceGrid.minGap, gap.y >= PieceGrid.minGap else { throw FileError.damaged }
            var g = PieceGrid(columns: c0...c1, rows: r0...r1, gap: gap)
            if kind >= 2 {
                let k = try [r.f32(), r.f32(), r.f32(), r.f32()]
                guard k.allSatisfy({ $0.isFinite && abs($0) < 1000 }),
                      let mode = PieceGrid.Mode(rawValue: try r.u8()) else { throw FileError.damaged }
                g.skewX = SIMD2<Float>(k[0], k[1])
                g.skewY = SIMD2<Float>(k[2], k[3])
                g.mode = mode
                let n = Int(try r.u32())
                guard n <= PieceGrid.maxCopies, n <= r.remaining / 16 else { throw FileError.damaged }
                for _ in 0..<n {
                    let i = Int(try r.i32()), j = Int(try r.i32())
                    let o = SIMD2<Float>(try r.f32(), try r.f32())
                    guard o.x.isFinite, o.y.isFinite, abs(o.x) < 1000, abs(o.y) < 1000 else { throw FileError.damaged }
                    g.pins.append(PieceGrid.Pin(column: i, row: j, offset: o))
                }
            }
            if kind == 3 {
                let flags = try r.u8()
                g.rotates = flags & 1 != 0
                g.scales = flags & 2 != 0
                g.seed = try r.u32() % PieceGrid.seedLimit
            }
            style.grid = g
        }
        return style
    }

    fileprivate static func write(_ tears: [TearStroke], to w: inout ByteWriter) {
        w.u32(UInt32(tears.count))
        for t in tears {
            w.u32(UInt32(t.points.count))
            w.f32(t.scale)
            for p in t.points { w.f32(p.x); w.f32(p.y); w.f32(p.z) }
        }
    }

    fileprivate static func readTears(_ r: inout ByteReader, scaled: Bool) throws -> [TearStroke] {
        let count = Int(try r.u32())
        guard count <= r.remaining / 4 else { throw FileError.damaged }
        var tears: [TearStroke] = []
        for _ in 0..<count {
            let n = Int(try r.u32())
            guard n >= 1, n <= r.remaining / 12 else { throw FileError.damaged }
            let scale = scaled ? try r.f32() : 1
            guard scale.isFinite, scale > 0 else { throw FileError.damaged }
            var points: [SIMD3<Float>] = []
            points.reserveCapacity(n)
            for _ in 0..<n {
                let p = SIMD3<Float>(try r.f32(), try r.f32(), try r.f32())
                guard p.x.isFinite, p.y.isFinite, p.z.isFinite, p.z >= 0 else { throw FileError.damaged }
                points.append(p)
            }
            tears.append(TearStroke(points: points, scale: scale))
        }
        return tears
    }

    fileprivate static func readPlacement(_ r: inout ByteReader) throws -> Placement {
        let p = Placement(center: SIMD2<Float>(try r.f32(), try r.f32()), scale: try r.f32(), rotation: try r.f32())
        guard p.center.x.isFinite, p.center.y.isFinite, p.scale.isFinite, p.scale > 0, p.rotation.isFinite else {
            throw FileError.damaged
        }
        return p
    }
}

private struct ByteWriter {
    var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func i32(_ v: Int32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
    mutating func f64(_ v: Double) { withUnsafeBytes(of: v.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
    mutating func string(_ s: String) {
        let bytes = Array(s.utf8)
        u32(UInt32(bytes.count))
        data.append(contentsOf: bytes)
    }
}

private struct ByteReader {
    private let buf: [UInt8]
    private var at = 0
    init(_ data: Data) { buf = [UInt8](data) }
    var remaining: Int { buf.count - at }

    mutating func bytes(_ n: Int) throws -> [UInt8] {
        guard n >= 0, n <= remaining else { throw StrokeDocument.FileError.damaged }
        defer { at += n }
        return Array(buf[at..<(at + n)])
    }
    mutating func u8() throws -> UInt8 { try bytes(1)[0] }
    mutating func u32() throws -> UInt32 {
        let b = try bytes(4)
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }
    mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }
    mutating func f32() throws -> Float { Float(bitPattern: try u32()) }
    mutating func f64() throws -> Double {
        let lo = UInt64(try u32()), hi = UInt64(try u32())
        return Double(bitPattern: lo | hi << 32)
    }
    mutating func string() throws -> String {
        let n = Int(try u32())
        guard let s = String(bytes: try bytes(n), encoding: .utf8) else { throw StrokeDocument.FileError.damaged }
        return s
    }
}
