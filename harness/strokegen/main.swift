// strokegen: drives the app's real StrokeEngine.swift with scripted Apple
// Pencil input (240 Hz samples, 120 Hz frames) and writes the resulting
// dab stream for the C++ harness (harness/run.cpp) to paint.
//
// Build (Linux):  swiftc -O ../Splat/Engine/StrokeEngine.swift strokegen/main.swift -o build/strokegen
// Usage:          strokegen <scenario> <out.dabs>

import Foundation

// MARK: - Output

final class DabWriter {
    var data = Data()
    func i32(_ v: Int32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    func f32(_ v: Float) { var x = v.bitPattern.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    func header(width: Int, height: Int) {
        data.append(contentsOf: Array("SPLD".utf8))
        i32(3); i32(Int32(width)); i32(Int32(height))
    }
    func frame(time: Float, flags: Int32, spec: StrokeSpec, surface: Int32, snapshot: Int32, dabs: [Dab]) {
        i32(0x454D_5246) // "FRME"
        f32(time); i32(flags); i32(Int32(spec.tool.rawValue))
        f32(spec.radius); f32(spec.load); f32(spec.water); f32(spec.presence)
        f32(spec.color.x); f32(spec.color.y); f32(spec.color.z)
        i32(surface); i32(snapshot); i32(Int32(dabs.count))
        for d in dabs {
            f32(d.pos.x); f32(d.pos.y); f32(d.dir.x); f32(d.dir.y); f32(d.azimuth.x); f32(d.azimuth.y)
            f32(d.pressure); f32(d.altitude); f32(d.dt); f32(d.ds); f32(d.speed)
            f32(d.reservoir); f32(d.seed); f32(d.strokeTime); f32(d.travel); f32(0)
        }
    }
}

let FLAG_BEGIN: Int32 = 1, FLAG_END: Int32 = 2, FLAG_DRY: Int32 = 4, FLAG_SNAP: Int32 = 8

func srgbToLinear(_ c: Float) -> Float {
    c <= 0.04045 ? c / 12.92 : Float(pow(Double((c + 0.055) / 1.055), 2.4))
}
func color(_ r: Float, _ g: Float, _ b: Float) -> SIMD3<Float> {
    SIMD3(srgbToLinear(r / 255), srgbToLinear(g / 255), srgbToLinear(b / 255))
}

// MARK: - Script

struct StrokeSpec {
    var tool: ToolKind
    var radius: Float
    var load: Float = 1
    var water: Float = 0
    var presence: Float = 0.5
    /// Brush form; nil = the fixed per-tool seed (the app draws a new one per stroke).
    var seed: Float? = nil
    var color: SIMD3<Float> = SIMD3(0, 0, 0)
    var duration: Double
    var path: (Float) -> SIMD2<Float>
    var pressure: (Float) -> Float = { _ in 0.5 }
    var altitude: (Float) -> Float = { _ in 1.2 }
    var azimuthAngle: (Float) -> Float = { _ in 0.8 }
    /// Optional pause: (fraction of the path, seconds held still).
    var pause: (Float, Double)? = nil
}

enum Action {
    case stroke(StrokeSpec)
    case wait(Double)
    case snapshot(Int32)
    case dry
    case surface(Int32)     // change the paper under the existing work
    /// Recorded samples (timestamps relative to the first), as a redraw
    /// feeds them, optionally resuming part-way through a stroke.
    case recorded(StrokeSpec, [StylusSample], StrokeResume?)
}

final class Simulator {
    let w = DabWriter()
    let engine = StrokeEngine()
    var time: Double = 1000          // arbitrary clock origin
    let frameDt = 1.0 / 120.0
    let sampleDt = 1.0 / 240.0
    var lastSpec = StrokeSpec(tool: .pencil, radius: 4, duration: 0, path: { _ in .zero })
    var pendingFlags: Int32 = 0
    var pendingSnap: Int32 = -1
    var pendingSurface: Int32 = -1

    init(width: Int, height: Int) { w.header(width: width, height: height) }

    func emitFrame() {
        engine.tick(now: time)
        let dabs = engine.drainDabs()
        w.frame(time: Float(time - 1000), flags: pendingFlags, spec: lastSpec, surface: pendingSurface,
                snapshot: pendingSnap, dabs: dabs)
        pendingFlags = 0
        pendingSnap = -1
        pendingSurface = -1
    }

    func forceFor(_ p: Float) -> Float {
        // Inverse of StrokeEngine.pressureCurve.
        0.66 * Float(pow(Double(max(p, 0)), 1.0 / 0.8))
    }

    func sample(_ s: StrokeSpec, _ t: Float, at time: Double) -> StylusSample {
        let az = s.azimuthAngle(t)
        return StylusSample(position: s.path(t), force: forceFor(s.pressure(t)), altitude: s.altitude(t),
                            azimuth: SIMD2(cos(az), sin(az)), timestamp: time)
    }

    func run(_ actions: [Action]) {
        for a in actions {
            switch a {
            case .wait(let secs):
                let frames = Int((secs / frameDt).rounded())
                for _ in 0..<frames { time += frameDt; emitFrame() }
            case .snapshot(let id):
                pendingSnap = id
                time += frameDt
                emitFrame()
            case .dry:
                pendingFlags |= FLAG_DRY
                time += frameDt
                emitFrame()
            case .surface(let kind):
                pendingSurface = kind
                time += frameDt
                emitFrame()
            case .recorded(let s, let samples, let resume):
                guard let first = samples.first else { continue }
                lastSpec = s
                let config = BrushConfig(kind: s.tool, radius: s.radius,
                                         load: s.tool == .ink ? max(s.load, s.water) : s.load,
                                         seed: s.seed, resume: resume)
                let start = time - first.timestamp
                var head = first
                head.timestamp = time
                engine.begin(head, config: config)
                pendingFlags |= FLAG_BEGIN
                var nextFrame = time + frameDt
                for p in samples.dropFirst() {
                    var q = p
                    q.timestamp = start + p.timestamp
                    while nextFrame <= q.timestamp { time = nextFrame; emitFrame(); nextFrame += frameDt }
                    time = q.timestamp
                    engine.add(q)
                }
                engine.end(nil)
                pendingFlags |= FLAG_END
                time += frameDt
                emitFrame()
            case .stroke(let s):
                lastSpec = s
                // As Renderer: an ink brush holds stock ink or clear water.
                let config = BrushConfig(kind: s.tool, radius: s.radius,
                                         load: s.tool == .ink ? max(s.load, s.water) : s.load, seed: s.seed)
                // Timeline of samples: path time plus an optional pause.
                let pauseDur = s.pause?.1 ?? 0
                let total = s.duration + pauseDur
                var st: Double = 0
                var nextFrame = time + frameDt
                engine.begin(sample(s, 0, at: time), config: config)
                pendingFlags |= FLAG_BEGIN
                while st < total {
                    st += sampleDt
                    let now = time + sampleDt
                    // map elapsed time to path fraction, holding still in the pause
                    var pathTime = st
                    if let (frac, dur) = s.pause {
                        let pStart = Double(frac) * s.duration
                        if st > pStart { pathTime = st > pStart + dur ? st - dur : pStart }
                    }
                    let t = Float(min(pathTime / s.duration, 1))
                    time = now
                    // While paused, the Pencil sends no new samples.
                    let paused: Bool = {
                        guard let (frac, dur) = s.pause else { return false }
                        let pStart = Double(frac) * s.duration
                        return st > pStart + sampleDt && st <= pStart + dur
                    }()
                    if !paused { engine.add(sample(s, t, at: now)) }
                    if time >= nextFrame - 1e-9 { emitFrame(); nextFrame += frameDt }
                }
                engine.end(nil)
                pendingFlags |= FLAG_END
                time += frameDt
                emitFrame()
            }
        }
    }
}

// MARK: - Scenarios

let W = 1400, H = 900

func line(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> (Float) -> SIMD2<Float> { { t in a + (b - a) * t } }
func wave(_ a: SIMD2<Float>, _ b: SIMD2<Float>, amp: Float, cycles: Float) -> (Float) -> SIMD2<Float> {
    { t in
        let p = a + (b - a) * t
        let d = b - a
        let n = SIMD2<Float>(-d.y, d.x) / max(simd_length_f(d), 1e-3)
        return p + n * (amp * sin(t * cycles * 2 * .pi))
    }
}
func zigzag(origin: SIMD2<Float>, width: Float, height: Float, rows: Int) -> (Float) -> SIMD2<Float> {
    { t in
        let r = t * Float(rows)
        let i = min(Int(r), rows - 1)
        let f = r - Float(i)
        let x = (i % 2 == 0) ? f * width : (1 - f) * width
        let y = (Float(i) + f) / Float(rows) * height
        return origin + SIMD2(x, y)
    }
}

func ramp(_ a: Float, _ b: Float) -> (Float) -> Float { { t in a + (b - a) * t } }
func bell(_ lo: Float, _ hi: Float) -> (Float) -> Float { { t in lo + (hi - lo) * sin(t * .pi) } }

let sepia = color(92, 52, 22)
let black = color(12, 12, 14)
let ultramarine = color(28, 52, 170)
let cadYellow = color(250, 205, 20)
let cadRed = color(205, 30, 30)
let white = color(250, 250, 248)
let phthaloGreen = color(10, 110, 80)

func inkScenario() -> [Action] {
    let R: Float = 14
    return [
        .stroke(StrokeSpec(tool: .ink, radius: R, color: black, duration: 1.4,
                           path: wave(SIMD2(80, 120), SIMD2(1320, 120), amp: 40, cycles: 1.5),
                           pressure: { t in 0.15 + 0.8 * sin(min(t * 1.3, 1) * .pi * 0.5) * (1 - 0.6 * t * t) })),
        .stroke(StrokeSpec(tool: .ink, radius: R, color: black, duration: 0.14,
                           path: line(SIMD2(100, 330), SIMD2(420, 220)), pressure: bell(0.2, 0.8))),
        .stroke(StrokeSpec(tool: .ink, radius: 10, color: black, duration: 1.0,
                           path: line(SIMD2(500, 300), SIMD2(900, 300)), pressure: { _ in 0.55 },
                           pause: (0.5, 0.8))),
        .stroke(StrokeSpec(tool: .ink, radius: 18, color: sepia, duration: 0.9,
                           path: line(SIMD2(1000, 200), SIMD2(1300, 420)), pressure: bell(0.4, 0.9))),
        .stroke(StrokeSpec(tool: .ink, radius: 18, color: ultramarine, duration: 0.9,
                           path: line(SIMD2(1300, 220), SIMD2(1000, 420)), pressure: bell(0.4, 0.9))),
        .stroke(StrokeSpec(tool: .ink, radius: 16, load: 0.35, color: black, duration: 0.6,
                           path: wave(SIMD2(80, 560), SIMD2(1320, 600), amp: 25, cycles: 1), pressure: bell(0.5, 0.85))),
        .snapshot(0),
        .stroke(StrokeSpec(tool: .ink, radius: 12, color: sepia, duration: 0.8,
                           path: line(SIMD2(200, 700), SIMD2(700, 700)), pressure: bell(0.4, 0.8))),
        .wait(3.5),
        .stroke(StrokeSpec(tool: .ink, radius: 12, color: ultramarine, duration: 0.6,
                           path: line(SIMD2(450, 620), SIMD2(450, 820)), pressure: bell(0.4, 0.8))),
        .stroke(StrokeSpec(tool: .ink, radius: 6, color: black, duration: 1.2,
                           path: wave(SIMD2(800, 760), SIMD2(1320, 760), amp: 50, cycles: 2.5), pressure: bell(0.2, 0.6))),
        .snapshot(1),
        .wait(9.0),
        .snapshot(2),
    ]
}

func pencilScenario() -> [Action] {
    let R: Float = 3.5
    var a: [Action] = [
        .stroke(StrokeSpec(tool: .pencil, radius: R, duration: 1.6,
                           path: line(SIMD2(60, 60), SIMD2(1340, 60)), pressure: ramp(0.05, 1.0))),
        .stroke(StrokeSpec(tool: .pencil, radius: R, duration: 1.2,
                           path: wave(SIMD2(60, 130), SIMD2(1340, 130), amp: 20, cycles: 3), pressure: { _ in 0.25 })),
    ]
    // hatching patch
    for i in 0..<26 {
        let x = 80 + Float(i) * 9
        a.append(.stroke(StrokeSpec(tool: .pencil, radius: R, duration: 0.12,
                                    path: line(SIMD2(x, 220), SIMD2(x + 60, 420)), pressure: bell(0.2, 0.5))))
    }
    a += [
        // side-of-lead shading
        .stroke(StrokeSpec(tool: .pencil, radius: R, duration: 3.0,
                           path: zigzag(origin: SIMD2(420, 220), width: 260, height: 200, rows: 18),
                           pressure: { _ in 0.45 }, altitude: { _ in 0.42 }, azimuthAngle: { _ in 2.4 })),
        // heavy, burnished
        .stroke(StrokeSpec(tool: .pencil, radius: R, duration: 3.0,
                           path: zigzag(origin: SIMD2(760, 220), width: 240, height: 200, rows: 30),
                           pressure: { _ in 0.95 })),
        .stroke(StrokeSpec(tool: .pencil, radius: R, duration: 3.0,
                           path: zigzag(origin: SIMD2(760, 220), width: 240, height: 200, rows: 30),
                           pressure: { _ in 0.95 })),
        // light tone, many passes
        .stroke(StrokeSpec(tool: .pencil, radius: R, duration: 3.0,
                           path: zigzag(origin: SIMD2(1060, 220), width: 260, height: 200, rows: 34),
                           pressure: { _ in 0.18 })),
    ]
    // pressure steps
    for i in 0..<8 {
        let p = 0.1 + Float(i) * 0.125
        let y = 500 + Float(i) * 45
        a.append(.stroke(StrokeSpec(tool: .pencil, radius: R, duration: 0.6,
                                    path: line(SIMD2(80, y), SIMD2(600, y)), pressure: { _ in p })))
    }
    a.append(.stroke(StrokeSpec(tool: .pencil, radius: 2, duration: 1.5,
                                path: wave(SIMD2(700, 560), SIMD2(1320, 820), amp: 60, cycles: 3), pressure: bell(0.2, 0.7))))
    a.append(.snapshot(0))
    return a
}

func oilScenario() -> [Action] {
    let R: Float = 38
    return [
        .stroke(StrokeSpec(tool: .oil, radius: R, color: ultramarine, duration: 1.0,
                           path: line(SIMD2(100, 150), SIMD2(900, 170)), pressure: bell(0.45, 0.75))),
        .stroke(StrokeSpec(tool: .oil, radius: R, color: cadYellow, duration: 0.8,
                           path: line(SIMD2(500, 40), SIMD2(520, 330)), pressure: bell(0.45, 0.8))),
        .stroke(StrokeSpec(tool: .oil, radius: R, color: cadRed, duration: 0.9,
                           path: line(SIMD2(100, 420), SIMD2(700, 420)), pressure: bell(0.5, 0.8))),
        .stroke(StrokeSpec(tool: .oil, radius: R, color: white, duration: 0.7,
                           path: line(SIMD2(380, 380), SIMD2(800, 470)), pressure: bell(0.5, 0.8))),
        .stroke(StrokeSpec(tool: .oil, radius: R, load: 0, color: white, duration: 0.8,
                           path: line(SIMD2(250, 260), SIMD2(800, 80)), pressure: bell(0.4, 0.7))),
        .stroke(StrokeSpec(tool: .oil, radius: 26, load: 0.5, color: phthaloGreen, duration: 1.6,
                           path: wave(SIMD2(80, 620), SIMD2(1340, 640), amp: 40, cycles: 1), pressure: bell(0.5, 0.75))),
        .stroke(StrokeSpec(tool: .oil, radius: R, load: 0.45, color: cadRed, duration: 0.8,
                           path: line(SIMD2(100, 800), SIMD2(800, 800)), pressure: { _ in 0.15 })),
        .stroke(StrokeSpec(tool: .oil, radius: 60, color: cadYellow, duration: 1.0,
                           path: wave(SIMD2(950, 300), SIMD2(1300, 500), amp: 60, cycles: 1), pressure: bell(0.5, 0.9))),
        .stroke(StrokeSpec(tool: .oil, radius: 60, color: ultramarine, duration: 1.0,
                           path: wave(SIMD2(950, 500), SIMD2(1300, 300), amp: 60, cycles: 1), pressure: bell(0.5, 0.9))),
        .snapshot(0),
    ]
}

func mixedScenario() -> [Action] {
    var a: [Action] = []
    // pencil sketch
    for i in 0..<5 {
        let y = 150 + Float(i) * 120
        a.append(.stroke(StrokeSpec(tool: .pencil, radius: 3, duration: 1.0,
                                    path: wave(SIMD2(80, y), SIMD2(1320, y + 40), amp: 30, cycles: 1.2), pressure: { _ in 0.7 })))
    }
    a += [
        // ink over pencil
        .stroke(StrokeSpec(tool: .ink, radius: 16, color: sepia, duration: 1.2,
                           path: line(SIMD2(200, 80), SIMD2(300, 820)), pressure: bell(0.4, 0.9))),
        .wait(4.0),
        // oil over ink + pencil
        .stroke(StrokeSpec(tool: .oil, radius: 45, color: cadYellow, duration: 1.2,
                           path: line(SIMD2(120, 400), SIMD2(1000, 420)), pressure: bell(0.5, 0.8))),
        // pencil over the wet paint
        .stroke(StrokeSpec(tool: .pencil, radius: 3, duration: 0.8,
                           path: wave(SIMD2(500, 330), SIMD2(900, 480), amp: 30, cycles: 2), pressure: { _ in 0.8 })),
        // ink over the paint
        .stroke(StrokeSpec(tool: .ink, radius: 10, color: ultramarine, duration: 0.8,
                           path: line(SIMD2(700, 300), SIMD2(760, 560)), pressure: bell(0.4, 0.9))),
        // a second oil stroke dragging through ink, pencil and yellow
        .stroke(StrokeSpec(tool: .oil, radius: 40, color: cadRed, duration: 1.0,
                           path: line(SIMD2(1100, 300), SIMD2(600, 560)), pressure: bell(0.5, 0.8))),
        .wait(8.0),
        .snapshot(0),
    ]
    return a
}

func paperTestScenario() -> [Action] {
    var a: [Action] = []
    let pressures: [Float] = [0.12, 0.3, 0.55, 0.9]
    for (i, p) in pressures.enumerated() {
        let x = 40 + Float(i) * 170
        a.append(.stroke(StrokeSpec(tool: .pencil, radius: 3.5, duration: 2.5,
                                    path: zigzag(origin: SIMD2(x, 40), width: 140, height: 160, rows: 24),
                                    pressure: { _ in p })))
        a.append(.stroke(StrokeSpec(tool: .pencil, radius: 3.5, duration: 2.5,
                                    path: zigzag(origin: SIMD2(x, 240), width: 140, height: 160, rows: 8),
                                    pressure: { _ in p }, altitude: { _ in 0.45 }, azimuthAngle: { _ in 2.4 })))
    }
    a.append(.snapshot(0))
    return a
}

/// Dilution test: water 0 / 0.25 / 0.5 / 0.75 / 1, with a pause (pool) in
/// each ultramarine stroke, a wet-in-wet crossing, then the drying recorded.
func washScenario() -> [Action] {
    var a: [Action] = []
    let levels: [Float] = [0, 0.25, 0.5, 0.75, 1.0]
    for (i, wv) in levels.enumerated() {
        let x = 60 + Float(i) * 270
        a.append(.stroke(StrokeSpec(tool: .ink, radius: 18, water: wv, color: sepia, duration: 0.7,
                                    path: line(SIMD2(x, 80), SIMD2(x + 200, 110)), pressure: bell(0.4, 0.85))))
        a.append(.stroke(StrokeSpec(tool: .ink, radius: 14, water: wv, color: ultramarine, duration: 0.8,
                                    path: line(SIMD2(x, 260), SIMD2(x + 200, 260)), pressure: { _ in 0.6 },
                                    pause: (0.5, 0.6))))
    }
    // wet-in-wet: a pale sepia wash, then ultramarine dropped across it
    a.append(.stroke(StrokeSpec(tool: .ink, radius: 30, water: 0.8, color: sepia, duration: 1.2,
                                path: wave(SIMD2(100, 520), SIMD2(1300, 540), amp: 30, cycles: 1), pressure: bell(0.5, 0.9))))
    a.append(.stroke(StrokeSpec(tool: .ink, radius: 14, water: 0.5, color: ultramarine, duration: 0.6,
                                path: line(SIMD2(500, 420), SIMD2(560, 650)), pressure: bell(0.5, 0.9))))
    a.append(.stroke(StrokeSpec(tool: .ink, radius: 14, water: 0.5, color: ultramarine, duration: 0.6,
                                path: line(SIMD2(900, 420), SIMD2(960, 650)), pressure: bell(0.5, 0.9))))
    // time-lapse of the drying
    a.append(.snapshot(0))
    a.append(.wait(1.0)); a.append(.snapshot(1))
    a.append(.wait(3.0)); a.append(.snapshot(2))
    a.append(.wait(6.0)); a.append(.snapshot(3))
    a.append(.wait(15.0)); a.append(.snapshot(4))
    return a
}

// Compact matched swatches for before/after and paper comparisons.
func mediaSwatch(pencil: Bool, water: Float, presence: Float = 0.5) -> [Action] {
    var stroke = StrokeSpec(tool: pencil ? .pencil : .ink, radius: pencil ? 9 : 15,
                            water: water, color: pencil ? color(13, 14, 17) : SIMD3<Float>(0.005, 0.022, 0.09),
                            duration: 0.72,
                            path: { t in SIMD2(14 + 270 * t, 43 - 14 * sin(t * 2.4 * .pi) + 7 * sin(t * 4 * .pi)) },
                            pressure: { t in pencil ? 0.04 + 0.96 * t : 0.12 + 0.82 * sin(.pi * t) },
                            altitude: { _ in pencil ? 0.95 : 1.4 }, azimuthAngle: { _ in 2.4 },
                            pause: pencil ? nil : (0.58, 0.35))
    stroke.presence = presence
    if pencil { return [.stroke(stroke), .snapshot(0)] }
    return [.stroke(stroke), .snapshot(0), .wait(1.5), .snapshot(1), .wait(12), .snapshot(2)]
}

// A loaded blue tip rests inside a freshly painted, dilute amber band.
// All snapshots after lift run without further deposits.
/// Wet media meeting under a brush: paint dragged through wet ink (left),
/// a paint-free brush smearing wet ink (centre), an ink brush dragged
/// through wet paint (right). Snapshot 0 while wet, 1 once the ink dried.
func interactScenario() -> [Action] {
    var a: [Action] = []
    // Left and centre: wet ink lines, then brushes across them.
    for i in 0..<4 {
        let y = 140 + Float(i) * 70
        a.append(.stroke(StrokeSpec(tool: .ink, radius: 9, water: 0.3, color: i % 2 == 0 ? black : ultramarine,
                                    duration: 0.5, path: line(SIMD2(60, y), SIMD2(860, y)), pressure: bell(0.5, 0.8))))
    }
    a.append(.stroke(StrokeSpec(tool: .oil, radius: 34, color: cadYellow, duration: 0.8,
                                path: line(SIMD2(180, 90), SIMD2(260, 420)), pressure: bell(0.5, 0.8))))
    a.append(.stroke(StrokeSpec(tool: .oil, radius: 34, color: white, duration: 0.8,
                                path: line(SIMD2(360, 90), SIMD2(440, 420)), pressure: bell(0.5, 0.8))))
    a.append(.stroke(StrokeSpec(tool: .oil, radius: 30, load: 0, color: white, duration: 0.8,
                                path: line(SIMD2(600, 90), SIMD2(700, 420)), pressure: bell(0.5, 0.8))))
    // Right: wet paint, then an ink brush across it.
    a.append(.stroke(StrokeSpec(tool: .oil, radius: 40, color: cadYellow, duration: 0.9,
                                path: line(SIMD2(960, 120), SIMD2(1340, 140)), pressure: bell(0.5, 0.8))))
    a.append(.stroke(StrokeSpec(tool: .oil, radius: 40, color: white, duration: 0.9,
                                path: line(SIMD2(960, 300), SIMD2(1340, 320)), pressure: bell(0.5, 0.8))))
    a.append(.stroke(StrokeSpec(tool: .ink, radius: 14, water: 0.2, color: ultramarine, duration: 0.8,
                                path: line(SIMD2(1020, 60), SIMD2(1100, 400)), pressure: bell(0.5, 0.9))))
    a.append(.stroke(StrokeSpec(tool: .ink, radius: 14, water: 0.6, color: black, duration: 0.8,
                                path: line(SIMD2(1240, 60), SIMD2(1180, 400)), pressure: bell(0.5, 0.9))))
    a.append(.snapshot(0))
    a.append(.wait(8))
    a.append(.snapshot(1))
    return a
}

/// Blending with a clean wet brush (load 0, water 100%): left, through wet
/// strokes; centre, through strokes whose surface water has gone but whose
/// paper is still damp; right, the same strokes after Dry (fixed).
func blendScenario() -> [Action] {
    var a: [Action] = []
    let sepia = color(92, 52, 22)
    func strokes(_ x0: Float) -> [Action] {
        (0..<3).map { i in
            let y = 70 + Float(i) * 60
            return .stroke(StrokeSpec(tool: .ink, radius: 12, water: 0.35, color: i == 1 ? ultramarine : sepia,
                                      duration: 0.35, path: line(SIMD2(x0, y), SIMD2(x0 + 160, y)),
                                      pressure: bell(0.5, 0.85)))
        }
    }
    func waterBrush(_ x: Float) -> Action {
        .stroke(StrokeSpec(tool: .ink, radius: 16, load: 0, water: 1, duration: 0.9,
                           path: wave(SIMD2(x, 40), SIMD2(x + 30, 230), amp: 12, cycles: 1),
                           pressure: bell(0.5, 0.75)))
    }
    a += strokes(440)
    a.append(.dry)
    a += strokes(240)
    a.append(.wait(2.5))
    a += strokes(40)
    a.append(.wait(0.3))
    a.append(waterBrush(100))
    a.append(waterBrush(300))
    a.append(waterBrush(500))
    a.append(.snapshot(0))
    a.append(.wait(12))
    a.append(.snapshot(1))
    return a
}

/// One set of marks shown on each paper in turn: graphite and coloured
/// pencil, an ink wash and line, oil paint. The paper changes underneath.
func paperSwitchScenario() -> [Action] {
    var a: [Action] = []
    a.append(.stroke(StrokeSpec(tool: .pencil, radius: 4, color: color(13, 14, 17), duration: 0.8,
                                path: wave(SIMD2(30, 50), SIMD2(250, 60), amp: 10, cycles: 1.5),
                                pressure: { t in 0.3 + 0.6 * t }, altitude: { _ in 1.0 })))
    a.append(.stroke(StrokeSpec(tool: .pencil, radius: 4, color: color(200, 30, 40), duration: 0.8,
                                path: wave(SIMD2(30, 90), SIMD2(250, 100), amp: 10, cycles: 1.5),
                                pressure: { t in 0.3 + 0.6 * t }, altitude: { _ in 1.0 })))
    a.append(.stroke(StrokeSpec(tool: .pencil, radius: 4, color: color(30, 80, 200), duration: 0.8,
                                path: wave(SIMD2(30, 130), SIMD2(250, 140), amp: 10, cycles: 1.5),
                                pressure: { t in 0.3 + 0.6 * t }, altitude: { _ in 1.0 })))
    a.append(.stroke(StrokeSpec(tool: .ink, radius: 22, water: 0.7, color: color(92, 52, 22), duration: 0.9,
                                path: line(SIMD2(290, 60), SIMD2(560, 80)), pressure: bell(0.5, 0.9))))
    a.append(.stroke(StrokeSpec(tool: .ink, radius: 10, water: 0.1, color: ultramarine, duration: 0.6,
                                path: wave(SIMD2(300, 140), SIMD2(560, 130), amp: 14, cycles: 1), pressure: bell(0.4, 0.9))))
    a.append(.stroke(StrokeSpec(tool: .oil, radius: 26, color: cadYellow, duration: 0.7,
                                path: line(SIMD2(330, 180), SIMD2(540, 190)), pressure: bell(0.5, 0.8))))
    a.append(.wait(10))
    a.append(.snapshot(0))
    a.append(.surface(1))
    a.append(.snapshot(1))
    a.append(.surface(2))
    a.append(.snapshot(2))
    return a
}

/// The same oil and ink strokes, five times each: top rows with one fixed
/// brush form (the previous behaviour), bottom rows re-formed per stroke.
func stampScenario() -> [Action] {
    var a: [Action] = []
    for row in 0..<2 {
        for i in 0..<5 {
            let x = 40 + Float(i) * 150
            let seed: Float? = row == 0 ? nil : Float(i) * 0.1937 + 0.071
            a.append(.stroke(StrokeSpec(tool: .oil, radius: 26, load: 0.12, seed: seed, color: ultramarine, duration: 0.9,
                                        path: line(SIMD2(x, 30 + Float(row) * 280), SIMD2(x + 40, 250 + Float(row) * 280)),
                                        pressure: bell(0.45, 0.75))))
            a.append(.stroke(StrokeSpec(tool: .ink, radius: 16, water: 0.15, presence: 1, seed: seed, color: color(30, 30, 34),
                                        duration: 0.5,
                                        path: line(SIMD2(x + 70, 30 + Float(row) * 280), SIMD2(x + 110, 250 + Float(row) * 280)),
                                        pressure: bell(0.5, 0.85))))
        }
    }
    a.append(.wait(10))
    a.append(.snapshot(0))
    return a
}

/// Long ink and oil strokes across the page, drawn whole or, as a crop of
/// the box x 330...470 redraws them, trimmed to the stretches near it.
func trimScenario(trimmed: Bool, sim: Simulator) -> [Action] {
    let specs = [
        StrokeSpec(tool: .ink, radius: 14, water: 0.4, presence: 0.7, color: color(92, 52, 22), duration: 1.6,
                   path: wave(SIMD2(30, 90), SIMD2(770, 110), amp: 20, cycles: 1.5), pressure: bell(0.5, 0.85)),
        StrokeSpec(tool: .oil, radius: 22, load: 0.5, color: ultramarine, duration: 1.6,
                   path: wave(SIMD2(30, 200), SIMD2(770, 190), amp: 15, cycles: 1), pressure: bell(0.5, 0.8)),
    ]
    var a: [Action] = []
    for spec in specs {
        var samples: [StylusSample] = []
        var t = 0.0
        while t <= spec.duration {
            samples.append(sim.sample(spec, Float(t / spec.duration), at: t))
            t += sim.sampleDt
        }
        let tool = RecordedTool(kind: spec.tool, radius: spec.radius, load: spec.load, water: spec.water,
                                presence: spec.presence, color: spec.color, seed: spec.seed ?? StrokeEngine.seed(for: spec.tool))
        let stroke = RecordedStroke(tool: tool, samples: samples)
        let parts = trimmed ? StrokeDocument.parts(of: stroke, near: SIMD2(330, 0), size: SIMD2(140, 300)) : [stroke]
        var cursor = 0.0      // stroke time already played
        for part in parts {
            let start = part.samples[0].timestamp
            let rel = part.samples.map { p -> StylusSample in var q = p; q.timestamp -= start; return q }
            if start - cursor > 0 { a.append(.wait(start - cursor)) }
            a.append(.recorded(spec, rel, part.resume))
            cursor = part.samples.last!.timestamp
        }
        if spec.duration - cursor > 0 { a.append(.wait(spec.duration - cursor)) }
    }
    a.append(.wait(10))
    a.append(.snapshot(0))
    return a
}

func flowScenario() -> [Action] {
    let band = StrokeSpec(tool: .ink, radius: 16, water: 0.95, color: color(209, 151, 69),
                          duration: 0.55, path: line(SIMD2(12, 30), SIMD2(148, 31)),
                          pressure: { _ in 0.80 })
    let point = StrokeSpec(tool: .ink, radius: 6, water: 0.38, color: ultramarine,
                           duration: 0.09, path: { _ in SIMD2(87, 29) }, pressure: { _ in 0.75 })
    return [.stroke(band), .stroke(point), .snapshot(0), .wait(0.24), .snapshot(1),
            .wait(0.74), .snapshot(2), .wait(10), .snapshot(3)]
}

// MARK: - main

let args = CommandLine.arguments
guard args.count >= 3 else {
    print("usage: strokegen <ink|wash|pencil|oil|mixed|papertest|swatch|flow> <out.dabs> [pencil|water fraction] [presence]")
    exit(1)
}
let sim: Simulator
switch args[1] {
case "swatch": sim = Simulator(width: 300, height: 90)
case "flow": sim = Simulator(width: 160, height: 64)
case "blend": sim = Simulator(width: 640, height: 270)
case "papers": sim = Simulator(width: 600, height: 230)
case "stamps": sim = Simulator(width: 800, height: 560)
case "trim": sim = Simulator(width: 800, height: 300)
default: sim = Simulator(width: W, height: H)
}
switch args[1] {
case "ink": sim.run(inkScenario())
case "pencil": sim.run(pencilScenario())
case "oil": sim.run(oilScenario())
case "mixed": sim.run(mixedScenario())
case "papertest": sim.run(paperTestScenario())
case "wash": sim.run(washScenario())
case "flow": sim.run(flowScenario())
case "interact": sim.run(interactScenario())
case "blend": sim.run(blendScenario())
case "papers": sim.run(paperSwitchScenario())
case "stamps": sim.run(stampScenario())
case "trim": sim.run(trimScenario(trimmed: args.count > 3 && args[3] == "trimmed", sim: sim))
case "swatch":
    guard args.count >= 4, args[3] == "pencil" || Float(args[3]).map({ (0...1).contains($0) }) == true else {
        print("swatch needs pencil or water fraction (0...1)"); exit(1)
    }
    sim.run(mediaSwatch(pencil: args[3] == "pencil", water: Float(args[3]) ?? 0,
                        presence: args.count > 4 ? Float(args[4]) ?? 0.5 : 0.5))
default: print("unknown scenario"); exit(1)
}
try sim.w.data.write(to: URL(fileURLWithPath: args[2]))
