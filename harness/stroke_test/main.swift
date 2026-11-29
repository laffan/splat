// Drive the actual input resampler, tile membership and delayed wet feedback.
import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}

func sample(_ x: Float, _ y: Float, _ time: Double, force: Float = 0.35) -> StylusSample {
    StylusSample(position: SIMD2(x, y), force: force, altitude: 1.4,
                 azimuth: SIMD2(1, 0), timestamp: time)
}

let ink = BrushConfig(kind: .ink, radius: 14, load: 1)
let engine = StrokeEngine()
engine.begin(sample(20, 30, 0, force: 0), config: ink)
let first = engine.drainDabs()
require(first.count == 1 && first[0].pressure == 0, "touchdown preserves zero pressure")
for i in 1...24 {
    engine.add(sample(20 + Float(i), 30, Double(i) / 240))
    if i.isMultiple(of: 2) { engine.tick(now: Double(i) / 240) }
}
engine.tick(now: 0.15)
let pool = engine.drainDabs().last!
require(pool.pos == SIMD2(44, 30), "pool at the latest tip")
engine.tick(now: 0.175)
let dwell = engine.drainDabs()
require(dwell.count == 1 && dwell[0].ds == 0 && abs(dwell[0].dt - 0.025) < 1e-5, "dwell counted once")
engine.add(sample(45, 30, 0.18))
engine.end(sample(45.6, 30, 0.184))
let tail = engine.drainDabs()
require(tail.last?.pos == SIMD2(45.6, 30), "stroke finishes at lift")
require(abs(tail.reduce(0) { $0 + $1.dt } - 0.009) < 1e-5, "resuming does not redeposit time spent paused")

engine.begin(sample(20, 20, 0, force: 0), config: BrushConfig(kind: .pencil, radius: 4, load: 1))
_ = engine.drainDabs()
for i in 1...30 {
    engine.add(sample(20, 20, Double(i) / 240, force: 0.6))
    engine.tick(now: Double(i) / 240)
}
require(engine.drainDabs().contains { $0.pressure > 0.75 && $0.ds > 0 }, "pressure alone can make a graphite dot")
engine.tick(now: 1.0)
require(!engine.hasPendingDabs, "a resting pencil does not accumulate with time")

// A wide ink belly can travel for several refreshes within a single nominal
// spacing. It must follow real motion without emitting stationary pool dabs.
engine.begin(sample(10, 20, 0), config: BrushConfig(kind: .ink, radius: 80, load: 1))
_ = engine.drainDabs()
for i in 1...120 {
    engine.add(sample(10 + Float(i) * 0.08, 20, Double(i) / 240))
    if i.isMultiple(of: 2) { engine.tick(now: Double(i) / 240) }
}
let slow = engine.drainDabs()
require(!slow.isEmpty && slow.allSatisfy { $0.ds > 0 && $0.pos.x > 10 }, "slow drag stays under the tip")

// Compare candidate pixel/dab tests on an identical native-resolution input
// burst. Count the legacy bounding rectangle and the actual tile bit masks.
let grid = CanvasTiles(width: 2732, height: 2048, side: 16)
var bins = DabBins(capacity: grid.count)
func compareBinning(_ dabs: [Dab]) {
    var rectangleTests = 0, tileTests = 0
    let oldReach = ink.radius * 1.5 + 3
    for start in stride(from: 0, to: dabs.count, by: 512) {
        let group = dabs[start..<min(start + 512, dabs.count)]
        let x0 = max(0, Int(floor(group.map { $0.pos.x }.min()! - oldReach)))
        let y0 = max(0, Int(floor(group.map { $0.pos.y }.min()! - oldReach)))
        let x1 = min(grid.width, Int(ceil(group.map { $0.pos.x }.max()! + oldReach)) + 1)
        let y1 = min(grid.height, Int(ceil(group.map { $0.pos.y }.max()! + oldReach)) + 1)
        rectangleTests += group.count * (x1 - x0) * (y1 - y0)
    }
    for start in stride(from: 0, to: dabs.count, by: UInt32.bitWidth) {
        let group = dabs[start..<min(start + UInt32.bitWidth, dabs.count)]
        var seen = Array(repeating: 0, count: group.count)
        for (bit, d) in group.enumerated() {
            grid.forEachTile(grid.contact(d, kind: .ink, radius: ink.radius)) {
                bins.insert(tile: $0, bit: UInt32(1) << bit)
            }
        }
        bins.drain { tile, mask in
            var bits = mask
            let width = min(grid.side, grid.width - tile % grid.columns * grid.side)
            let height = min(grid.side, grid.height - tile / grid.columns * grid.side)
            tileTests += width * height * bits.nonzeroBitCount
            while bits != 0 {
                seen[bits.trailingZeroBitCount] += 1
                bits &= bits - 1
            }
        }
        require(seen.allSatisfy { $0 > 0 }, "every in-bounds dab survives batching")
    }
    print("Ink burst: \(dabs.count) dabs, \(rectangleTests) rectangle vs \(tileTests) tile candidate tests")
    require(tileTests < rectangleTests / 2, "binning bounds the cost of a diagonal burst")
}

engine.begin(sample(120, 120, 0), config: ink)
for i in 1...8 { engine.add(sample(120 + Float(i) * 18, 120 + Float(i) * 12, Double(i) / 240)) }
engine.end(nil)
compareBinning(engine.drainDabs())

engine.begin(sample(10, 10, 0, force: 0.01), config: ink)
for i in 1...12 {
    engine.add(sample(i.isMultiple(of: 2) ? 10 : 2450, Float(40 + i * 20), Double(i) / 240, force: 0.01))
}
engine.end(nil)
let burst = engine.drainDabs()
require(burst.count > 4096 && burst.last?.pos == SIMD2(10, 280), "queued burst reaches final sample")
compareBinning(burst)

// Render-only frames can reuse a slot between two fluid steps. Stale feedback
// must never expire ink deposited after that step. Reset must reject old flags.
let edgeGrid = CanvasTiles(width: 151, height: 77, side: 16)
var clipped: [Int] = []
edgeGrid.forEachTile(PixelRect(x0: 150, y0: 76, x1: 151, y1: 77), margin: 1) { clipped.append($0) }
require(clipped == [edgeGrid.count - 1], "clip the lighting halo to the partial corner tile")
// Ink scheduling. Fresh ink steps every refresh with one ring of
// neighbours; settled wet tiles step only on slow ticks with a longer
// timestep; damp tiles update only coarse moisture; a slot with no
// submission retires nothing; feedback from before a reset is ignored.
let scheduler = InkScheduler(grid: grid, slots: 2)
let left = grid.columns + 1, right = 8 * grid.columns + 13
scheduler.markFresh(left, now: 10)
var plan = scheduler.plan(now: 10, slot: 0)
require(plan.fine.count == 9 && plan.fast.count == 9 && plan.fine.contains(left), "fresh ink steps with one ring of neighbours")
scheduler.markFresh(right, now: 10.01)
var fineFlags = Array(repeating: UInt8(0), count: grid.count)
var coarseFlags = Array(repeating: UInt8(0), count: grid.count)
func collect(_ slot: Int, _ now: Double) {
    fineFlags.withUnsafeBufferPointer { f in
        coarseFlags.withUnsafeBufferPointer { c in
            scheduler.collect(slot: slot, fineFlags: f.baseAddress!, coarseFlags: c.baseAddress!, now: now)
        }
    }
}
collect(1, 10.02)
plan = scheduler.plan(now: 10.02, slot: 1)
require(plan.fine.contains(left) && plan.fine.contains(right), "fresh tiles keep stepping before feedback arrives")
require(plan.fineDt.allSatisfy { $0 > 0 && $0 <= Float(InkScheduler.maxFastDt) }, "fast steps use the refresh interval")
fineFlags[plan.fine.firstIndex(of: left)!] = InkScheduler.wet
collect(1, 11)
plan = scheduler.plan(now: 11, slot: 0)
require(plan.fast.isEmpty && plan.fine.contains(left) && !plan.fine.contains(right), "settled wet ink steps on a slow tick; dry ink retires")
require(plan.fineDt[plan.fine.firstIndex(of: left)!] == Float(InkScheduler.maxSlowDt), "slow steps carry the elapsed time, capped")
fineFlags = Array(repeating: 0, count: grid.count)
coarseFlags = Array(repeating: 0, count: grid.count)
coarseFlags[plan.fine.firstIndex(of: left)!] = InkScheduler.moist
collect(0, 11.01)
require(scheduler.plan(now: 11.05, slot: 1).isEmpty, "nothing steps between slow ticks")
collect(1, 11.06)
plan = scheduler.plan(now: 11.2, slot: 0)
require(plan.fine.isEmpty && plan.coarseOnly == [left], "damp fibres update only on the coarse grid")
scheduler.reset()
coarseFlags = Array(repeating: InkScheduler.moist, count: grid.count)
collect(0, 11.3)
require(!scheduler.isActive, "reset discards older feedback")

// Ink strokes start mixing once they reach ink that was there before them.
var origin = TileSet(capacity: grid.count)
scheduler.markFresh(left, now: 12)
scheduler.snapshotTracked(into: &origin)
require(origin.contains(left) && origin.contains(left + 1) && !origin.contains(right),
        "the pre-stroke snapshot holds wet tiles and their halo only")

// Transparent export: white paper vanishes, a grey glaze keeps its look
// over white, and opaque white paint stays opaque.
var px: [UInt8] = [255, 255, 255, 0,  128, 128, 128, 0,  255, 255, 255, 255,  200, 120, 40, 30]
px.withUnsafeMutableBufferPointer { ImageExport.whiteToAlpha($0.baseAddress!, count: 4) }
require(px[3] == 0, "untouched paper exports transparent")
require(px[7] == 127 && Int(px[4]) + 255 - Int(px[7]) == 128, "a glaze over white matches the composite")
require(px[11] == 255 && px[8] == 255, "white paint stays opaque white")
require(px[15] == 215 && Int(px[14]) + 255 - Int(px[15]) == 40, "colour is recovered from the darkest channel")
print("Stroke and tile checks passed")
