// Guides.swift
//
// The guides drawn over the canvas in screen space, in the ruler's pale
// blue: a ruler, a circle stencil, a square stencil and a curve. One shows
// at a time (the sidebar's Ruler shows or hides it; its tray's Type picks
// which). Two fingers move and turn any of them (holding at each 45°), and
// one finger edits them: it slides the ruler's markings, sizes the circle
// or square by its rim, and drags the curve's points. Pencil strokes that
// start on or near a guide's edge run along that edge; strokes started
// inside a stencil's hole stay inside it, as a mask. The guides take no
// touches themselves: their gestures sit on the canvas view (`install`).
//
// PoseSteadier, at the end, keeps a guide (or the stamp) where it was
// when two fingers lift: lifting nudges the fingers, and the last few
// hundredths of a second before they leave are dropped.

import UIKit

/// The kinds of guide.
enum GuideKind: Int, CaseIterable {
    case ruler, circle, square, curve

    var name: String { ["Ruler", "Circle", "Square", "Curve"][rawValue] }
    var symbol: String {
        ["ruler", "circle", "square", "point.topleft.down.curvedto.point.bottomright.up"][rawValue]
    }
    /// The sidebar's picture (the curve has none of its own yet: the
    /// ruler's stands in).
    var artName: String {
        switch self {
        case .ruler, .curve: return "tool-ruler"
        case .circle: return "tool-circle"
        case .square: return "tool-square"
        }
    }
}

final class RulerOverlay: UIView {
    /// The guide is shown or hidden (the sidebar's Ruler).
    var onShownChanged: ((Bool) -> Void)?
    /// Its kind changed (the sidebar's picture follows it).
    var onKindChanged: ((GuideKind) -> Void)?
    private(set) var isShown = false
    private(set) var kind: GuideKind = GuideKind(rawValue: UserDefaults.standard.integer(forKey: RulerOverlay.kindKey)) ?? .ruler
    private static let kindKey = "guideKind"

    /// Across the ruler, in points (about three quarters of an inch).
    static let thickness: CGFloat = 96
    /// A stroke starting this far outside an edge still runs along it.
    static let snapReach: CGFloat = 28
    /// The stencils' plastic round their holes, in points.
    static let rim: CGFloat = 44
    /// Half the curve's band across (its edges are this far each side).
    static let curveHalf: CGFloat = 24
    /// A finger this near a curve point picks it up.
    private static let pointReach: CGFloat = 26
    private static let smallest: CGFloat = 20

    private let band = RulerBand()
    /// The circle, square and curve: shape layers on a view of no size at
    /// the guide's centre, turned with it.
    private let stencil = UIView()
    private let fillLayer = CAShapeLayer()
    private let edgeLayer = CAShapeLayer()
    private let tickLayer = CAShapeLayer()
    private let spineLayer = CAShapeLayer()
    private let pointLayer = CAShapeLayer()
    private let infoLabel = UILabel()

    /// Where the guide's middle sits and which way it runs (view points,
    /// radians); nil until first laid out.
    private var guideCenter: CGPoint?
    private var angle: CGFloat = 0
    /// The circle's hole, from its middle (points).
    private var radius: CGFloat = 1.25 * RulerOverlay.pointsPerInch
    /// Half the square's hole each way (points; it can be oblong).
    private var halfSize = CGSize(width: 1.25 * RulerOverlay.pointsPerInch, height: 1.25 * RulerOverlay.pointsPerInch)
    /// The curve's points, about the guide's middle, unturned.
    private var points: [CGPoint] = [
        CGPoint(x: -1.4 * RulerOverlay.pointsPerInch, y: 0.35 * RulerOverlay.pointsPerInch),
        CGPoint(x: -0.1 * RulerOverlay.pointsPerInch, y: -0.45 * RulerOverlay.pointsPerInch),
        CGPoint(x: 1.3 * RulerOverlay.pointsPerInch, y: 0.3 * RulerOverlay.pointsPerInch),
    ]
    /// The curve through them, as a line of short steps, and which pair
    /// of points each step lies between.
    private var spine: [CGPoint] = []
    private var spineSpan: [Int] = []

    private var gestures: [UIGestureRecognizer] = []
    private let move = UIPanGestureRecognizer()
    private let twist = UIRotationGestureRecognizer()
    private let slide = UIPanGestureRecognizer()
    private let doubleTap = UITapGestureRecognizer()
    private let tap = UITapGestureRecognizer()
    private var twoFingerStart: (center: CGPoint, angle: CGFloat, centroid: CGPoint, rotation: CGFloat)?
    /// One of the two fingers lifted mid-move: when it comes back the
    /// move starts afresh from where the guide is.
    private var twoFingerDipped = false
    private var steadier = PoseSteadier()
    private var slideStart: CGFloat = 0
    private var editStart: (center: CGPoint, radius: CGFloat, half: CGSize, finger: CGPoint, sides: CGPoint,
                            point: Int?, anchor: CGPoint)?
    private lazy var gate = RulerGestureGate(ruler: self)
    /// Off while a piece floats in its frame (its overlay takes touches).
    var gesturesAllowed = true { didSet { updateGestures() } }
    /// Touches the guide leaves to something over it (the stamp).
    var yieldsTouch: ((UITouch) -> Bool)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isHidden = true
        band.pointsPerInch = Self.pointsPerInch
        addSubview(band)
        stencil.isUserInteractionEnabled = false
        stencil.bounds = .zero
        addSubview(stencil)
        fillLayer.fillColor = RulerBand.fill.cgColor
        fillLayer.fillRule = .evenOdd
        fillLayer.strokeColor = nil
        edgeLayer.fillColor = nil
        edgeLayer.strokeColor = RulerBand.ink.cgColor
        edgeLayer.lineWidth = 1
        tickLayer.fillColor = nil
        tickLayer.strokeColor = RulerBand.ink.cgColor
        tickLayer.lineWidth = 0.75
        spineLayer.fillColor = nil
        spineLayer.strokeColor = RulerBand.ink.withAlphaComponent(0.55).cgColor
        spineLayer.lineWidth = 1
        spineLayer.lineDashPattern = [4, 4]
        pointLayer.fillColor = UIColor.white.withAlphaComponent(0.9).cgColor
        pointLayer.strokeColor = RulerBand.ink.cgColor
        pointLayer.lineWidth = 1.5
        for l in [fillLayer, edgeLayer, tickLayer, spineLayer, pointLayer] {
            l.frame = .zero
            l.contentsScale = UIScreen.main.scale
            stencil.layer.addSublayer(l)
        }
        infoLabel.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        infoLabel.textColor = RulerBand.ink
        infoLabel.backgroundColor = UIColor(white: 1, alpha: 0.85)
        infoLabel.textAlignment = .center
        infoLabel.layer.cornerRadius = 8
        infoLabel.clipsToBounds = true
        infoLabel.isHidden = true
        addSubview(infoLabel)
        updateShape()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Puts the guide's gestures on `view` (the canvas view); `undoTap`
    /// (the two-finger tap) waits for the two-finger move to fail.
    func install(on view: UIView, undoTap: UIGestureRecognizer?) {
        move.minimumNumberOfTouches = 2
        move.maximumNumberOfTouches = 2
        move.addTarget(self, action: #selector(twoFingers(_:)))
        twist.addTarget(self, action: #selector(twoFingers(_:)))
        slide.maximumNumberOfTouches = 1
        slide.addTarget(self, action: #selector(slid(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.addTarget(self, action: #selector(doubleTapped(_:)))
        tap.addTarget(self, action: #selector(tapped(_:)))
        tap.require(toFail: doubleTap)
        gestures = [move, twist, slide, doubleTap, tap]
        for g in gestures {
            g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            g.delegate = gate
            view.addGestureRecognizer(g)
        }
        undoTap?.require(toFail: move)
        updateGestures()
    }

    func setShown(_ shown: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        isHidden = !shown
        updateGestures()
        if shown { layoutGuide() }
        onShownChanged?(shown)
    }

    func setKind(_ k: GuideKind) {
        guard k != kind else { return }
        kind = k
        UserDefaults.standard.set(k.rawValue, forKey: Self.kindKey)
        infoLabel.isHidden = true
        updateShape()
        layoutGuide()
        onKindChanged?(k)
    }

    private func updateGestures() {
        for g in gestures { g.isEnabled = isShown && gesturesAllowed }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutGuide()
    }

    private var axis: CGPoint { CGPoint(x: cos(angle), y: sin(angle)) }
    private var normal: CGPoint { CGPoint(x: -sin(angle), y: cos(angle)) }

    private func layoutGuide() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let c = clamped(guideCenter ?? CGPoint(x: bounds.midX, y: bounds.midY))
        guideCenter = c
        band.isHidden = kind != .ruler
        stencil.isHidden = kind == .ruler
        if kind == .ruler {
            // Long enough to cross the screen from anywhere on it, at any angle.
            let length = ceil(2 * hypot(bounds.width, bounds.height))
            let size = CGSize(width: length, height: Self.thickness)
            if band.bounds.size != size {
                band.transform = .identity
                band.bounds = CGRect(origin: .zero, size: size)
                band.setNeedsDisplay()
            }
            band.center = c
            band.transform = CGAffineTransform(rotationAngle: angle)
        } else {
            stencil.center = c
            stencil.transform = CGAffineTransform(rotationAngle: angle)
        }
        infoLabel.sizeToFit()
        infoLabel.bounds.size = CGSize(width: infoLabel.bounds.width + 16, height: infoLabel.bounds.height + 8)
        infoLabel.center = kind == .curve ? toView(spine.isEmpty ? .zero : spine[spine.count / 2]) : c
    }

    /// The middle stays on screen.
    private func clamped(_ p: CGPoint) -> CGPoint {
        let r = bounds.insetBy(dx: 20, dy: 20)
        guard r.width > 0, r.height > 0 else { return p }
        return CGPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
    }

    // MARK: Guide space

    /// A view point about the guide's middle, unturned.
    private func toLocal(_ p: CGPoint) -> CGPoint {
        guard let c = guideCenter else { return p }
        let d = CGPoint(x: p.x - c.x, y: p.y - c.y)
        return CGPoint(x: d.x * cos(angle) + d.y * sin(angle), y: -d.x * sin(angle) + d.y * cos(angle))
    }

    private func toView(_ q: CGPoint) -> CGPoint {
        let c = guideCenter ?? .zero
        return CGPoint(x: c.x + q.x * cos(angle) - q.y * sin(angle), y: c.y + q.x * sin(angle) + q.y * cos(angle))
    }

    /// A view vector (a finger's travel) in guide space.
    private func localVector(_ v: CGPoint) -> CGPoint {
        CGPoint(x: v.x * cos(angle) + v.y * sin(angle), y: -v.x * sin(angle) + v.y * cos(angle))
    }

    // MARK: Shapes

    /// Draws the stencil for its kind and size (the ruler draws itself).
    private func updateShape() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        spineLayer.path = nil
        pointLayer.path = nil
        switch kind {
        case .ruler:
            fillLayer.path = nil
            edgeLayer.path = nil
            tickLayer.path = nil
        case .circle:
            let r = radius, o = radius + Self.rim
            let fill = CGMutablePath()
            fill.addEllipse(in: CGRect(x: -o, y: -o, width: 2 * o, height: 2 * o))
            fill.addEllipse(in: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r))
            fillLayer.fillRule = .evenOdd
            fillLayer.path = fill
            edgeLayer.path = fill
            // Every 5° round the hole; longer at 15° and the quarters.
            let ticks = CGMutablePath()
            for i in 0..<72 {
                let a = CGFloat(i) * .pi / 36
                let len: CGFloat = i % 18 == 0 ? 16 : i % 3 == 0 ? 10 : 5
                let u = CGPoint(x: cos(a), y: sin(a))
                ticks.move(to: CGPoint(x: u.x * r, y: u.y * r))
                ticks.addLine(to: CGPoint(x: u.x * (r + len), y: u.y * (r + len)))
            }
            addCross(to: ticks)
            tickLayer.path = ticks
        case .square:
            let w = halfSize.width, h = halfSize.height, m = Self.rim
            let fill = CGMutablePath()
            fill.addRoundedRect(in: CGRect(x: -w - m, y: -h - m, width: 2 * (w + m), height: 2 * (h + m)),
                                cornerWidth: 10, cornerHeight: 10)
            fill.addRect(CGRect(x: -w, y: -h, width: 2 * w, height: 2 * h))
            fillLayer.fillRule = .evenOdd
            fillLayer.path = fill
            edgeLayer.path = fill
            // Sixteenths along each side of the hole, from its corners.
            let ticks = CGMutablePath()
            let step = Self.pointsPerInch / 16
            func run(from a: CGPoint, along u: CGPoint, out n: CGPoint, length: CGFloat) {
                var i = 0
                while CGFloat(i) * step <= length + 0.01 {
                    let len: CGFloat = i % 16 == 0 ? 16 : i % 8 == 0 ? 12 : i % 4 == 0 ? 8 : i % 2 == 0 ? 6 : 3.5
                    let p = CGPoint(x: a.x + u.x * CGFloat(i) * step, y: a.y + u.y * CGFloat(i) * step)
                    ticks.move(to: p)
                    ticks.addLine(to: CGPoint(x: p.x + n.x * len, y: p.y + n.y * len))
                    i += 1
                }
            }
            run(from: CGPoint(x: -w, y: -h), along: CGPoint(x: 1, y: 0), out: CGPoint(x: 0, y: -1), length: 2 * w)
            run(from: CGPoint(x: -w, y: h), along: CGPoint(x: 1, y: 0), out: CGPoint(x: 0, y: 1), length: 2 * w)
            run(from: CGPoint(x: -w, y: -h), along: CGPoint(x: 0, y: 1), out: CGPoint(x: -1, y: 0), length: 2 * h)
            run(from: CGPoint(x: w, y: -h), along: CGPoint(x: 0, y: 1), out: CGPoint(x: 1, y: 0), length: 2 * h)
            addCross(to: ticks)
            tickLayer.path = ticks
        case .curve:
            buildSpine()
            let line = CGMutablePath()
            line.addLines(between: spine)
            // The band: the curve drawn wide, its outline made one shape.
            let outline = line.copy(strokingWithWidth: 2 * Self.curveHalf, lineCap: .round, lineJoin: .round,
                                    miterLimit: 10).normalized()
            fillLayer.fillRule = .nonZero
            fillLayer.path = outline
            edgeLayer.path = outline
            tickLayer.path = nil
            spineLayer.path = line
            let dots = CGMutablePath()
            for p in points { dots.addEllipse(in: CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14)) }
            pointLayer.path = dots
        }
    }

    /// A small cross at the middle, to line the hole up by.
    private func addCross(to path: CGMutablePath) {
        path.move(to: CGPoint(x: -7, y: 0))
        path.addLine(to: CGPoint(x: 7, y: 0))
        path.move(to: CGPoint(x: 0, y: -7))
        path.addLine(to: CGPoint(x: 0, y: 7))
    }

    /// The curve through the points: a centripetal Catmull–Rom spline
    /// (it passes through each point and never loops between them), in
    /// short steps.
    private func buildSpine() {
        spine.removeAll()
        spineSpan.removeAll()
        let n = points.count
        guard n >= 2 else { return }
        func at(_ i: Int) -> CGPoint {
            if i < 0 { return CGPoint(x: 2 * points[0].x - points[1].x, y: 2 * points[0].y - points[1].y) }
            if i >= n { return CGPoint(x: 2 * points[n - 1].x - points[n - 2].x, y: 2 * points[n - 1].y - points[n - 2].y) }
            return points[i]
        }
        for i in 0..<(n - 1) {
            let p0 = at(i - 1), p1 = at(i), p2 = at(i + 1), p3 = at(i + 2)
            let steps = max(8, Int(hypot(p2.x - p1.x, p2.y - p1.y) / 6))
            for s in 0..<steps {
                spine.append(Self.centripetal(p0, p1, p2, p3, CGFloat(s) / CGFloat(steps)))
                spineSpan.append(i)
            }
        }
        spine.append(points[n - 1])
        spineSpan.append(n - 2)
    }

    private static func centripetal(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ t: CGFloat) -> CGPoint {
        func knot(_ ti: CGFloat, _ a: CGPoint, _ b: CGPoint) -> CGFloat { ti + max(sqrt(hypot(b.x - a.x, b.y - a.y)), 1e-3) }
        func mix(_ a: CGPoint, _ b: CGPoint, _ ta: CGFloat, _ tb: CGFloat, _ u: CGFloat) -> CGPoint {
            let w = (u - ta) / (tb - ta)
            return CGPoint(x: a.x + (b.x - a.x) * w, y: a.y + (b.y - a.y) * w)
        }
        let t0: CGFloat = 0, t1 = knot(t0, p0, p1), t2 = knot(t1, p1, p2), t3 = knot(t2, p2, p3)
        let u = t1 + (t2 - t1) * t
        let a1 = mix(p0, p1, t0, t1, u), a2 = mix(p1, p2, t1, t2, u), a3 = mix(p2, p3, t2, t3, u)
        let b1 = mix(a1, a2, t0, t2, u), b2 = mix(a2, a3, t1, t3, u)
        return mix(b1, b2, t1, t2, u)
    }

    /// The nearest place on the curve to `q` (guide space): the point, the
    /// curve's normal there, the step it lies on and how far off it `q` is
    /// (+ toward the normal). `near`: search only steps about this one.
    private func onSpine(_ q: CGPoint, near: Int? = nil) -> (point: CGPoint, normal: CGPoint, step: Int, offset: CGFloat)? {
        guard spine.count >= 2 else { return nil }
        let last = spine.count - 2
        let range = near.map { max(0, $0 - 24)...min(last, $0 + 24) } ?? 0...last
        var best: (d: CGFloat, j: Int, t: CGFloat) = (.greatestFiniteMagnitude, 0, 0)
        for j in range {
            let a = spine[j], b = spine[j + 1]
            let ab = CGPoint(x: b.x - a.x, y: b.y - a.y)
            let len2 = max(ab.x * ab.x + ab.y * ab.y, 1e-6)
            let t = min(max(((q.x - a.x) * ab.x + (q.y - a.y) * ab.y) / len2, 0), 1)
            let p = CGPoint(x: a.x + ab.x * t, y: a.y + ab.y * t)
            let d = hypot(q.x - p.x, q.y - p.y)
            if d < best.d { best = (d, j, t) }
        }
        let j = best.j
        // Normals at the two ends of the step, blended along it, so the
        // edges run smoothly.
        func tangent(_ i: Int) -> CGPoint {
            let a = spine[max(i - 1, 0)], b = spine[min(i + 1, spine.count - 1)]
            let l = max(hypot(b.x - a.x, b.y - a.y), 1e-6)
            return CGPoint(x: (b.x - a.x) / l, y: (b.y - a.y) / l)
        }
        let ta = tangent(j), tb = tangent(j + 1)
        var tn = CGPoint(x: ta.x + (tb.x - ta.x) * best.t, y: ta.y + (tb.y - ta.y) * best.t)
        let l = max(hypot(tn.x, tn.y), 1e-6)
        tn = CGPoint(x: tn.x / l, y: tn.y / l)
        let n = CGPoint(x: -tn.y, y: tn.x)
        let a = spine[j], b = spine[j + 1]
        let p = CGPoint(x: a.x + (b.x - a.x) * best.t, y: a.y + (b.y - a.y) * best.t)
        let offset = (q.x - p.x) * n.x + (q.y - p.y) * n.y
        return (p, n, j, offset)
    }

    // MARK: Where things are

    /// Is `p` (view points) on the guide itself: the ruler's strip, a
    /// stencil's rim, the curve's band?
    func isOnGuide(_ p: CGPoint, slop: CGFloat = 8) -> Bool {
        guard isShown, guideCenter != nil else { return false }
        let q = toLocal(p)
        switch kind {
        case .ruler:
            return abs(q.y) <= Self.thickness / 2 + slop
        case .circle:
            let d = hypot(q.x, q.y)
            return d >= radius - slop && d <= radius + Self.rim + slop
        case .square:
            let w = halfSize.width, h = halfSize.height, m = Self.rim
            let inOuter = abs(q.x) <= w + m + slop && abs(q.y) <= h + m + slop
            let inHole = abs(q.x) < w - slop && abs(q.y) < h - slop
            return inOuter && !inHole
        case .curve:
            guard let s = onSpine(q) else { return false }
            return hypot(q.x - s.point.x, q.y - s.point.y) <= Self.curveHalf + slop
        }
    }

    /// For a stroke starting at `p`: a function putting each later point
    /// where the guide lets it go (along an edge, or held inside a hole),
    /// or nil when the stroke starts away from the guide.
    func snap(startingAt p: CGPoint) -> ((CGPoint) -> CGPoint)? {
        guard isShown, let c = guideCenter else { return nil }
        let q = toLocal(p)
        let reach = Self.snapReach
        // Guide space at the stroke's start (the guide holds still while
        // the Pencil draws).
        let cosA = cos(angle), sinA = sin(angle)
        let local: (CGPoint) -> CGPoint = { v in
            let d = CGPoint(x: v.x - c.x, y: v.y - c.y)
            return CGPoint(x: d.x * cosA + d.y * sinA, y: -d.x * sinA + d.y * cosA)
        }
        let view: (CGPoint) -> CGPoint = { l in
            CGPoint(x: c.x + l.x * cosA - l.y * sinA, y: c.y + l.x * sinA + l.y * cosA)
        }
        switch kind {
        case .ruler:
            guard abs(q.y) <= Self.thickness / 2 + reach else { return nil }
            let e = q.y >= 0 ? Self.thickness / 2 : -Self.thickness / 2
            return { v in view(CGPoint(x: local(v).x, y: e)) }
        case .circle:
            let r = radius, d = hypot(q.x, q.y)
            if d <= r - reach {
                // Inside the hole: kept inside it.
                return { v in
                    let l = local(v), dl = hypot(l.x, l.y)
                    return dl <= r ? v : view(CGPoint(x: l.x * r / dl, y: l.y * r / dl))
                }
            }
            guard d <= r + Self.rim + reach else { return nil }
            // On the rim or near the hole's edge: round the edge.
            return { v in
                let l = local(v), dl = hypot(l.x, l.y)
                guard dl > 1e-3 else { return view(CGPoint(x: r, y: 0)) }
                return view(CGPoint(x: l.x * r / dl, y: l.y * r / dl))
            }
        case .square:
            let w = halfSize.width, h = halfSize.height
            if abs(q.x) <= w - reach && abs(q.y) <= h - reach {
                return { v in
                    let l = local(v)
                    return view(CGPoint(x: min(max(l.x, -w), w), y: min(max(l.y, -h), h)))
                }
            }
            guard abs(q.x) <= w + Self.rim + reach, abs(q.y) <= h + Self.rim + reach else { return nil }
            // Round the hole's edge, corners and all: each point goes to
            // the nearest place on it.
            return { v in
                let l = local(v)
                if abs(l.x) < w && abs(l.y) < h {
                    return view(w - abs(l.x) < h - abs(l.y)
                                ? CGPoint(x: l.x < 0 ? -w : w, y: l.y)
                                : CGPoint(x: l.x, y: l.y < 0 ? -h : h))
                }
                return view(CGPoint(x: min(max(l.x, -w), w), y: min(max(l.y, -h), h)))
            }
        case .curve:
            guard let s = onSpine(q), abs(s.offset) <= Self.curveHalf + reach else { return nil }
            let side: CGFloat = s.offset >= 0 ? 1 : -1
            var step = s.step
            // Along that edge, keeping to the part of the curve it is on
            // (where the curve comes back near itself, it doesn't jump).
            return { [weak self] v in
                guard let self = self, let e = self.onSpine(local(v), near: step) else { return v }
                step = e.step
                return view(CGPoint(x: e.point.x + e.normal.x * side * Self.curveHalf,
                                    y: e.point.y + e.normal.y * side * Self.curveHalf))
            }
        }
    }

    /// The curve point under `q` (guide space), if any.
    private func pointIndex(near q: CGPoint) -> Int? {
        var best: (Int, CGFloat)?
        for (i, p) in points.enumerated() {
            let d = hypot(q.x - p.x, q.y - p.y)
            if d <= Self.pointReach, d < (best?.1 ?? .greatestFiniteMagnitude) { best = (i, d) }
        }
        return best?.0
    }

    // MARK: Gestures

    fileprivate func receives(_ touch: UITouch) -> Bool {
        !(yieldsTouch?(touch) ?? false)
    }

    fileprivate func together(_ g: UIGestureRecognizer, _ other: UIGestureRecognizer) -> Bool {
        (g === move && other === twist) || (g === twist && other === move)
    }

    /// One finger edits only on the guide: the ruler's strip, a stencil's
    /// rim, a curve point (a tap on the curve's band adds one; a double
    /// tap on a point takes it away).
    fileprivate func shouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === slide || g === doubleTap || g === tap, let v = g.view else { return true }
        let p = convert(g.location(in: v), from: v)
        switch kind {
        case .ruler:
            return g !== tap && isOnGuide(p)
        case .circle, .square:
            return g === slide && isOnGuide(p)
        case .curve:
            if g === tap { return isOnGuide(p) && pointIndex(near: toLocal(p)) == nil }
            if g === doubleTap { return points.count > 2 && pointIndex(near: toLocal(p)) != nil }
            return pointIndex(near: toLocal(p)) != nil
        }
    }

    @objc private func twoFingers(_ g: UIGestureRecognizer) {
        guard let v = move.view else { return }
        let active: (UIGestureRecognizer) -> Bool = { $0.state == .began || $0.state == .changed }
        guard active(move) || active(twist) else {
            // Lifted: back to where the guide stood just before the
            // fingers left (lifting nudges them).
            if twoFingerStart != nil, let pose = steadier.settled() {
                guideCenter = pose.center
                angle = pose.angle
                layoutGuide()
            }
            twoFingerStart = nil
            twoFingerDipped = false
            steadier.reset()
            infoLabel.isHidden = true
            return
        }
        // Only while both fingers are down: with one lifted, the other
        // alone would pull the guide toward it.
        let source: UIGestureRecognizer = active(move) ? move : twist
        guard source.numberOfTouches >= 2, !active(twist) || twist.numberOfTouches >= 2 else {
            twoFingerDipped = true
            return
        }
        let centroid = convert(source.location(in: v), from: v)
        if twoFingerStart == nil || twoFingerDipped, let c = guideCenter {
            twoFingerStart = (c, angle, centroid, twist.rotation)
            twoFingerDipped = false
        }
        guard let start = twoFingerStart else { return }
        // Turned about the fingers, holding at each 45° within 3°.
        var a = start.angle + (twist.rotation - start.rotation)
        let step = CGFloat.pi / 4
        let near = (a / step).rounded() * step
        if abs(a - near) < 3 * .pi / 180 { a = near }
        let turn = a - start.angle
        let d = CGPoint(x: start.center.x - start.centroid.x, y: start.center.y - start.centroid.y)
        let rd = CGPoint(x: d.x * cos(turn) - d.y * sin(turn), y: d.x * sin(turn) + d.y * cos(turn))
        angle = a
        guideCenter = clamped(CGPoint(x: centroid.x + rd.x, y: centroid.y + rd.y))
        steadier.record(center: guideCenter ?? centroid, angle: angle)
        var degrees = Int((a * 180 / .pi).rounded()) % (kind == .ruler ? 180 : 360)
        if degrees < 0 { degrees += kind == .ruler ? 180 : 360 }
        infoLabel.text = "\(degrees)°"
        infoLabel.isHidden = false
        layoutGuide()
    }

    @objc private func slid(_ g: UIPanGestureRecognizer) {
        guard let v = g.view else { return }
        switch kind {
        case .ruler:
            switch g.state {
            case .began:
                slideStart = band.zeroOffset
            case .changed, .ended:
                let t = g.translation(in: v)
                let along = t.x * axis.x + t.y * axis.y
                let limit = band.bounds.width / 2 - 40
                band.zeroOffset = min(max(slideStart + along, -limit), limit)
            default:
                break
            }
        case .circle, .square, .curve:
            reshape(g, in: v)
        }
    }

    /// One finger on a stencil's rim sizes it (the circle about its middle;
    /// the square from the side or corner held, the opposite side staying
    /// put); on a curve point, moves the point.
    private func reshape(_ g: UIPanGestureRecognizer, in v: UIView) {
        guard let c = guideCenter else { return }
        switch g.state {
        case .began:
            let q = toLocal(convert(g.location(in: v), from: v))
            let w = halfSize.width, h = halfSize.height
            // Which sides the finger holds: those it is within the rim of.
            let grab = Self.rim * 0.5
            let sides = CGPoint(x: abs(q.x) >= w - grab ? (q.x < 0 ? -1 : 1) : 0,
                                y: abs(q.y) >= h - grab ? (q.y < 0 ? -1 : 1) : 0)
            let i = kind == .curve ? pointIndex(near: q) : nil
            editStart = (c, radius, halfSize, q, sides, i, i.map { points[$0] } ?? .zero)
        case .changed, .ended:
            guard let s = editStart else { return }
            let t = g.translation(in: v)
            let d = localVector(CGPoint(x: t.x, y: t.y))
            let largest = max(bounds.width, bounds.height)
            switch kind {
            case .circle:
                let q = CGPoint(x: s.finger.x + d.x, y: s.finger.y + d.y)
                let grow = hypot(q.x, q.y) - hypot(s.finger.x, s.finger.y)
                radius = min(max(s.radius + grow, Self.smallest), largest)
                showInfo(String(format: "⌀ %.2f in", 2 * radius / Self.pointsPerInch))
            case .square:
                let dw = s.sides.x * d.x, dh = s.sides.y * d.y
                let w2 = min(max(2 * s.half.width + dw, 2 * Self.smallest), 2 * largest)
                let h2 = min(max(2 * s.half.height + dh, 2 * Self.smallest), 2 * largest)
                halfSize = CGSize(width: w2 / 2, height: h2 / 2)
                // The opposite side holds still: the middle moves half as far.
                let shift = CGPoint(x: s.sides.x * (w2 - 2 * s.half.width) / 2,
                                    y: s.sides.y * (h2 - 2 * s.half.height) / 2)
                guideCenter = CGPoint(x: s.center.x + shift.x * cos(angle) - shift.y * sin(angle),
                                      y: s.center.y + shift.x * sin(angle) + shift.y * cos(angle))
                showInfo(String(format: "%.2f × %.2f in", w2 / Self.pointsPerInch, h2 / Self.pointsPerInch))
            case .curve:
                guard let i = s.point, i < points.count else { return }
                points[i] = CGPoint(x: s.anchor.x + d.x, y: s.anchor.y + d.y)
            case .ruler:
                break
            }
            updateShape()
            layoutGuide()
            if g.state == .ended {
                editStart = nil
                infoLabel.isHidden = true
            }
        default:
            editStart = nil
            infoLabel.isHidden = true
        }
    }

    private func showInfo(_ text: String) {
        infoLabel.text = text
        infoLabel.isHidden = false
    }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        guard let v = g.view, let c = guideCenter else { return }
        switch kind {
        case .ruler:
            // 0 at the middle of the screen, where the ruler crosses it.
            let m = CGPoint(x: bounds.midX - c.x, y: bounds.midY - c.y)
            band.zeroOffset = m.x * axis.x + m.y * axis.y
        case .curve:
            // A point taken away (two always stay).
            let q = toLocal(convert(g.location(in: v), from: v))
            guard points.count > 2, let i = pointIndex(near: q) else { return }
            points.remove(at: i)
            updateShape()
        case .circle, .square:
            break
        }
    }

    /// A tap on the curve's band adds a point there, on the curve.
    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard kind == .curve, let v = g.view else { return }
        let q = toLocal(convert(g.location(in: v), from: v))
        guard let s = onSpine(q), s.step < spineSpan.count else { return }
        points.insert(s.point, at: spineSpan[s.step] + 1)
        updateShape()
    }

    // MARK: Inches

    /// Points on screen to the inch: 163 on an iPad mini, 132 on the other
    /// iPads (their screens have 326 and 264 pixels to the inch, at two
    /// pixels a point).
    static let pointsPerInch: CGFloat = {
        var model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        if model.isEmpty {
            var info = utsname()
            uname(&info)
            model = withUnsafeBytes(of: &info.machine) { raw in
                String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
        }
        let minis: Set<String> = ["iPad2,5", "iPad2,6", "iPad2,7", "iPad4,4", "iPad4,5", "iPad4,6",
                                  "iPad4,7", "iPad4,8", "iPad4,9", "iPad5,1", "iPad5,2", "iPad11,1",
                                  "iPad11,2", "iPad14,1", "iPad14,2", "iPad16,1", "iPad16,2"]
        return minis.contains(model) ? 163 : 132
    }()
}

/// The guide's gestures' delegate (the guide, a view, can't be: UIView has
/// its own gestureRecognizerShouldBegin).
private final class RulerGestureGate: NSObject, UIGestureRecognizerDelegate {
    weak var ruler: RulerOverlay?
    init(ruler: RulerOverlay) { self.ruler = ruler }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        ruler?.together(g, other) ?? false
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        ruler?.shouldBegin(g) ?? false
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        ruler?.receives(touch) ?? true
    }
}

/// Where a thing moved by two fingers (a guide, the stamp) stood over the
/// last moments, so that when the fingers lift it can stay where it was
/// just before: fingers leaving the glass roll and slip a little, and
/// that last nudge is not meant.
struct PoseSteadier {
    private var history: [(time: CFTimeInterval, center: CGPoint, angle: CGFloat)] = []
    /// How long before lifting counts as the lift itself.
    static let window: CFTimeInterval = 0.08

    mutating func reset() { history.removeAll() }

    mutating func record(center: CGPoint, angle: CGFloat) {
        let now = CACurrentMediaTime()
        history.append((now, center, angle))
        // Keep the last quarter second, and the pose before it.
        if let old = history.lastIndex(where: { now - $0.time > 0.25 }), old > 0 {
            history.removeFirst(old)
        }
    }

    /// The pose from just before the fingers lifted, when the last moments
    /// moved it only a little (more than that was meant: a flick); nil to
    /// keep it where it is.
    func settled() -> (center: CGPoint, angle: CGFloat)? {
        guard let last = history.last else { return nil }
        let now = CACurrentMediaTime()
        guard let before = history.last(where: { now - $0.time >= Self.window }) else {
            // All of it within the lift: back to where it started.
            guard let first = history.first else { return nil }
            return (first.center, first.angle)
        }
        let moved = hypot(last.center.x - before.center.x, last.center.y - before.center.y)
        let turned = abs(last.angle - before.angle)
        guard moved < 12, turned < 3 * .pi / 180 else { return nil }
        return (before.center, before.angle)
    }
}
