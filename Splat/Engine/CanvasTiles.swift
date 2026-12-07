// CPU scheduling for the Metal tile kernels. Indices are row-major.
import Foundation

struct PixelRect {
    var x0: Int, y0: Int, x1: Int, y1: Int
    var width: Int { max(0, x1 - x0) }
    var height: Int { max(0, y1 - y0) }
    var isEmpty: Bool { x1 <= x0 || y1 <= y0 }
}

struct CanvasTiles {
    let width: Int, height: Int, side: Int
    let columns: Int, rows: Int
    var count: Int { columns * rows }

    init(width: Int, height: Int, side: Int) {
        self.width = width
        self.height = height
        self.side = side
        columns = (width + side - 1) / side
        rows = (height + side - 1) / side
    }

    // Bounding box of the oriented contact ellipse in SplatCore.h, including
    // the displaced centre when shading with the side or dragging a wet nib.
    /// `pencilHardness`: a graded pencil's hardness (pencilDabGraded), nil
    /// for the pencil before grades and the eraser end.
    func contact(_ dab: Dab, kind: ToolKind, radius: Float, pencilHardness: Float? = nil) -> PixelRect {
        var centre = dab.pos
        let extent: SIMD2<Float>
        switch kind {
        case .pencil:
            let tilt = min(max((1.15 - dab.altitude) / 0.80, 0), 1)
            let p = min(max(dab.pressure, 0), 1)
            var r = radius * (0.52 + 0.48 * p)
            // A graded lead: pencilTipRadius, its wandering outline
            // (PENCIL_EDGE_WANDER) and the crumbs past it (PENCIL_CRUMB_Q).
            var outer: Float = 1
            if let h = pencilHardness.map({ min(max($0, 0), 1) }) {
                r = radius * ((0.52 + 0.2 * h) + (0.48 - 0.2 * h) * p) * (1 + 0.22 * (1 - h) * p * p)
                outer = 1.12 * Float(1.5).squareRoot()
            }
            let major = r * (1 + 3 * tilt)
            centre += dab.azimuth * (0.35 * (major - r))
            extent = ellipseExtent(axis: dab.azimuth, major: (major + 0.65) * outer + 1,
                                   minor: (r * (1 + 0.55 * tilt) + 0.65) * outer + 1)
        case .ink:
            let p = dab.pressure
            let r = max(0.8, radius * (0.07 + 0.93 * p * (0.75 + 0.25 * p)))
            let drag = min(dab.speed / 900, 1)
            centre -= dab.dir * (0.20 * r * drag)
            extent = ellipseExtent(axis: dab.dir, major: r * (1 + 0.30 * drag), minor: r)
        case .oil:
            extent = SIMD2(repeating: radius * 1.42 + 3)
        case .sponge:
            // inkSpongeRadius() in SplatCore.h.
            extent = SIMD2(repeating: max(radius, 1) + 0.65)
        }
        return PixelRect(x0: max(0, Int(floor(centre.x - extent.x))),
                         y0: max(0, Int(floor(centre.y - extent.y))),
                         x1: min(width, Int(ceil(centre.x + extent.x)) + 1),
                         y1: min(height, Int(ceil(centre.y + extent.y)) + 1))
    }

    private func ellipseExtent(axis: SIMD2<Float>, major: Float, minor: Float) -> SIMD2<Float> {
        let a = axis * major
        let b = SIMD2(axis.y, axis.x) * minor
        return (a * a + b * b).squareRoot()
    }

    func forEachTile(_ r: PixelRect, margin: Int = 0, _ visit: (Int) -> Void) {
        guard !r.isEmpty else { return }
        let x0 = max(0, r.x0 - margin) / side
        let y0 = max(0, r.y0 - margin) / side
        let x1 = min(width - 1, r.x1 + margin - 1) / side
        let y1 = min(height - 1, r.y1 + margin - 1) / side
        for y in y0...y1 {
            for x in x0...x1 { visit(y * columns + x) }
        }
    }

    func addHalo(around tile: Int, to set: inout TileSet) {
        let x = tile % columns, y = tile / columns
        for row in max(0, y - 1)...min(rows - 1, y + 1) {
            for col in max(0, x - 1)...min(columns - 1, x + 1) {
                set.insert(row * columns + col)
            }
        }
    }

    func packed(_ tile: Int) -> UInt32 {
        UInt32(tile % columns) | (UInt32(tile / columns) << 16)
    }
}

// Reuse the membership table. Inserting, iterating and clearing cost only
// as much as the brush or wet region covers, even in an unoptimised build.
struct TileSet {
    private var membership: [Bool]
    private(set) var indices: [Int] = []

    init(capacity: Int) { membership = Array(repeating: false, count: capacity) }

    func contains(_ index: Int) -> Bool { membership[index] }

    mutating func insert(_ index: Int) {
        guard !membership[index] else { return }
        membership[index] = true
        indices.append(index)
    }

    mutating func clear() {
        for i in indices { membership[i] = false }
        indices.removeAll(keepingCapacity: true)
    }
}

// Each bit in a tile selects one of 32 contiguous dabs. Iterating low bits
// first on the GPU preserves stroke order across pauses and chunk boundaries.
struct DabBins {
    private var masks: [UInt32]
    private var tiles: [Int] = []
    init(capacity: Int) { masks = Array(repeating: 0, count: capacity) }

    mutating func insert(tile: Int, bit: UInt32) {
        if masks[tile] == 0 { tiles.append(tile) }
        masks[tile] |= bit
    }

    mutating func drain(_ visit: (Int, UInt32) -> Void) {
        for tile in tiles {
            visit(tile, masks[tile])
            masks[tile] = 0
        }
        tiles.removeAll(keepingCapacity: true)
    }
}

// Decides which 16 px tiles the ink passes visit each refresh, and how far
// each one advances.
//   * Fast: freshly painted (for `freshSeconds`) or reported flowing. These
//     step every refresh, with a one-tile halo the wet front can enter.
//   * Slow: wet but settled, only drying. These step every `slowInterval`
//     with a longer timestep (local drying is stable at any step; transport
//     is limited per step), and are recomposited a slice at a time.
//   * Damp: no surface water, fibres still wet. Only the coarse moisture
//     field updates, on slow steps.
// Tiles not listed in a pass are walls for that pass. Feedback (one byte
// per dispatched tile, SPLAT_TILE_*) arrives when the frame slot is reused.
final class InkScheduler {
    // Feedback bits, as SPLAT_TILE_* in SplatTypes.h (this file also builds
    // without the C header for the Linux stroke tests).
    static let wet: UInt8 = 1
    static let flowing: UInt8 = 2
    static let moist: UInt8 = 4

    struct Plan {
        var fine: [Int] = []
        var fineDt: [Float] = []
        var coarseOnly: [Int] = []
        var coarseOnlyDt: [Float] = []
        /// Tiles stepped at full rate this refresh: composite now.
        var fast: [Int] = []
        var isEmpty: Bool { fine.isEmpty && coarseOnly.isEmpty }
    }

    static let freshSeconds = 0.45
    /// Full-rate steps: 60 Hz, like the display-independent solver before.
    /// Fresh marks still appear on the refresh they are laid.
    static let fastInterval = 1.0 / 60.0
    static let slowInterval = 0.1
    static let maxFastDt = 1.0 / 30.0
    static let maxSlowDt = 0.25

    private let grid: CanvasTiles
    private var state: [UInt8]
    private var freshUntil: [Double]
    private var lastStep: [Double]
    private var tracked: TileSet
    private var fastSet: TileSet
    private var wetSet: TileSet
    private var lastSlow = -Double.infinity
    private var lastFast = -Double.infinity
    private var slowPending: [Int] = []
    private var slowCursor = 0
    private var submittedFine: [[Int]]
    private var submittedCoarse: [[Int]]

    init(grid: CanvasTiles, slots: Int) {
        self.grid = grid
        state = Array(repeating: 0, count: grid.count)
        freshUntil = Array(repeating: 0, count: grid.count)
        lastStep = Array(repeating: 0, count: grid.count)
        tracked = TileSet(capacity: grid.count)
        fastSet = TileSet(capacity: grid.count)
        wetSet = TileSet(capacity: grid.count)
        submittedFine = Array(repeating: [], count: slots)
        submittedCoarse = Array(repeating: [], count: slots)
    }

    /// Anything left to simulate, recomposite, or feedback still to read.
    var isActive: Bool {
        !tracked.indices.isEmpty || slowCursor < slowPending.count ||
            submittedFine.contains { !$0.isEmpty } || submittedCoarse.contains { !$0.isEmpty }
    }

    /// Tracked tiles of a rectangle (a brush may be moving wet ink there).
    func touchesTracked(_ r: PixelRect) -> Bool {
        var hit = false
        grid.forEachTile(r) { if tracked.contains($0) { hit = true } }
        return hit
    }

    /// Tiles holding wet ink or damp fibres right now (with a one-tile
    /// halo), e.g. what was on the canvas before a stroke began.
    func snapshotTracked(into set: inout TileSet) {
        set.clear()
        for t in tracked.indices { grid.addHalo(around: t, to: &set) }
    }

    /// New ink (or a brush moving wet ink) touched this tile.
    func markFresh(_ tile: Int, now: Double) {
        freshUntil[tile] = now + Self.freshSeconds
        tracked.insert(tile)
    }

    func reset() {
        for t in tracked.indices {
            state[t] = 0
            freshUntil[t] = 0
        }
        tracked.clear()
        for i in submittedFine.indices {
            submittedFine[i].removeAll()
            submittedCoarse[i].removeAll()
        }
        slowPending.removeAll()
        slowCursor = 0
        // Step times from before are of no tile now (and may be of
        // another clock: a redraw runs on its own).
        for t in lastStep.indices { lastStep[t] = 0 }
        lastFast = -.infinity
        lastSlow = -.infinity
    }

    /// The clock the tiles are planned on jumps by `delta`: a redraw's
    /// simulated clock takes over, or hands back to the live one. Every
    /// time kept moves with it, so wet ink carries on drying at its pace.
    /// (Without this a redraw, whose clock runs behind the live one, never
    /// stepped its ink: strokes stayed as laid down, as if dried at once.)
    func shiftClock(by delta: Double) {
        guard delta.isFinite, delta != 0 else { return }
        for t in tracked.indices where freshUntil[t] > 0 { freshUntil[t] += delta }
        for t in lastStep.indices where lastStep[t] > 0 { lastStep[t] = max(lastStep[t] + delta, 1e-9) }
        lastFast += delta
        lastSlow += delta
    }

    /// Every tile that may hold wet ink or damp fibres (for Dry).
    var candidates: [Int] {
        var all = TileSet(capacity: grid.count)
        for t in tracked.indices { grid.addHalo(around: t, to: &all) }
        return all.indices
    }

    func plan(now: Double, slot: Int) -> Plan {
        var plan = Plan()
        fastSet.clear()
        wetSet.clear()
        var damp: [Int] = []
        for t in tracked.indices {
            let fresh = now < freshUntil[t]
            let s = state[t]
            if fresh || s & Self.flowing != 0 { grid.addHalo(around: t, to: &fastSet) }
            if fresh || s & Self.wet != 0 { grid.addHalo(around: t, to: &wetSet) }
            if s & Self.moist != 0 { damp.append(t) }
        }
        // A clock that went back (never expected; see shiftClock) restarts
        // the schedule rather than stopping it.
        if now < lastFast { lastFast = -.infinity; lastSlow = -.infinity }
        let fastDue = now - lastFast >= Self.fastInterval - 0.001
        if fastDue { lastFast = now } else { fastSet.clear() }
        let slowDue = fastDue && now - lastSlow >= Self.slowInterval
        func dt(_ t: Int, cap: Double) -> Float {
            let last = lastStep[t]
            let step = last > 0 && now >= last ? min(now - last, cap) : 1.0 / 60.0
            lastStep[t] = now
            return Float(step)
        }
        for t in fastSet.indices {
            plan.fine.append(t)
            plan.fineDt.append(dt(t, cap: Self.maxFastDt))
        }
        plan.fast = plan.fine
        if slowDue {
            lastSlow = now
            for t in wetSet.indices where !fastSet.contains(t) {
                plan.fine.append(t)
                plan.fineDt.append(dt(t, cap: Self.maxSlowDt))
                slowPending.append(t)
            }
            for t in damp where !wetSet.contains(t) && !fastSet.contains(t) {
                plan.coarseOnly.append(t)
                plan.coarseOnlyDt.append(dt(t, cap: Self.maxSlowDt))
                slowPending.append(t)
            }
        }
        submittedFine[slot] = plan.fine
        submittedCoarse[slot] = plan.fine + plan.coarseOnly
        return plan
    }

    /// Settled tiles to recomposite this refresh: a slice of those stepped
    /// on the last slow step, spread over the refreshes until the next one.
    func slowCompositeSlice(refreshesPerSlowStep: Int) -> ArraySlice<Int> {
        guard slowCursor < slowPending.count else {
            slowPending.removeAll(keepingCapacity: true)
            slowCursor = 0
            return []
        }
        let share = max(64, (slowPending.count + refreshesPerSlowStep - 1) / refreshesPerSlowStep)
        let end = min(slowPending.count, slowCursor + share)
        defer { slowCursor = end }
        return slowPending[slowCursor..<end]
    }

    func collect(slot: Int, fineFlags: UnsafePointer<UInt8>, coarseFlags: UnsafePointer<UInt8>, now: Double) {
        let fine = submittedFine[slot], coarse = submittedCoarse[slot]
        guard !fine.isEmpty || !coarse.isEmpty else { return }
        let surface = Self.wet | Self.flowing
        for (i, t) in fine.enumerated() {
            state[t] = (state[t] & ~surface) | (fineFlags[i] & surface)
            if state[t] != 0 { tracked.insert(t) }
        }
        let moist = Self.moist
        for (i, t) in coarse.enumerated() {
            state[t] = (state[t] & ~moist) | (coarseFlags[i] & moist)
            if state[t] != 0 { tracked.insert(t) }
        }
        submittedFine[slot].removeAll()
        submittedCoarse[slot].removeAll()
        // Forget tiles that are dry, settled and no longer fresh.
        var keep: [Int] = []
        for t in tracked.indices where state[t] != 0 || now < freshUntil[t] { keep.append(t) }
        if keep.count != tracked.indices.count {
            tracked.clear()
            for t in keep { tracked.insert(t) }
        }
    }
}
