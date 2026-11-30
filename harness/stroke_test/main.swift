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
require(first.isEmpty, "a brush lays no bead at touchdown")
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

// A brush that rests briefly after touchdown does not pool there, and its
// first moving dab does not count the rest as dwell. A tap still marks.
engine.begin(sample(50, 50, 0, force: 0.3), config: ink)
for i in 1...12 {
    engine.add(sample(50, 50, Double(i) / 240, force: 0.3))
    engine.tick(now: Double(i) / 240)
}
require(!engine.hasPendingDabs, "no pool during the touchdown grace")
for i in 1...12 { engine.add(sample(50 + Float(i), 50, 0.05 + Double(i) / 240, force: 0.3)) }
let moving = engine.drainDabs()
require(!moving.isEmpty && moving[0].dt < 0.02 && moving[0].pos.x > 50, "rest before moving is not dwell")
engine.end(nil)
_ = engine.drainDabs()
for kind in [ToolKind.ink, .oil] {
    engine.begin(sample(80, 80, 1, force: 0.3), config: BrushConfig(kind: kind, radius: 14, load: 1))
    require(!engine.hasPendingDabs, "no touchdown dab")
    engine.end(sample(80, 80, 1.02, force: 0.3))
    let tap = engine.drainDabs()
    require(tap.count == 1 && tap[0].ds > 0 && tap[0].dt > 0, "a tap leaves one dab")
}
// The tip wobbling as it lands lays nothing; the brush then opens from
// zero width over a short taper, and a redraw resuming mid-stroke does not.
for kind in [ToolKind.ink, .oil] {
    let brush = BrushConfig(kind: kind, radius: 40, load: 1)
    engine.begin(sample(200, 200, 0, force: 0.4), config: brush)
    for i in 1...16 {
        let wobble = SIMD2<Float>(i.isMultiple(of: 2) ? 0.8 : -0.7, i.isMultiple(of: 3) ? 0.6 : -0.5)
        engine.add(sample(200 + wobble.x, 200 + wobble.y, Double(i) / 240, force: 0.4))
        engine.tick(now: Double(i) / 240)
    }
    require(!engine.hasPendingDabs, "touchdown wobble lays no dabs")
    for i in 1...40 { engine.add(sample(200 + Float(i) * 2, 200, (16 + Double(i)) / 240, force: 0.4)) }
    engine.end(nil)
    let opening = engine.drainDabs()
    let full = opening.map(\.pressure).max()!
    require(opening[0].pressure < 0.25 * full && opening[0].pos.x > 200 + engine.touchdownDeadZone,
            "a brush opens from zero width past the dead zone")
    require(opening.contains { $0.pos.x > 200 + engine.touchdownDeadZone + engine.touchdownTaper && $0.pressure > 0.99 * full },
            "full width once past the taper")
    var resumed = brush
    resumed.resume = StrokeResume(reservoir: 0.8, travel: 300)
    engine.begin(sample(200, 200, 0, force: 0.4), config: resumed)
    for i in 1...6 { engine.add(sample(200 + Float(i) * 4, 200, Double(i) / 240, force: 0.4)) }
    engine.end(nil)
    require(engine.drainDabs().first.map { $0.pressure > 0.4 } == true, "a resumed stroke does not taper")
}
engine.begin(sample(20, 20, 0, force: 0), config: BrushConfig(kind: .pencil, radius: 4, load: 1))
require(engine.drainDabs().count == 1, "a pencil marks at first contact")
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

// Ink at 100% load never runs dry; any less drains with time and travel.
for (load, full) in [(Float(1), true), (Float(0.7), false)] {
    engine.begin(sample(10, 40, 0), config: BrushConfig(kind: .ink, radius: 14, load: load))
    for i in 1...480 {
        engine.add(sample(10 + Float(i) * 3, 40, Double(i) / 240))
        if i.isMultiple(of: 2) { engine.tick(now: Double(i) / 240) }
    }
    engine.end(nil)
    let lowest = engine.drainDabs().map { $0.reservoir }.min() ?? 0
    require(full ? lowest == 1 : lowest < 0.9, full ? "a full ink load never drains" : "a partial ink load drains")
}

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
// Each stroke can carry its own brush form; travel accumulates along it.
let formed = StrokeEngine()
formed.begin(StylusSample(position: SIMD2(0, 0), force: 0.3, altitude: 1.2, azimuth: SIMD2(1, 0), timestamp: 50),
             config: BrushConfig(kind: .oil, radius: 20, load: 1, seed: 0.8125))
for i in 1...40 {
    formed.add(StylusSample(position: SIMD2(Float(i) * 3, 0), force: 0.3, altitude: 1.2, azimuth: SIMD2(1, 0),
                            timestamp: 50 + Double(i) / 240))
}
formed.end(nil)
let formedDabs = formed.drainDabs()
require(formedDabs.allSatisfy { $0.seed == 0.8125 }, "dabs carry the stroke's brush form")
require(zip(formedDabs, formedDabs.dropFirst()).allSatisfy { $0.travel <= $1.travel } &&
        abs(formedDabs.last!.travel - 120) < 30, "dabs carry the distance travelled")

// Recorded documents: reference units, undo levels, crop and resize.
let doc = StrokeDocument(name: "Test", size: SIMD2(2000, 1500), scale: 2, surface: 0)
require(doc.canvasSize == (4000, 3000), "canvas size is the document size times its scale")
func docTool(_ seed: Float) -> RecordedTool {
    RecordedTool(kind: .ink, radius: 10, load: 0.8, water: 0.3, presence: 0.5, color: SIMD3(0, 0, 0), seed: seed)
}
func docSample(_ x: Float, _ y: Float, _ t: Double) -> StylusSample {
    StylusSample(position: SIMD2(x, y), force: 0.3, altitude: 1.2, azimuth: SIMD2(1, 0), timestamp: t)
}
doc.beginStroke(tool: docTool(0.1), sample: docSample(100, 100, 1))
doc.addSample(docSample(300, 120, 1.2))
doc.endStroke()
doc.beginStroke(tool: docTool(0.2), sample: docSample(1500, 1200, 2))
doc.addSample(docSample(1600, 1250, 2.2))
doc.endStroke()
doc.recordSurface(2, time: 3)
doc.beginStroke(tool: docTool(0.3), sample: docSample(900, 700, 4))
doc.endStroke()
require(doc.events.count == 4 && abs(doc.duration - 4) < 1e-9, "strokes and paper changes are recorded")
doc.undo()
doc.undo()
doc.undo()
require(doc.events.count == 2, "undo removes at most the two latest strokes, as the renderer does")
if case .stroke(let s) = doc.events[0] { require(s.tool.seed == 0.1, "the oldest stroke stays") }
require(abs(doc.scaleToFit(width: 6000, height: 6000) - 3) < 1e-6, "resize keeps the aspect ratio")
doc.beginStroke(tool: docTool(0.4), sample: docSample(1550, 1220, 5))
doc.endStroke()
let crop = doc.cropped(origin: SIMD2(1400, 1100), size: SIMD2(400, 300), longEdge: 4000, name: "Crop")
require(abs(crop.scale - 10) < 1e-5 && crop.canvasSize == (4000, 3000),
        "a crop's long edge is drawn at the document's long edge")
require(abs(crop.density - 2) < 1e-5 && abs(crop.magnification - 5) < 1e-5,
        "a crop magnifies the strokes, not the paper")
require(crop.paperOrigin == SIMD2(1400, 1100), "a crop keeps its place on the paper")
let kept = crop.events.compactMap { e -> RecordedStroke? in if case .stroke(let s) = e { return s } else { return nil } }
require(kept.count == 1 && kept[0].samples[0].position == SIMD2(150, 120),
        "strokes far from the crop are left out; kept ones move into its frame")
crop.undo()
require(crop.events.contains { if case .surface = $0 { return true } else { return false } } && crop.events.count == 1,
        "after a redraw, undo removes the latest strokes")
let resized = StrokeDocument(name: "R", size: SIMD2(1000, 750), scale: 1, surface: 0)
resized.setScale(3)
require(resized.scale == 3 && resized.density == 3, "a resize changes the paper density with the strokes")

// Cropping trims strokes to the stretches near the box: a long stroke
// across the page keeps only the part over the box (plus one sample each
// side), starting with the brush load and travel it had there.
let page = StrokeDocument(name: "Page", size: SIMD2(2000, 1500), scale: 1, surface: 0)
var across: [StylusSample] = []
for i in 0...200 { across.append(docSample(Float(i) * 10, 700, 10 + Double(i) / 100)) }
page.beginStroke(tool: docTool(0.5), sample: across[0])
for p in across.dropFirst() { page.addSample(p) }
page.endStroke()
for k in 0..<6 {     // strokes elsewhere on the page
    page.beginStroke(tool: docTool(0.6), sample: docSample(100 + Float(k) * 50, 100, 20 + Double(k)))
    page.addSample(docSample(400 + Float(k) * 50, 300, 20.5 + Double(k)))
    page.endStroke()
}
func strokeTime(_ d: StrokeDocument) -> Double {
    d.events.reduce(0) { t, e in
        if case .stroke(let s) = e { return t + (s.samples.last!.timestamp - s.samples.first!.timestamp) }
        return t
    }
}
let trimmed = page.cropped(origin: SIMD2(900, 600), size: SIMD2(200, 150), longEdge: 2000, name: "T")
let whole = page.cropped(origin: SIMD2(900, 600), size: SIMD2(200, 150), longEdge: 2000, name: "W", onlyInside: false)
let parts = trimmed.events.compactMap { e -> RecordedStroke? in if case .stroke(let s) = e { return s } else { return nil } }
require(parts.count == 1, "only the stroke that crosses the box is kept")
let part = parts[0]
require(part.samples.first!.position.x < -50 && part.samples.last!.position.x > 250 && part.samples.count < 60,
        "the kept stretch spans the box and its margin, not the whole stroke")
require(part.resume.map { $0.reservoir < 0.999 && $0.travel > 700 } == true,
        "the stretch starts with the brush load and travel the stroke had there")
require(whole.events.count == page.events.count, "the full option redraws every stroke whole")
print(String(format: "Crop redraw: %.1f s of strokes trimmed vs %.1f s whole", strokeTime(trimmed), strokeTime(whole)))
print("Stroke and tile checks passed")
