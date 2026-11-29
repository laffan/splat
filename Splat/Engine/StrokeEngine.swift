// StrokeEngine.swift
//
// Turns raw Apple Pencil samples into evenly spaced "dabs" along a smooth
// path. Pure Swift (no UIKit / Metal) so it also builds on Linux, where the
// verification harness drives it with scripted strokes.

import Foundation

public enum ToolKind: Int, CaseIterable {
    case ink = 0
    case pencil = 1
    case oil = 2
}

/// One raw stylus sample in canvas pixel space.
public struct StylusSample {
    public var position: SIMD2<Float>
    /// Force normalised by the device's maximum possible force (0...1).
    public var force: Float
    /// Radians; pi/2 means the pencil is perpendicular to the glass.
    public var altitude: Float
    /// Unit vector in canvas space pointing from the tip along the barrel.
    public var azimuth: SIMD2<Float>
    /// Seconds (same clock as UITouch.timestamp / CACurrentMediaTime).
    public var timestamp: Double

    public init(position: SIMD2<Float>, force: Float, altitude: Float,
                azimuth: SIMD2<Float>, timestamp: Double) {
        self.position = position
        self.force = force
        self.altitude = altitude
        self.azimuth = azimuth
        self.timestamp = timestamp
    }
}

/// Mirrors the C struct `SplatDab` field for field.
public struct Dab {
    public var pos: SIMD2<Float>
    public var dir: SIMD2<Float>
    public var azimuth: SIMD2<Float>
    public var pressure: Float
    public var altitude: Float
    public var dt: Float
    public var ds: Float
    public var speed: Float
    public var reservoir: Float
    public var seed: Float
    public var strokeTime: Float
}

public struct BrushConfig {
    public var kind: ToolKind
    /// Maximum contact radius in canvas pixels (the size slider).
    public var radius: Float
    /// 0...1 ink / paint load.
    public var load: Float

    public init(kind: ToolKind, radius: Float, load: Float) {
        self.kind = kind
        self.radius = radius
        self.load = load
    }
}

public final class StrokeEngine {

    public private(set) var isActive = false
    public private(set) var config = BrushConfig(kind: .pencil, radius: 4, load: 1)

    /// Raw samples not yet fully consumed by the spline (at most 4 kept).
    private var points: [StylusSample] = []
    private var pending: [Dab] = []

    private var strokeStart: Double = 0
    private var lastDabTime: Double = 0
    private var lastDabPos = SIMD2<Float>(0, 0)
    private var hasDab = false
    private var carry: Float = 0            // arc length since the last dab
    private var reservoir: Float = 1
    private var smoothPressure: Float = 0
    private var smoothSpeed: Float = 0
    private var direction = SIMD2<Float>(1, 0)
    private var hasDirection = false
    private var seed: Float = 0.37

    public init() {}

    /// Per-tool constant seed: a real brush has the same bristles every
    /// stroke, so its streak pattern stays the same too.
    public static func seed(for kind: ToolKind) -> Float {
        switch kind {
        case .ink: return 0.613
        case .pencil: return 0.271
        case .oil: return 0.457
        }
    }

    // MARK: - Pressure

    /// Maps normalised Pencil force to the 0...1 pressure the brushes use.
    /// Apple Pencil reports ~0.24 of maximum for an "average" touch.
    public static func pressureCurve(_ force: Float) -> Float {
        let x = min(max(force / 0.66, 0), 1)
        return Float(pow(Double(x), 0.8))
    }

    // MARK: - Stroke lifecycle

    public func begin(_ s: StylusSample, config: BrushConfig) {
        self.config = config
        isActive = true
        points = [s]
        pending.removeAll(keepingCapacity: true)
        strokeStart = s.timestamp
        lastDabTime = s.timestamp
        lastDabPos = s.position
        hasDab = false
        carry = 0
        reservoir = config.kind == .oil ? config.load : 1
        smoothPressure = StrokeEngine.pressureCurve(s.force)
        smoothSpeed = 0
        hasDirection = false
        direction = SIMD2<Float>(1, 0)
        seed = StrokeEngine.seed(for: config.kind)
        // The very first contact leaves a mark at once.
        emitDab(at: s, pressure: smoothPressure, dt: 1.0 / 240.0, ds: spacing(for: smoothPressure))
    }

    public func add(_ s: StylusSample) {
        guard isActive else { return }
        if let last = points.last {
            // Drop exact duplicates (UIKit can repeat a coalesced sample).
            if simd_distance_f(last.position, s.position) < 0.01 && s.timestamp - last.timestamp < 1e-4 {
                return
            }
        }
        points.append(s)
        if points.count > 4 { points.removeFirst(points.count - 4) }
        // Segment p1 -> p2 is final once p3 exists (one sample of latency,
        // ~4 ms at 240 Hz).
        if points.count == 4 {
            walkSegment(points[0], points[1], points[2], points[3])
        } else if points.count == 3 {
            walkSegment(points[0], points[0], points[1], points[2])
        }
    }

    public func end(_ s: StylusSample?) {
        guard isActive else { return }
        if let s = s { add(s) }
        flushTail()
        isActive = false
        points.removeAll()
    }

    /// Called once per display frame with the current time.
    /// * If the pencil has paused, the path is completed up to it (the
    ///   spline otherwise waits for one more sample).
    /// * While an ink brush rests on the paper, ink keeps flowing out.
    public func tick(now: Double) {
        guard isActive, hasDab else { return }
        if let last = points.last, now - last.timestamp > 0.012, points.count >= 2 {
            flushTail()
        }
        guard config.kind == .ink else { return }
        let idle = now - lastDabTime
        guard idle > 1.0 / 120.0, let last = points.last else { return }
        var s = last
        s.position = lastDabPos
        s.timestamp = now
        smoothSpeed *= 0.5
        emitDab(at: s, pressure: smoothPressure, dt: Float(min(idle, 1.0 / 30.0)), ds: 0)
    }

    /// Walks the not-yet-final last segment with an extrapolated tangent and
    /// restarts the spline from the newest sample.
    private func flushTail() {
        let n = points.count
        guard n >= 2 else { return }
        let p0 = points[max(n - 3, 0)]
        let p1 = points[n - 2]
        let p2 = points[n - 1]
        walkSegment(p0, p1, p2, p2)
        points = [p2]
    }

    public func drainDabs() -> [Dab] {
        let out = pending
        pending.removeAll(keepingCapacity: true)
        return out
    }

    public var currentReservoir: Float { reservoir }

    // MARK: - Spacing

    /// Distance between dabs for the current tool at a given pressure.
    public func spacing(for pressure: Float) -> Float {
        let R = config.radius
        switch config.kind {
        case .pencil:
            return max(0.5, 0.12 * R)
        case .ink:
            // Must follow the brush's pressure -> radius law in SplatCore.h
            // (inkBrushDeposit) so a hairline does not bead.
            let r = R * (0.07 + 0.93 * Float(pow(Double(max(pressure, 0)), 1.15)))
            return max(0.5, 0.15 * max(r, 0.8))
        case .oil:
            // oilFootprint() in SplatCore.h.
            let f = 0.5 + 0.5 * Float(pow(Double(max(pressure, 0)), 0.65))
            return max(1.0, 0.09 * R * f)
        }
    }

    /// Conservative pixel radius around a dab centre that a dab can touch.
    public static func reach(for config: BrushConfig) -> Float {
        switch config.kind {
        case .pencil: return config.radius * 1.1 * 4.2 + 3
        case .ink: return config.radius * 1.5 + 3
        case .oil: return config.radius * 1.42 + 3
        }
    }

    // MARK: - Path walking

    private func walkSegment(_ p0: StylusSample, _ p1: StylusSample, _ p2: StylusSample, _ p3: StylusSample) {
        let a = p1.position
        let b = p2.position
        let chord = simd_distance_f(a, b)
        let dtSeg = max(p2.timestamp - p1.timestamp, 1e-4)

        // Pressure is smoothed lightly: Pencil force has a little jitter.
        let targetP = StrokeEngine.pressureCurve(p2.force)
        let startP = smoothPressure
        let endP = startP + (targetP - startP) * 0.6

        let segSpeed = chord / Float(dtSeg)
        smoothSpeed += (segSpeed - smoothSpeed) * 0.35

        if chord < 0.05 {
            smoothPressure = endP
            return
        }

        // Sample the centripetal Catmull-Rom curve finely and walk its arc.
        let steps = max(2, min(64, Int(chord / 0.5)))
        var prev = a
        for i in 1...steps {
            let t = Float(i) / Float(steps)
            let pt = catmullRom(p0.position, a, b, p3.position, t)
            let segLen = simd_distance_f(prev, pt)
            if segLen <= 0 { continue }
            var walked: Float = 0
            while true {
                let tNow = (Float(i - 1) + walked / segLen) / Float(steps)
                let sp = spacing(for: startP + (endP - startP) * tNow)
                let need = max(sp - carry, 0)
                if walked + need > segLen { break }
                walked += need
                let f = walked / segLen
                let tt = (Float(i - 1) + f) / Float(steps)
                let pr = startP + (endP - startP) * tt
                let pos = prev + (pt - prev) * f
                updateDirection(towards: pos)
                var s = p1
                s.position = pos
                s.timestamp = p1.timestamp + Double(tt) * dtSeg
                s.altitude = p1.altitude + (p2.altitude - p1.altitude) * tt
                s.azimuth = normalizeSafe(p1.azimuth + (p2.azimuth - p1.azimuth) * tt, fallback: p2.azimuth)
                let dt = Float(max(s.timestamp - lastDabTime, 0))
                emitDab(at: s, pressure: pr, dt: dt, ds: carry + need)
                carry = 0
            }
            carry += segLen - walked
            prev = pt
        }
        smoothPressure = endP
    }

    private func updateDirection(towards pos: SIMD2<Float>) {
        let d = pos - lastDabPos
        let len = simd_length_f(d)
        guard len > 1e-3 else { return }
        let nd = d / len
        if !hasDirection {
            direction = nd
            hasDirection = true
        } else {
            // Brushes trail behind the hand; smooth the heading a little so
            // the oil footprint does not spin on tiny wobbles.
            let k: Float = config.kind == .oil ? 0.30 : 0.6
            direction = normalizeSafe(direction + (nd - direction) * k, fallback: nd)
        }
    }

    private func emitDab(at s: StylusSample, pressure: Float, dt: Float, ds: Float) {
        // Brush load drains with time on the paper (ink flows) and distance.
        let R = max(config.radius, 1)
        let pf = 0.3 + 0.7 * pressure
        switch config.kind {
        case .ink:
            let use = (0.20 * dt + 0.018 * ds / R) * pf / max(config.load, 0.05)
            reservoir = max(0, reservoir - use)
        case .oil:
            let use = 0.0105 * ds / R * pf / max(config.load, 0.05)
            reservoir = max(0, reservoir - use)
        case .pencil:
            break
        }
        let dab = Dab(pos: s.position,
                      dir: direction,
                      azimuth: s.azimuth,
                      pressure: pressure,
                      altitude: s.altitude,
                      dt: dt,
                      ds: ds,
                      speed: smoothSpeed,
                      reservoir: reservoir,
                      seed: seed,
                      strokeTime: Float(s.timestamp - strokeStart))
        pending.append(dab)
        hasDab = true
        lastDabPos = s.position
        lastDabTime = s.timestamp
    }
}

// MARK: - Small vector helpers (Linux has no simd module)

@inline(__always) func simd_length_f(_ v: SIMD2<Float>) -> Float {
    (v.x * v.x + v.y * v.y).squareRoot()
}

@inline(__always) func simd_distance_f(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
    simd_length_f(a - b)
}

@inline(__always) func normalizeSafe(_ v: SIMD2<Float>, fallback: SIMD2<Float>) -> SIMD2<Float> {
    let l = simd_length_f(v)
    return l > 1e-6 ? v / l : fallback
}

/// Centripetal Catmull-Rom (alpha = 0.5), which never overshoots or loops
/// on uneven sample spacing.
func catmullRom(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>, _ p3: SIMD2<Float>, _ t: Float) -> SIMD2<Float> {
    func knot(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
        max(simd_distance_f(a, b).squareRoot(), 1e-4)
    }
    let t0: Float = 0
    let t1 = t0 + knot(p0, p1)
    let t2 = t1 + knot(p1, p2)
    let t3 = t2 + knot(p2, p3)
    let tt = t1 + (t2 - t1) * t
    func lerp(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ ta: Float, _ tb: Float) -> SIMD2<Float> {
        let d = tb - ta
        if d < 1e-6 { return b }
        return a * ((tb - tt) / d) + b * ((tt - ta) / d)
    }
    let a1 = lerp(p0, p1, t0, t1)
    let a2 = lerp(p1, p2, t1, t2)
    let a3 = lerp(p2, p3, t2, t3)
    let b1 = lerp(a1, a2, t0, t2)
    let b2 = lerp(a2, a3, t1, t3)
    return lerp(b1, b2, t1, t2)
}
