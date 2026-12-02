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
    /// Drinks wet ink (SPLAT_TOOL_SPONGE); lays nothing.
    case sponge = 3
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
    /// Canvas pixels travelled since the stroke began.
    public var travel: Float = 0
}

public struct BrushConfig {
    public var kind: ToolKind
    /// Maximum contact radius in canvas pixels (the size slider).
    public var radius: Float
    /// 0...1 ink / paint load.
    public var load: Float
    /// Re-forms the brush (bristle clumps, hair pattern, nib shape). The app
    /// draws a new one for every stroke; the default is a fixed per-tool
    /// value so scripted harness strokes stay reproducible.
    public var seed: Float
    /// Continue a stroke part-way: brush load left and distance travelled
    /// so far (a redraw that skips the part of a stroke outside a crop).
    public var resume: StrokeResume?
    /// Ink: the brush never runs dry (stock ink load over 50%). Defaults to
    /// that test on `load`; the app passes the stock ink load's own setting,
    /// as `load` is then the larger of ink and water. Oil only when it is
    /// set after (the mixing tray's endless paint).
    public var neverDry: Bool

    public init(kind: ToolKind, radius: Float, load: Float, seed: Float? = nil, resume: StrokeResume? = nil,
                neverDry: Bool? = nil) {
        self.kind = kind
        self.radius = radius
        self.load = load
        self.seed = seed ?? StrokeEngine.seed(for: kind)
        self.resume = resume
        self.neverDry = kind == .ink && (neverDry ?? StrokeEngine.inkNeverDries(load: load))
    }
}

/// Brush state part-way through a stroke.
public struct StrokeResume {
    public var reservoir: Float
    /// Distance travelled, in the same units as the stroke's samples.
    public var travel: Float
    public init(reservoir: Float, travel: Float) {
        self.reservoir = reservoir
        self.travel = travel
    }
}

public final class StrokeEngine {

    public private(set) var isActive = false
    public private(set) var config = BrushConfig(kind: .pencil, radius: 4, load: 1)

    /// Raw samples not yet fully consumed by the spline (at most 4 kept).
    private var points: [StylusSample] = []
    private var previousPoint: StylusSample?
    private var pending: [Dab] = []

    private var lastMotionTime: Double = 0
    private var lastMotionPos = SIMD2<Float>(0, 0)
    private var hasMoved = false
    private var dabCount = 0
    private var strokeStart: Double = 0
    private var lastDabTime: Double = 0
    private var lastDabPos = SIMD2<Float>(0, 0)
    private var carry: Float = 0            // arc length since the last dab
    /// Ink load above half (the slider's 51% and up) never drains: the
    /// brush puts out a steady amount of ink, set by the load, like a flow
    /// setting. Up to 50% it holds a finite charge and runs dry.
    public static let steadyInkLoad: Float = 0.505

    public static func inkNeverDries(load: Float) -> Bool { load >= steadyInkLoad }
    private var reservoir: Float = 1
    private var smoothPressure: Float = 0
    private var restingPressure: Float = 0
    private var smoothSpeed: Float = 0
    private var direction = SIMD2<Float>(1, 0)
    private var hasDirection = false
    private var seed: Float = 0.37
    private var travel: Float = 0
    /// Touchdown point and the furthest the tip has got from it (brushes).
    private var startPos = SIMD2<Float>(0, 0)
    private var reach: Float = 0
    /// Start taper (0...1) at the furthest point reached so far.
    private var taperScale: Float = 1

    public init() {}

    /// Fixed per-tool seed, the default for scripted strokes.
    public static func seed(for kind: ToolKind) -> Float {
        switch kind {
        case .ink: return 0.613
        case .pencil: return 0.271
        case .oil: return 0.457
        case .sponge: return 0.839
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
        previousPoint = nil
        points = [s]
        pending.removeAll(keepingCapacity: true)
        lastMotionTime = s.timestamp
        lastMotionPos = s.position
        strokeStart = s.timestamp
        lastDabTime = s.timestamp
        lastDabPos = s.position
        carry = 0
        reservoir = config.resume?.reservoir ?? (config.kind == .oil ? config.load : 1)
        smoothPressure = StrokeEngine.pressureCurve(s.force)
        restingPressure = smoothPressure
        smoothSpeed = 0
        hasDirection = false
        direction = SIMD2<Float>(1, 0)
        seed = config.seed
        travel = config.resume?.travel ?? 0
        hasMoved = false
        dabCount = 0
        startPos = s.position
        reach = 0
        taperScale = tapersStart ? 0 : 1
        // A pencil marks the paper at first contact. A brush waits until it
        // moves or rests: its first dab would otherwise be a round bead at
        // touchdown pressure, which reads as a dot before the stroke's
        // pressure-shaped body. A tap still leaves a mark (see end()).
        if config.kind == .pencil {
            emitDab(at: s, pressure: smoothPressure, dt: 1.0 / 240.0, ds: spacing(for: smoothPressure))
        }
    }

    /// How long a brush that has not moved yet waits before ink pools under
    /// it. Most strokes start moving within this time after touchdown.
    static let touchdownGrace: Double = 0.12

    // MARK: - Touchdown

    // The tip wobbles a pixel or so as it lands and settles, and it starts
    // slowly. Walked as stroke, the wobble stacks dabs on the touchdown
    // point and the slow start counts as dwell (ink beads where a brush
    // lingers), which together leave a dot. So a brush lays nothing until
    // the tip has left a small dead zone around the touchdown point, then
    // opens over a short taper: pressure (width) and dwell both scale from
    // zero. A tap or a deliberate rest still marks (end(), tick()).

    /// Radius around the touchdown point in which a brush lays nothing.
    var touchdownDeadZone: Float { max(1.0, 0.06 * config.radius) }

    /// Distance past the dead zone over which a brush opens to full pressure.
    var touchdownTaper: Float { max(2.0, 0.35 * config.radius) }

    /// Brushes taper in; a redraw resuming part-way through a stroke does not.
    private var tapersStart: Bool { config.kind != .pencil && config.resume == nil }

    /// Start taper at a dab position; also advances the furthest reach.
    private func startTaper(at pos: SIMD2<Float>) -> Float {
        reach = max(reach, simd_distance_f(pos, startPos))
        let dead = touchdownDeadZone
        let t = min(max((reach - dead) / touchdownTaper, 0), 1)
        taperScale = t * t * (3 - 2 * t)
        return taperScale
    }

    public func add(_ s: StylusSample) {
        guard isActive else { return }
        if let last = points.last {
            // Drop exact duplicates (UIKit can repeat a coalesced sample).
            if simd_distance_f(last.position, s.position) < 0.01 && s.timestamp - last.timestamp < 1e-4 {
                return
            }
        }
        if simd_distance_f(lastMotionPos, s.position) >= 0.05 {
            lastMotionTime = s.timestamp
            lastMotionPos = s.position
        }
        // Wobble while the tip settles is not moving off: only leaving the
        // dead zone ends the touchdown grace.
        if !tapersStart || simd_distance_f(s.position, startPos) >= touchdownDeadZone { hasMoved = true }
        points.append(s)
        if points.count > 4 { points.removeFirst(points.count - 4) }
        // Segment p1 -> p2 is final once p3 exists (one sample of latency,
        // ~4 ms at 240 Hz).
        if points.count == 4 {
            walkSegment(points[0], points[1], points[2], points[3])
        } else if points.count == 3 {
            walkSegment(previousPoint ?? points[0], points[0], points[1], points[2])
        }
    }

    public func end(_ s: StylusSample?) {
        guard isActive else { return }
        if let s = s { add(s) }
        flushTail()
        // Carry is the distance from the last regularly spaced dab to lift.
        // Finish broad strokes at the actual tip using only that remainder.
        if dabCount == 0, let last = points.last {
            // A tap, or a brush lifted before it moved: one dab at the
            // settled pressure, as much as first contact used to leave.
            let elapsed = max(last.timestamp - lastDabTime, 1.0 / 240.0)
            emitDab(at: last, pressure: smoothPressure, dt: Float(min(elapsed, 1.0 / 15.0)),
                    ds: spacing(for: smoothPressure), taper: false)
        } else if config.kind != .oil, let last = points.last {
            let elapsed = max(last.timestamp - lastDabTime, 0)
            let held = (config.kind == .ink || config.kind == .sponge) && elapsed > 0 && last.timestamp - lastMotionTime >= 0.012
            if carry > 0.05 || held {
                updateDirection(towards: last.position)
                emitDab(at: last, pressure: smoothPressure, dt: Float(min(elapsed, 1.0 / 15.0)), ds: carry)
            }
        }
        isActive = false
        points.removeAll()
    }

    /// Commit the latest measured tip position in time for this refresh.
    /// A stationary ink brush continues to feed its pool between input events.
    public func tick(now: Double) {
        guard isActive, let last = points.last else { return }
        if config.kind != .oil || now - last.timestamp > 0.012 { flushTail() }
        // A sponge held still keeps drinking, as an ink brush keeps feeding.
        guard config.kind == .ink || config.kind == .sponge else { return }

        if now - lastMotionTime < 0.012 {
            // Wide brushes may move less than one spacing for several frames.
            // Account for that short travel at the tip before lag is visible.
            if last.timestamp - lastDabTime >= 1.0 / 60.0 && carry > 0.05 {
                updateDirection(towards: last.position)
                let dt = min(last.timestamp - lastDabTime, 1.0 / 15.0)
                emitDab(at: last, pressure: smoothPressure, dt: Float(dt), ds: carry)
                carry = 0
            }
            return
        }

        // Right after touchdown the brush is usually about to move. Pooling
        // then would leave a bead where the stroke starts. A sponge is
        // pressed and lifted in a moment, so it drinks from the start.
        if config.kind != .sponge && !hasMoved && now - strokeStart < StrokeEngine.touchdownGrace { return }
        let idle = now - lastDabTime
        guard idle >= 1.0 / 240.0 else { return }
        var s = last
        s.timestamp = now
        smoothSpeed *= Float(exp(-idle * 80))
        emitDab(at: s, pressure: smoothPressure, dt: Float(min(idle, 1.0 / 15.0)), ds: carry, taper: false)
        carry = 0
    }

    private func flushTail() {
        let n = points.count
        guard n >= 2 else { return }
        let p1 = points[n - 2], p2 = points[n - 1]
        let p0 = n >= 3 ? points[n - 3] : (previousPoint ?? p1)
        var ahead = p2
        if config.kind != .oil { ahead.position += p2.position - p1.position }
        walkSegment(p0, p1, p2, ahead)
        previousPoint = p1
        points.removeAll(keepingCapacity: true)
        points.append(p2)
    }

    public var hasPendingDabs: Bool { !pending.isEmpty }

    public func drainDabs() -> [Dab] {
        let out = pending
        pending.removeAll(keepingCapacity: true)
        return out
    }

    public var currentReservoir: Float { reservoir }
    public var currentTravel: Float { travel }

    // MARK: - Spacing

    /// Distance between dabs for the current tool at a given pressure.
    public func spacing(for pressure: Float) -> Float {
        let R = config.radius
        switch config.kind {
        case .pencil:
            // Graphite is deposited per unit distance. Overlap just enough
            // to keep the narrow point continuous at light pressure.
            let tipRadius: Float = R * (0.52 + 0.48 * pressure)
            return max(0.5, 0.52 * tipRadius)
        case .ink:
            // Must follow the brush's pressure -> radius law in SplatCore.h
            // (inkBrushDeposit) so a hairline does not bead.
            let r = R * (0.07 + 0.93 * pressure * (0.75 + 0.25 * pressure))
            return max(0.5, 0.34 * max(r, 0.8))
        case .oil:
            // oilFootprint() in SplatCore.h.
            let p = min(max(pressure, 0), 1)
            let f = max(p * (0.75 + 0.25 * p), 0.02)
            return max(1.0, 0.09 * R * f)
        case .sponge:
            // inkSpongeRadius() in SplatCore.h: the same width at any
            // pressure. Close dabs, as the oil brush's, since it works wet
            // paint as an empty oil brush does.
            return max(0.5, 0.1 * max(R, 1))
        }
    }

    /// Conservative pixel radius around a dab centre that a dab can touch.
    public static func reach(for config: BrushConfig) -> Float {
        switch config.kind {
        case .pencil: return config.radius * 5.05 + 2
        case .ink: return config.radius * 1.5 + 3
        case .oil: return config.radius * 1.42 + 3
        case .sponge: return config.radius + 3
        }
    }

    // MARK: - Path walking

    private func walkSegment(_ p0: StylusSample, _ p1: StylusSample, _ p2: StylusSample, _ p3: StylusSample) {
        let a = p1.position
        let b = p2.position
        let chord = simd_distance_f(a, b)
        // Time the brush rested after touchdown without pooling deposits
        // nothing when it starts to move.
        if dabCount == 0 { lastDabTime = max(lastDabTime, p1.timestamp) }
        // Display ticks may already have accounted for time spent pooling
        // at p1. Resume from the last deposit when that happens.
        let startTime = max(p1.timestamp, lastDabTime)
        let dtSeg = max(p2.timestamp - startTime, 0)

        // Match the original response at 240 Hz across coalesced input rates.
        let sampleInterval = max(0, p2.timestamp - p1.timestamp)
        let targetP = StrokeEngine.pressureCurve(p2.force)
        let startP = smoothPressure
        let blend: Float = config.kind == .oil ? 0.6 : Float(-expm1(-220 * sampleInterval))
        let endP = startP + (targetP - startP) * blend

        let segSpeed = chord / Float(max(dtSeg, 1e-4))
        let speedBlend: Float = config.kind == .oil ? 0.35 : Float(-expm1(-103 * sampleInterval))
        smoothSpeed += (segSpeed - smoothSpeed) * speedBlend

        if chord < 1e-5 {
            // Pressing the point into the sheet can make a dot. Only newly
            // reached pressure compresses more tooth while it stays there.
            if config.kind == .pencil && endP > restingPressure {
                let imprint = 2 * config.radius * (endP - restingPressure)
                emitDab(at: p2, pressure: endP, dt: Float(dtSeg), ds: imprint)
                restingPressure = endP
            }
            smoothPressure = endP
            return
        }
        restingPressure = endP

        // Hermite form of the centripetal Catmull-Rom segment. Compute
        // its tangents once per input sample. Straight, evenly sampled
        // runs need just one line segment, regardless of stroke speed.
        let span = chord.squareRoot()
        let before = max(simd_distance_f(p0.position, a).squareRoot(), 1e-4)
        let after = max(simd_distance_f(b, p3.position).squareRoot(), 1e-4)
        let delta = b - a
        let m1 = span * ((a - p0.position) / before - (b - p0.position) / (before + span)) + delta
        let m2 = span * ((p3.position - b) / after - (p3.position - a) / (span + after)) + delta
        let cubic = m1 + m2 - 2 * delta
        let quadratic = 3 * delta - 2 * m1 - m2
        // Linear interpolation error is bounded by max |P''| / (8*n*n).
        // Limit chord error to 1/8 pixel, including at tight turns.
        let curvature = max(simd_length_f(2 * quadratic), simd_length_f(6 * cubic + 2 * quadratic))
        let steps = max(1, min(64, Int(ceil(curvature.squareRoot()))))
        var prev = a
        for i in 1...steps {
            let t = Float(i) / Float(steps)
            let pt = i == steps ? b : a + ((cubic * t + quadratic) * t + m1) * t
            let segLen = simd_distance_f(prev, pt)
            if segLen <= 0 { continue }
            var walked: Float = 0
            while true {
                let tNow = (Float(i - 1) + walked / segLen) / Float(steps)
                // Tapered dabs are narrower: space them for the size they
                // are drawn at (taperScale only grows, so this errs dense).
                let sp = spacing(for: (startP + (endP - startP) * tNow) * taperScale)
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
                s.timestamp = startTime + Double(tt) * dtSeg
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

    /// `taper: false` for a tap or a rest, which mark at full pressure.
    private func emitDab(at s: StylusSample, pressure: Float, dt: Float, ds: Float, taper: Bool = true) {
        var pressure = pressure, dt = dt
        if taper && tapersStart {
            let k = startTaper(at: s.position)
            if k <= 0 {
                // Still within the touchdown dead zone: no dab. The distance
                // and time spent there are not carried into the first dab.
                lastDabPos = s.position
                lastDabTime = s.timestamp
                return
            }
            pressure *= k
            dt *= k
        }
        // Brush load drains with time on the paper (ink flows) and distance.
        let R = max(config.radius, 1)
        let pf = 0.3 + 0.7 * pressure
        switch config.kind {
        case .ink:
            // Over half load, a brush that never runs dry (a steady flow).
            if !config.neverDry {
                let use = (0.20 * dt + 0.018 * ds / R) * pf / max(config.load, 0.05)
                reservoir = max(0, reservoir - use)
            }
        case .oil:
            if !config.neverDry {
                let use = 0.0105 * ds / R * pf / max(config.load, 0.05)
                reservoir = max(0, reservoir - use)
            }
        case .pencil, .sponge:
            break
        }
        travel += ds
        let dab = Dab(pos: s.position,
                      dir: direction,
                      azimuth: normalizeSafe(s.azimuth, fallback: SIMD2<Float>(1, 0)),
                      pressure: pressure,
                      altitude: s.altitude,
                      dt: dt,
                      ds: ds,
                      speed: smoothSpeed,
                      reservoir: reservoir,
                      seed: seed,
                      strokeTime: Float(s.timestamp - strokeStart),
                      travel: travel)
        pending.append(dab)
        dabCount += 1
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
