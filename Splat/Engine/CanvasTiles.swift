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
    func contact(_ dab: Dab, kind: ToolKind, radius: Float) -> PixelRect {
        var centre = dab.pos
        let extent: SIMD2<Float>
        switch kind {
        case .pencil:
            let tilt = min(max((1.15 - dab.altitude) / 0.80, 0), 1)
            let r = radius * (0.52 + 0.48 * dab.pressure)
            let major = r * (1 + 3 * tilt)
            centre += dab.azimuth * (0.35 * (major - r))
            extent = ellipseExtent(axis: dab.azimuth, major: major + 0.65,
                                   minor: r * (1 + 0.55 * tilt) + 0.65)
        case .ink:
            let p = dab.pressure
            let r = max(0.8, radius * (0.07 + 0.93 * p * (0.75 + 0.25 * p)))
            let drag = min(dab.speed / 900, 1)
            centre -= dab.dir * (0.20 * r * drag)
            extent = ellipseExtent(axis: dab.dir, major: r * (1 + 0.30 * drag), minor: r)
        case .oil:
            extent = SIMD2(repeating: radius * 1.42 + 3)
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

// The GPU returns one byte per dispatched tile, possibly several display
// frames later. Keep every newer deposit until feedback from a step that
// included it arrives. Display-only frames never retire wet regions.
final class WetRegion {
    private let grid: CanvasTiles
    private var wet: [Int] = []
    private var fresh: TileSet
    private var active: TileSet
    private var submitted: [[Int]]
    private var deposits: [[Int]]

    init(grid: CanvasTiles, slots: Int) {
        self.grid = grid
        fresh = TileSet(capacity: grid.count)
        active = TileSet(capacity: grid.count)
        submitted = Array(repeating: [], count: slots)
        deposits = Array(repeating: [], count: slots)
    }

    var hasWater: Bool {
        !wet.isEmpty || !fresh.indices.isEmpty || deposits.contains { !$0.isEmpty }
    }

    var awaitingFeedback: Bool { submitted.contains { !$0.isEmpty } }

    func mark(_ tile: Int) { fresh.insert(tile) }

    func reset() {
        wet.removeAll(keepingCapacity: true)
        fresh.clear()
        for i in submitted.indices {
            submitted[i].removeAll()
            deposits[i].removeAll()
        }
    }

    func collect(slot: Int, flags: UnsafePointer<UInt8>) {
        guard !submitted[slot].isEmpty else { return }
        wet.removeAll(keepingCapacity: true)
        for (i, tile) in submitted[slot].enumerated() where flags[i] != 0 {
            wet.append(tile)
        }
        submitted[slot].removeAll()
        deposits[slot].removeAll()
    }

    func activeTiles() -> [Int] {
        active.clear()
        for i in wet { grid.addHalo(around: i, to: &active) }
        for pending in deposits {
            for i in pending { grid.addHalo(around: i, to: &active) }
        }
        for i in fresh.indices { grid.addHalo(around: i, to: &active) }
        return active.indices
    }

    func beginStep(slot: Int) -> [Int] {
        let tiles = activeTiles()
        submitted[slot] = tiles
        deposits[slot] = fresh.indices
        fresh.clear()
        return active.indices
    }
}
