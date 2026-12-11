// CanvasView.swift
//
// The Metal view that receives Apple Pencil input. Finger touches are
// ignored for drawing (palm rejection for free) but drag with the move tool
// and draw the scissors' outline, as does a mouse; in the Simulator,
// mouse/finger input is accepted so the app can be clicked through.
//
// PieceOverlay, below, is the frame and handles around a cut-out or pasted
// piece while it is moved, turned and scaled into place. GuideOverlay is
// the menu button that rides a guide's corner, and its menu. RulerOverlay
// is the guides: the ruler, a circle or square stencil, a curve.

import MetalKit
import UIKit

final class CanvasView: MTKView {

    weak var renderer: Renderer?
    private var activeTouch: UITouch?
    /// Touchdown samples held back while Apple Pencil still reports a
    /// placeholder force for them (see feed(_:)).
    private var heldSamples: [StylusSample] = []
    private var strokeStarted = false

    /// True while the Pencil is down on the canvas (a move-tool touch that
    /// has not moved yet does not count; see Renderer.isMoving).
    var isDrawing: Bool { activeTouch != nil && moveStart == nil }

    /// The move tool: the Pencil, one finger or a mouse drags the marks
    /// across the paper instead of drawing.
    var moveMode = false
    /// Where a move-tool drag started (view points), until it ends.
    private var moveStart: CGPoint?

    /// The scissors: the Pencil, one finger or a mouse draws a closed
    /// outline; `onCut` gets it (view points) when the touch lifts.
    var cutMode = false { didSet { if !cutMode { clearLasso() } } }
    var onCut: (([CGPoint]) -> Void)?
    /// The stamp tool: the Pencil does not draw (the stamp, over the
    /// canvas, takes the touches that land on it).
    var stampMode = false
    /// A stroke has begun on this canvas (the tool as it is now made it).
    var onStroke: (() -> Void)?
    private var lasso: [CGPoint]?
    /// The ruler: given where a stroke starts (view points), the edge it
    /// runs along, as a function putting each point on it; nil for none.
    var strokeSnap: ((CGPoint) -> ((CGPoint) -> CGPoint)?)?
    private var snapToEdge: ((CGPoint) -> CGPoint)?
    private let lassoLayer = CAShapeLayer()
    private let lassoShade = CAShapeLayer()

    override init(frame: CGRect, device: MTLDevice?) {
        super.init(frame: frame, device: device)
        isMultipleTouchEnabled = true
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        preferredFramesPerSecond = 120
        enableSetNeedsDisplay = false
        isPaused = false
        autoResizeDrawable = true
        clearColor = MTLClearColor(red: 0.17, green: 0.17, blue: 0.18, alpha: 1)
        // The outline being drawn: white dashes over a dark line, so it
        // shows on any marks.
        lassoShade.strokeColor = UIColor(white: 0, alpha: 0.45).cgColor
        lassoShade.fillColor = UIColor(white: 1, alpha: 0.08).cgColor
        lassoShade.lineWidth = 3
        lassoShade.lineJoin = .round
        lassoLayer.strokeColor = UIColor.white.cgColor
        lassoLayer.fillColor = nil
        lassoLayer.lineWidth = 1.5
        lassoLayer.lineDashPattern = [6, 4]
        lassoLayer.lineJoin = .round
        layer.addSublayer(lassoShade)
        layer.addSublayer(lassoLayer)
    }

    /// Takes the scissors' outline off the screen.
    func clearLasso() {
        lasso = nil
        lassoLayer.path = nil
        lassoShade.path = nil
    }

    private func addLassoPoint(_ p: CGPoint) {
        guard var pts = lasso else { return }
        if let last = pts.last, hypot(p.x - last.x, p.y - last.y) < 1 { return }
        pts.append(p)
        lasso = pts
        let path = CGMutablePath()
        path.addLines(between: pts)
        path.closeSubpath()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lassoLayer.path = path
        lassoShade.path = path
        CATransaction.commit()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Off: the Pencil does not draw here (the mixing tray, while the
    /// tool is one it does not take).
    var drawingEnabled = true

    private func accepts(_ t: UITouch) -> Bool {
        if stampMode { return false }
        if !drawingEnabled && !moveMode && !cutMode { return false }
        #if targetEnvironment(simulator)
        return true
        #else
        // The move tool also takes a finger, or a mouse or trackpad click
        // (an indirect pointer, as the app supports indirect input).
        return t.type == .pencil || ((moveMode || cutMode) && (t.type == .direct || t.type == .indirectPointer))
        #endif
    }

    private func sample(_ t: UITouch) -> StylusSample {
        let raw = t.preciseLocation(in: self)
        let p = snapToEdge?(raw) ?? raw
        let canvas = renderer?.canvasPoint(fromViewPoint: p, scale: contentScaleFactor) ?? SIMD2<Float>(0, 0)
        var force: Float = 0.35
        if t.maximumPossibleForce > 0 && (t.type == .pencil || t.force > 0) {
            force = Float(t.force / t.maximumPossibleForce)
        }
        var altitude = Float.pi / 2
        var azimuth = SIMD2<Float>(0.7071, 0.7071)
        if t.type == .pencil {
            altitude = Float(t.altitudeAngle)
            let v = t.azimuthUnitVector(in: self)
            azimuth = SIMD2<Float>(Float(v.dx), Float(v.dy))
            // On the page, which may be turned on screen.
            if let r = renderer { azimuth = r.canvasDirection(fromViewVector: azimuth) }
        }
        return StylusSample(position: canvas, force: force, altitude: altitude,
                            azimuth: azimuth, timestamp: t.timestamp)
    }

    /// Apple Pencil's first samples in a stroke carry an estimated force
    /// (often a flat placeholder near a third of maximum) until the real
    /// value arrives a few samples later. Starting the stroke on that guess
    /// lays a heavy first dab, so the start is held until a measured force
    /// comes in and the held samples take that force.
    private func forceIsEstimated(_ t: UITouch) -> Bool {
        t.type == .pencil && t.estimatedPropertiesExpectingUpdates.contains(.force)
    }

    private func feed(_ t: UITouch) {
        let s = sample(t)
        if strokeStarted {
            renderer?.strokeMoved(s)
            return
        }
        heldSamples.append(s)
        // Never hold more than about 40 ms of input at 240 Hz.
        if !forceIsEstimated(t) || heldSamples.count >= 10 {
            startHeldStroke(force: forceIsEstimated(t) ? nil : s.force)
        }
    }

    private func startHeldStroke(force: Float?) {
        guard !strokeStarted, !heldSamples.isEmpty else { return }
        var held = heldSamples
        heldSamples.removeAll()
        if let f = force {
            for i in held.indices { held[i].force = f }
        }
        strokeStarted = true
        renderer?.strokeBegan(held[0])
        onStroke?()
        for s in held.dropFirst() { renderer?.strokeMoved(s) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let t = touches.first(where: { accepts($0) }) else { return }
        // Off the page (slid or zoomed past it) there is no paper to mark.
        if !moveMode && !cutMode, let r = renderer,
           !r.isInsideFrame(viewPoint: t.location(in: self), scale: contentScaleFactor) { return }
        activeTouch = t
        if moveMode {
            // The preview starts once the touch actually moves.
            moveStart = t.location(in: self)
            return
        }
        if cutMode {
            lasso = []
            addLassoPoint(t.location(in: self))
            return
        }
        strokeStarted = false
        heldSamples.removeAll()
        snapToEdge = strokeSnap?(t.preciseLocation(in: self))
        let all = event?.coalescedTouches(for: t) ?? [t]
        for touch in all { feed(touch) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        if let start = moveStart {
            let p = t.location(in: self)
            let shift = CGPoint(x: p.x - start.x, y: p.y - start.y)
            if renderer?.isMoving != true {
                guard hypot(shift.x, shift.y) >= 3 else { return }
                renderer?.beginMove()
            }
            renderer?.updateMove(viewTranslation: shift, scale: contentScaleFactor)
            return
        }
        if lasso != nil {
            for touch in event?.coalescedTouches(for: t) ?? [t] { addLassoPoint(touch.location(in: self)) }
            return
        }
        // Apple Pencil reports at 240 Hz; UIKit batches the extra samples
        // into coalesced touches delivered with each 120 Hz event.
        let all = event?.coalescedTouches(for: t) ?? [t]
        for touch in all { feed(touch) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        if let start = moveStart {
            let p = t.location(in: self)
            if renderer?.isMoving == true {
                renderer?.endMove(viewTranslation: CGPoint(x: p.x - start.x, y: p.y - start.y),
                                  scale: contentScaleFactor)
            }
            moveStart = nil
            activeTouch = nil
            return
        }
        if lasso != nil {
            addLassoPoint(t.location(in: self))
            activeTouch = nil
            let pts = lasso ?? []
            let xs = pts.map(\.x), ys = pts.map(\.y)
            // A tap or a line encloses nothing.
            if pts.count >= 3, let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max(),
               x1 - x0 >= 4, y1 - y0 >= 4 {
                onCut?(pts)
            } else {
                clearLasso()
            }
            return
        }
        let all = event?.coalescedTouches(for: t) ?? [t]
        for touch in all.dropLast() { feed(touch) }
        let last = sample(t)
        // A stroke still held here began and ended within the estimate.
        if !strokeStarted { startHeldStroke(force: forceIsEstimated(t) ? nil : last.force) }
        renderer?.strokeEnded(last)
        activeTouch = nil
        snapToEdge = nil
    }

    /// The mixing tray's eyedropper takes over the Pencil: the stroke it
    /// had begun goes, and the rest of the touch is ignored.
    func abandonStroke() {
        guard activeTouch != nil, moveStart == nil, lasso == nil else { return }
        if strokeStarted { renderer?.dropStroke() }
        heldSamples.removeAll()
        strokeStarted = false
        activeTouch = nil
        snapToEdge = nil
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        if moveStart != nil {
            renderer?.cancelMove()
            moveStart = nil
            activeTouch = nil
            return
        }
        if lasso != nil {
            clearLasso()
            activeTouch = nil
            return
        }
        if strokeStarted { renderer?.strokeEnded(nil) }
        heldSamples.removeAll()
        strokeStarted = false
        activeTouch = nil
        snapToEdge = nil
    }
}

/// The frame around a piece being placed (marks cut out with the scissors,
/// or a pasted image), over the canvas view. Drag inside it to move it,
/// drag a corner to scale it, drag the knob above it to turn it, or pinch
/// and twist with two fingers. Off each corner, past the scale handle,
/// stands a repeat handle: drag it out to lay copies of the piece in a
/// grid that way (back in to take them away). Each copy has a blue dot in
/// its middle: drag it to reshape the grid. In Skew (the panel over the
/// tools) the whole grid leans and spreads so that copy goes where it is
/// dragged; in Distort each dragged copy stays where it is put and the
/// grid bends smoothly between them, the piece and the corner copies
/// holding still unless dragged. Once placed, the copies are marks like
/// any others. A two-finger tap undoes the latest change to the piece.
///
/// The tools sit in a tray at the bottom, as icons: Cancel, Copy, Cut,
/// Tear, Hue, Tint, Guide, Remove and Place. Its handle (tap it, or drag it
/// down and up) puts the tray away and brings it back. Hue and Tint open
/// a panel over the tray with their sliders; Tear puts the frame's
/// handles away while the Pencil or a finger tears the piece, until it is
/// pressed again. A tap outside the piece, or Place, puts it down;
/// Cancel drops it (cut marks go back where they were).
final class PieceOverlay: UIView, UIGestureRecognizerDelegate {
    weak var renderer: Renderer?
    var onPlace: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?
    /// Cut was pressed: the cut marks go to the clipboard and off the page.
    var onCut: (() -> Void)?
    var onRemove: (() -> Void)?
    /// Tear was pressed (to start or to finish tearing).
    var onTear: (() -> Void)?
    /// Create Guide (or, for a guide being moved, Done) was pressed, or,
    /// for a guide, the canvas outside the frame was tapped.
    var onGuide: (() -> Void)?
    /// Two fingers tapped: undo.
    var onUndo: (() -> Void)?
    /// Three fingers tapped: redo.
    var onRedo: (() -> Void)?

    private let tray = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let handleArea = UIView()
    private let grabber = UIView()
    private let bar = UIStackView()
    private var trayHidden = false
    private static let handleHeight: CGFloat = 22

    private let cancelButton = PieceOverlay.iconButton("xmark", label: "Cancel")
    private let copyButton = PieceOverlay.iconButton("doc.on.doc", label: "Copy")
    private let cutButton = PieceOverlay.iconButton("scissors", label: "Cut")
    private let tearButton = PieceOverlay.iconButton(nil, label: "Tear", image: PieceOverlay.curledTearIcon())
    private let hueButton = PieceOverlay.iconButton("paintpalette", label: "Hue")
    private let tintButton = PieceOverlay.iconButton("drop.halffull", label: "Tint")
    private let guideButton = PieceOverlay.iconButton(nil, label: "Create Guide", image: PieceOverlay.dashedGridIcon())
    private let removeButton = PieceOverlay.iconButton("trash", label: "Remove")
    private let placeButton = PieceOverlay.iconButton("checkmark", label: "Place", filled: true)
    /// The piece is the guide, taken up to be moved (Edit Guide).
    private var editingGuide = false
    /// Faint lines between Remove and the tools, and between the tools and
    /// Cancel and Place.
    private let leftDivider = PieceOverlay.divider()
    private let rightDivider = PieceOverlay.divider()

    /// Over the tray: the sliders of Tear, Hue or Tint, or the grid of
    /// copies' Transform, Skew and Distort, one at a time.
    private enum Panel { case tear, hue, tint, grid }
    private var panelKind: Panel?
    /// Hue or Tint was pressed: its panel shows until pressed again.
    private var chosenPanel: Panel?
    private let panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private var panelPages: [Panel: UIView] = [:]
    private let sizeSlider = UISlider()
    private let scaleSlider = UISlider()
    private let sizeValue = UILabel()
    private let scaleValue = UILabel()
    private let hueSlider = UISlider()
    private let hueValue = UILabel()
    private let tintHueSlider = UISlider()
    private let tintAmountSlider = UISlider()
    private let tintSwatch = UIView()
    private let tintValue = UILabel()
    /// Transform, Skew or Distort, for dragging the copies' dots.
    private let modeControl = UISegmentedControl(items: ["Transform", "Skew", "Distort"])
    private static let modes: [PieceGrid.Mode] = [.transform, .skew, .distort]
    private let copiesLabel = UILabel()
    private let straightenButton = PieceOverlay.resetButton("Straighten") {}

    /// The tear tool is on: touches tear the piece instead of moving it.
    private(set) var tearing = false
    private var tearTouch: UITouch?
    private var gestures: [UIGestureRecognizer] = []

    private let frameLayer = CAShapeLayer()
    private let frameShade = CAShapeLayer()
    private let gridLayer = CAShapeLayer()
    private let handleLayer = CAShapeLayer()
    private let repeatLayer = CAShapeLayer()
    /// Lines between the copies' middles, and the blue dot of the copy
    /// hovered over (or being dragged).
    private let meshLayer = CAShapeLayer()
    private let dotLayer = CAShapeLayer()
    /// Red rings round the copies dragged in Distort, and the X on one
    /// hovered over (a tap there lets it go back to the grid).
    private let pinLayer = CAShapeLayer()
    /// Where the Pencil or pointer hovers (view points), if it does.
    private var hoverPoint: CGPoint?
    /// The piece's corners in view points (clockwise from its top left),
    /// the grid of copies' outer corners (the same with no copies), and
    /// the outline round all the copies.
    private var corners: [CGPoint] = []
    private var outer: [CGPoint] = []
    private var outline: CGPath?
    private var copies: [Renderer.PieceCopyOnScreen] = []
    /// The copies' dots (not the piece's own), in view points.
    private var dots: [(column: Int, row: Int, at: CGPoint)] = []
    private var knob: CGPoint?
    private var repeatHandles: [CGPoint] = []
    /// The crop handles, at the middle of each side (top, right, bottom,
    /// left), in view points; none while tearing or for the guide being
    /// moved.
    private var cropHandles: [CGPoint] = []
    private var startCrop = SIMD4<Float>(0, 0, 1, 1)
    private enum Grab {
        case move, scale, turn, repeats(corner: Int), copy(column: Int, row: Int)
        /// A side's crop handle: 0 top, 1 right, 2 bottom, 3 left.
        case crop(side: Int)
    }
    private var grab: Grab?
    private var grabStart = CGPoint.zero
    private var startPose: Renderer.PiecePose?
    private var startGrid: PieceGrid?
    /// A dragged copy's offset off the grid when the drag began (Distort).
    private var startOffset = SIMD2<Float>(0, 0)
    private var twoFingerStart: (pose: Renderer.PiecePose, centroid: CGPoint)?
    private let pinch = UIPinchGestureRecognizer()
    private let twist = UIRotationGestureRecognizer()
    private let undoTap = UITapGestureRecognizer()
    private let redoTap = UITapGestureRecognizer()
    private static let knobDistance: CGFloat = 32
    private static let grabRadius: CGFloat = 28
    /// How far a repeat handle stands off its corner (view points).
    private static let repeatDistance: CGFloat = 30
    /// New copies' spacing, as a share of the piece's width and height.
    private static let usualGap = SIMD2<Float>(0.1, 0.1)
    /// A copy's dot: its radius, and how near a touch takes it (view points).
    private static let dotRadius: CGFloat = 6
    private static let dotReach: CGFloat = 20

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        frameShade.strokeColor = UIColor(white: 0, alpha: 0.45).cgColor
        frameShade.fillColor = nil
        frameShade.lineWidth = 3
        frameLayer.strokeColor = UIColor.white.cgColor
        frameLayer.fillColor = nil
        frameLayer.lineWidth = 1.5
        gridLayer.strokeColor = UIColor.white.withAlphaComponent(0.85).cgColor
        gridLayer.fillColor = nil
        gridLayer.lineWidth = 1
        gridLayer.lineDashPattern = [5, 4]
        gridLayer.shadowColor = UIColor.black.cgColor
        gridLayer.shadowOpacity = 0.5
        gridLayer.shadowRadius = 1
        gridLayer.shadowOffset = .zero
        handleLayer.fillColor = UIColor.white.cgColor
        handleLayer.strokeColor = UIColor.tintColor.cgColor
        handleLayer.lineWidth = 2
        repeatLayer.fillColor = UIColor.white.cgColor
        repeatLayer.strokeColor = UIColor.tintColor.cgColor
        repeatLayer.lineWidth = 1.5
        meshLayer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.55).cgColor
        meshLayer.fillColor = nil
        meshLayer.lineWidth = 1
        dotLayer.fillColor = UIColor.systemBlue.cgColor
        dotLayer.strokeColor = UIColor.white.cgColor
        dotLayer.lineWidth = 1.5
        dotLayer.shadowColor = UIColor.black.cgColor
        dotLayer.shadowOpacity = 0.35
        dotLayer.shadowRadius = 1.5
        dotLayer.shadowOffset = .zero
        pinLayer.strokeColor = UIColor.systemRed.cgColor
        pinLayer.fillColor = nil
        pinLayer.lineWidth = 2
        pinLayer.lineCap = .round
        pinLayer.shadowColor = UIColor.black.cgColor
        pinLayer.shadowOpacity = 0.35
        pinLayer.shadowRadius = 1.5
        pinLayer.shadowOffset = .zero
        for l in [frameShade, frameLayer, gridLayer, meshLayer, handleLayer, repeatLayer, dotLayer, pinLayer] {
            layer.addSublayer(l)
        }
        // The Pencil or a pointer hovering shows the copy's dot under it.
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        addGestureRecognizer(hover)

        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.maximumNumberOfTouches = 1
        pinch.addTarget(self, action: #selector(twoFingers(_:)))
        twist.addTarget(self, action: #selector(twoFingers(_:)))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        undoTap.addTarget(self, action: #selector(twoFingerTapped))
        undoTap.numberOfTouchesRequired = 2
        undoTap.require(toFail: pinch)
        undoTap.require(toFail: twist)
        redoTap.addTarget(self, action: #selector(threeFingerTapped))
        redoTap.numberOfTouchesRequired = 3
        redoTap.require(toFail: pinch)
        redoTap.require(toFail: twist)
        let touchTypes = [UITouch.TouchType.direct, .pencil, .indirectPointer].map { NSNumber(value: $0.rawValue) }
        for g in [drag, pinch, twist, tap, undoTap, redoTap] as [UIGestureRecognizer] {
            g.delegate = self
            g.allowedTouchTypes = touchTypes
            addGestureRecognizer(g)
        }
        undoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        redoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        gestures = [drag, pinch, twist, tap, undoTap, redoTap]

        cancelButton.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        guideButton.addAction(UIAction { [weak self] _ in self?.onGuide?() }, for: .touchUpInside)
        placeButton.addAction(UIAction { [weak self] _ in self?.onPlace?() }, for: .touchUpInside)
        copyButton.addAction(UIAction { [weak self] _ in self?.onCopy?() }, for: .touchUpInside)
        cutButton.addAction(UIAction { [weak self] _ in self?.onCut?() }, for: .touchUpInside)
        removeButton.addAction(UIAction { [weak self] _ in self?.onRemove?() }, for: .touchUpInside)
        tearButton.addAction(UIAction { [weak self] _ in self?.onTear?() }, for: .touchUpInside)
        hueButton.addAction(UIAction { [weak self] _ in self?.choosePanel(.hue) }, for: .touchUpInside)
        tintButton.addAction(UIAction { [weak self] _ in self?.choosePanel(.tint) }, for: .touchUpInside)
        buildTray()
        buildPanel()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private var viewScale: CGFloat { (superview ?? self).contentScaleFactor }

    // MARK: The tray

    private static func iconButton(_ symbol: String?, label: String, image: UIImage? = nil,
                                   filled: Bool = false) -> UIButton {
        var c = filled ? UIButton.Configuration.filled() : UIButton.Configuration.plain()
        c.image = image ?? symbol.flatMap {
            UIImage(systemName: $0, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium))
        }
        c.cornerStyle = .capsule
        c.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
        let b = UIButton(configuration: c)
        b.accessibilityLabel = label
        b.toolTip = label
        b.widthAnchor.constraint(equalToConstant: 44).isActive = true
        b.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return b
    }

    /// The custom icons' canvas: drawn about 19 points across, as large
    /// as the symbols beside them (17 point, medium).
    private static let iconSize = CGSize(width: 24, height: 24)

    /// Tear's icon: a sheet whose top edge is torn, its torn corner
    /// curling forward.
    private static func curledTearIcon() -> UIImage {
        // Drawn on a 22-point layout, then enlarged about its middle to
        // fill the icon canvas.
        let grow = CGAffineTransform(translationX: 12, y: 12).scaledBy(x: 1.35, y: 1.35)
            .translatedBy(x: -11, y: -12.2)
        let image = UIGraphicsImageRenderer(size: iconSize).image { _ in
            UIColor.black.setStroke()
            // The sheet: straight sides and bottom, a jagged top that
            // stops short of the right side, where the corner curls.
            let sheet = UIBezierPath()
            sheet.move(to: CGPoint(x: 13.5, y: 6.2))
            let teeth: [CGPoint] = [CGPoint(x: 11.6, y: 8.4), CGPoint(x: 9.7, y: 5.6), CGPoint(x: 7.8, y: 8.2),
                                    CGPoint(x: 5.9, y: 5.4), CGPoint(x: 4, y: 7.6)]
            for t in teeth { sheet.addLine(to: t) }
            sheet.addLine(to: CGPoint(x: 4, y: 19))
            sheet.addLine(to: CGPoint(x: 18, y: 19))
            sheet.addLine(to: CGPoint(x: 18, y: 11))
            sheet.apply(grow)
            sheet.lineWidth = 1.8
            sheet.lineJoinStyle = .round
            sheet.lineCapStyle = .round
            sheet.stroke()
            // The curl: the torn corner rolled over towards the viewer.
            let curl = UIBezierPath()
            curl.move(to: CGPoint(x: 13.5, y: 6.2))
            curl.addCurve(to: CGPoint(x: 18, y: 11), controlPoint1: CGPoint(x: 13.2, y: 10.4),
                          controlPoint2: CGPoint(x: 15.4, y: 11.6))
            curl.addCurve(to: CGPoint(x: 13.5, y: 6.2), controlPoint1: CGPoint(x: 18.4, y: 8.2),
                          controlPoint2: CGPoint(x: 16.6, y: 5.4))
            curl.apply(grow)
            curl.lineWidth = 1.6
            curl.lineJoinStyle = .round
            curl.stroke()
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    /// Create Guide's icon: a square grid drawn in dashes.
    private static func dashedGridIcon() -> UIImage {
        let image = UIGraphicsImageRenderer(size: iconSize).image { _ in
            UIColor.black.setStroke()
            let lo: CGFloat = 2.5, hi: CGFloat = 21.5, step = (hi - lo) / 3
            let grid = UIBezierPath()
            for i in 0...3 {
                let v = lo + step * CGFloat(i)
                grid.move(to: CGPoint(x: v, y: lo)); grid.addLine(to: CGPoint(x: v, y: hi))
                grid.move(to: CGPoint(x: lo, y: v)); grid.addLine(to: CGPoint(x: hi, y: v))
            }
            grid.lineWidth = 1.6
            grid.lineCapStyle = .butt
            // Two dashes to a cell's side, one centred on each crossing.
            let dash = step / 2 * 0.72
            grid.setLineDash([dash, step / 2 - dash], count: 2, phase: dash / 2)
            grid.stroke()
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    private static func divider() -> UIView {
        let v = UIView()
        v.backgroundColor = .separator
        v.isAccessibilityElement = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return v
    }

    /// A tool button lit (its panel open, or tearing) or not. A plain
    /// button's background must be clear, not nil: nil fills it with the
    /// tint colour, hiding a tint-coloured icon.
    private static func setLit(_ b: UIButton, _ lit: Bool) {
        b.configuration?.baseForegroundColor = lit ? .white : .tintColor
        b.configuration?.background.backgroundColor = lit ? .tintColor : .clear
    }

    private func buildTray() {
        tray.layer.cornerRadius = 20
        tray.clipsToBounds = true
        tray.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tray)
        handleArea.translatesAutoresizingMaskIntoConstraints = false
        handleArea.accessibilityLabel = "Hide tools"
        handleArea.isAccessibilityElement = true
        handleArea.accessibilityTraits = .button
        grabber.backgroundColor = .tertiaryLabel
        grabber.layer.cornerRadius = 2.5
        grabber.translatesAutoresizingMaskIntoConstraints = false
        handleArea.addSubview(grabber)
        // Remove at the far left and Cancel and Place at the far right,
        // each set off by a divider.
        for v in [removeButton, leftDivider, copyButton, cutButton, tearButton, hueButton, tintButton, guideButton,
                  rightDivider, cancelButton, placeButton] {
            bar.addArrangedSubview(v)
        }
        bar.setCustomSpacing(10, after: removeButton)
        bar.setCustomSpacing(10, after: leftDivider)
        bar.setCustomSpacing(10, after: guideButton)
        bar.setCustomSpacing(10, after: rightDivider)
        bar.axis = .horizontal
        bar.spacing = 6
        bar.alignment = .center
        bar.translatesAutoresizingMaskIntoConstraints = false
        tray.contentView.addSubview(handleArea)
        tray.contentView.addSubview(bar)
        NSLayoutConstraint.activate([
            tray.centerXAnchor.constraint(equalTo: centerXAnchor),
            tray.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -16),
            handleArea.topAnchor.constraint(equalTo: tray.contentView.topAnchor),
            handleArea.leadingAnchor.constraint(equalTo: tray.contentView.leadingAnchor),
            handleArea.trailingAnchor.constraint(equalTo: tray.contentView.trailingAnchor),
            handleArea.heightAnchor.constraint(equalToConstant: Self.handleHeight),
            grabber.centerXAnchor.constraint(equalTo: handleArea.centerXAnchor),
            grabber.centerYAnchor.constraint(equalTo: handleArea.centerYAnchor, constant: 2),
            grabber.widthAnchor.constraint(equalToConstant: 36),
            grabber.heightAnchor.constraint(equalToConstant: 5),
            bar.topAnchor.constraint(equalTo: handleArea.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: tray.contentView.leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: tray.contentView.trailingAnchor, constant: -10),
            bar.bottomAnchor.constraint(equalTo: tray.contentView.bottomAnchor, constant: -8),
        ])
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTapped))
        let pull = UIPanGestureRecognizer(target: self, action: #selector(handlePulled(_:)))
        handleArea.addGestureRecognizer(tap)
        handleArea.addGestureRecognizer(pull)
    }

    @objc private func handleTapped() {
        setTrayHidden(!trayHidden, animated: true)
    }

    /// Drag the handle down to put the tray away, up to bring it back.
    @objc private func handlePulled(_ g: UIPanGestureRecognizer) {
        let down = trayHeightBelowHandle
        switch g.state {
        case .changed:
            let base: CGFloat = trayHidden ? down : 0
            let y = min(max(base + g.translation(in: self).y, 0), down)
            tray.transform = CGAffineTransform(translationX: 0, y: y)
            panel.alpha = 1 - y / max(down, 1)
        case .ended, .cancelled:
            let base: CGFloat = trayHidden ? down : 0
            let y = base + g.translation(in: self).y + g.velocity(in: self).y * 0.15
            setTrayHidden(y > down / 2, animated: true)
        default:
            break
        }
    }

    private var trayHeightBelowHandle: CGFloat { max(tray.bounds.height - Self.handleHeight, 0) }

    private func setTrayHidden(_ hidden: Bool, animated: Bool) {
        trayHidden = hidden
        handleArea.accessibilityLabel = hidden ? "Show tools" : "Hide tools"
        let apply = {
            self.tray.transform = hidden ? CGAffineTransform(translationX: 0, y: self.trayHeightBelowHandle) : .identity
            self.panel.alpha = hidden ? 0 : 1
        }
        if animated {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .curveEaseOut],
                           animations: apply)
        } else {
            apply()
        }
        panel.isUserInteractionEnabled = !hidden
    }

    // MARK: The panel over the tray

    private func buildPanel() {
        panel.layer.cornerRadius = 14
        panel.clipsToBounds = true
        panel.isHidden = true
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)

        // Tear: Size, how wide the tear is at a medium press (4 to 60
        // points); Scale, how large its wander and fibres are (a quarter to
        // four times the usual, evenly by ratio). Each pull keeps the scale
        // it began with.
        sizeSlider.minimumValue = 4
        sizeSlider.maximumValue = 60
        sizeSlider.value = renderer?.tearSize ?? 12
        scaleSlider.minimumValue = -2
        scaleSlider.maximumValue = 2
        scaleSlider.value = log2(renderer?.tearScale ?? 1)
        sizeSlider.accessibilityLabel = "Tear size"
        scaleSlider.accessibilityLabel = "Tear scale"
        sizeSlider.addAction(UIAction { [weak self] _ in self?.tearSlid() }, for: .valueChanged)
        scaleSlider.addAction(UIAction { [weak self] _ in self?.tearSlid() }, for: .valueChanged)
        let tearTitle = UILabel()
        tearTitle.text = "Tear"
        tearTitle.font = .preferredFont(forTextStyle: .headline)
        tearTitle.textAlignment = .center
        panelPages[.tear] = Self.column([tearTitle,
                                         Self.side([Self.cell("Size", sizeSlider, sizeValue),
                                                    Self.cell("Scale", scaleSlider, scaleValue)])])
        showTearValues()

        // Hue: half a turn round the wheel either way.
        hueSlider.minimumValue = -0.5
        hueSlider.maximumValue = 0.5
        hueSlider.accessibilityLabel = "Hue shift"
        let rainbow = Self.rainbow(width: 240)
        hueSlider.setMinimumTrackImage(rainbow, for: .normal)
        hueSlider.setMaximumTrackImage(rainbow, for: .normal)
        hueSlider.addAction(UIAction { [weak self] _ in self?.styleSlid() }, for: .valueChanged)
        panelPages[.hue] = Self.column([Self.row("Hue", hueSlider, hueValue),
                                        Self.resetButton("No Shift") { [weak self] in self?.reset(.hue) }])

        // Tint: a colour off the strip, and how far it goes.
        tintHueSlider.minimumValue = 0
        tintHueSlider.maximumValue = 1
        tintHueSlider.accessibilityLabel = "Tint colour"
        tintHueSlider.setMinimumTrackImage(rainbow, for: .normal)
        tintHueSlider.setMaximumTrackImage(rainbow, for: .normal)
        tintAmountSlider.minimumValue = 0
        tintAmountSlider.maximumValue = 1
        tintAmountSlider.accessibilityLabel = "Tint strength"
        for s in [tintHueSlider, tintAmountSlider] {
            s.addAction(UIAction { [weak self] _ in self?.styleSlid() }, for: .valueChanged)
        }
        tintSwatch.layer.cornerRadius = 9
        tintSwatch.layer.borderWidth = 1
        tintSwatch.layer.borderColor = UIColor.separator.cgColor
        tintSwatch.widthAnchor.constraint(equalToConstant: 18).isActive = true
        tintSwatch.heightAnchor.constraint(equalToConstant: 18).isActive = true
        panelPages[.tint] = Self.column([Self.side([Self.cell("Colour", tintHueSlider, tintSwatch),
                                                    Self.cell("Strength", tintAmountSlider, tintValue)]),
                                         Self.resetButton("No Tint") { [weak self] in self?.reset(.tint) }])

        // The grid of copies: Transform, Skew or Distort for dragging their dots, how
        // many there are, Straighten (the grid square again) and No Copies.
        modeControl.selectedSegmentIndex = 0
        modeControl.accessibilityLabel = "Reshape copies"
        modeControl.addAction(UIAction { [weak self] _ in self?.modeChosen() }, for: .valueChanged)
        straightenButton.addAction(UIAction { [weak self] _ in self?.straighten() }, for: .touchUpInside)
        copiesLabel.font = .preferredFont(forTextStyle: .footnote)
        copiesLabel.textColor = .secondaryLabel
        let copiesRow = UIStackView(arrangedSubviews: [modeControl, copiesLabel, UIView(), straightenButton,
                                                       Self.resetButton("No Copies") { [weak self] in
                                                           self?.reset(.grid)
                                                       }])
        copiesRow.alignment = .center
        copiesRow.spacing = 10
        panelPages[.grid] = Self.column([copiesRow])

        // Each slider's change can be undone: the piece is noted as a drag starts.
        for s in [hueSlider, tintHueSlider, tintAmountSlider] {
            s.addAction(UIAction { [weak self] _ in self?.renderer?.notePieceEdit() }, for: .touchDown)
        }
        for page in panelPages.values {
            page.translatesAutoresizingMaskIntoConstraints = false
            page.isHidden = true
            panel.contentView.addSubview(page)
            NSLayoutConstraint.activate([
                page.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 14),
                page.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor, constant: -14),
                page.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 10),
                page.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -10),
            ])
        }
        NSLayoutConstraint.activate([
            panel.widthAnchor.constraint(equalToConstant: 470),
            panel.bottomAnchor.constraint(equalTo: tray.topAnchor, constant: -10),
            panel.centerXAnchor.constraint(equalTo: tray.centerXAnchor),
        ])
    }

    private static func row(_ name: String, _ slider: UISlider, _ value: UILabel?) -> UIStackView {
        let label = UILabel()
        label.text = name
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.widthAnchor.constraint(equalToConstant: 66).isActive = true
        var views: [UIView] = [label, slider]
        if let v = value {
            v.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
            v.textAlignment = .right
            v.widthAnchor.constraint(equalToConstant: 52).isActive = true
            views.append(v)
        }
        let row = UIStackView(arrangedSubviews: views)
        row.spacing = 10
        row.alignment = .center
        return row
    }

    /// One of two or more sliders laid side by side: its name and value
    /// (or swatch) above it.
    private static func cell(_ name: String, _ slider: UISlider, _ value: UIView?) -> UIStackView {
        let label = UILabel()
        label.text = name
        label.font = .preferredFont(forTextStyle: .subheadline)
        var top: [UIView] = [label, UIView()]
        if let v = value {
            if let l = v as? UILabel {
                l.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
                l.textAlignment = .right
            }
            top.append(v)
        }
        let heading = UIStackView(arrangedSubviews: top)
        heading.alignment = .center
        let c = UIStackView(arrangedSubviews: [heading, slider])
        c.axis = .vertical
        c.spacing = 2
        return c
    }

    private static func side(_ cells: [UIView]) -> UIStackView {
        let s = UIStackView(arrangedSubviews: cells)
        s.axis = .horizontal
        s.distribution = .fillEqually
        s.spacing = 18
        return s
    }

    private static func column(_ rows: [UIView]) -> UIStackView {
        let c = UIStackView(arrangedSubviews: rows)
        c.axis = .vertical
        c.spacing = 6
        return c
    }

    private static func resetButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        var c = UIButton.Configuration.gray()
        c.title = title
        c.cornerStyle = .capsule
        c.buttonSize = .small
        return UIButton(configuration: c, primaryAction: UIAction { _ in action() })
    }

    private static func rainbow(width: CGFloat) -> UIImage {
        let size = CGSize(width: width, height: 6)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            let n = 48
            for i in 0..<n {
                let c = PaperPresets.hueColor(CGFloat(i) / CGFloat(n))
                UIColor(red: c[0], green: c[1], blue: c[2], alpha: 1).setFill()
                ctx.fill(CGRect(x: width * CGFloat(i) / CGFloat(n), y: 0, width: width / CGFloat(n) + 1, height: 6))
            }
        }
        return image.resizableImage(withCapInsets: .zero, resizingMode: .stretch)
    }

    /// Hue or Tint pressed: its panel opens, or closes if it was open.
    private func choosePanel(_ p: Panel) {
        chosenPanel = chosenPanel == p ? nil : p
        if trayHidden { setTrayHidden(false, animated: true) }
        showPanel()
    }

    /// The panel that shows: the tear's while tearing, else Hue's or
    /// Tint's when chosen, else Transform, Skew and Distort while there are copies.
    private func showPanel() {
        var kind: Panel?
        if tearing {
            kind = .tear
        } else if editingGuide {
            kind = nil
        } else if let c = chosenPanel {
            kind = c
        } else if renderer?.pieceStyle?.grid != nil {
            kind = .grid
        }
        panelKind = kind
        for (k, page) in panelPages { page.isHidden = k != kind }
        panel.isHidden = kind == nil
        showStyle()
        Self.setLit(hueButton, kind == .hue)
        Self.setLit(tintButton, kind == .tint)
        Self.setLit(tearButton, tearing)
    }

    private func tearSlid() {
        renderer?.tearSize = sizeSlider.value.rounded()
        renderer?.tearScale = exp2(scaleSlider.value)
        showTearValues()
    }

    private func showTearValues() {
        sizeValue.text = "\(Int(sizeSlider.value.rounded())) pt"
        scaleValue.text = String(format: "%.2g×", Double(exp2(scaleSlider.value)))
    }

    /// The sliders of the panel showing set the piece's colour.
    private func styleSlid() {
        guard let r = renderer, var style = r.pieceStyle else { return }
        switch panelKind {
        case .hue:
            // Snaps to no shift near the middle.
            var h = hueSlider.value
            if abs(h) < 0.01 { h = 0 }
            style.hue = h
        case .tint:
            let c = PaperPresets.hueColor(CGFloat(tintHueSlider.value))
            style.tint = SIMD4<Float>(Float(c[0]), Float(c[1]), Float(c[2]), tintAmountSlider.value)
        default:
            return
        }
        r.setPieceStyle(style)
        showStyle()
        refresh()
    }

    /// No Shift, No Tint, No Copies.
    private func reset(_ kind: Panel) {
        guard let r = renderer, var style = r.pieceStyle else { return }
        r.notePieceEdit()
        switch kind {
        case .hue: style.hue = 0
        case .tint: style.tint = PieceStyle().tint
        case .grid: style.grid = nil
        case .tear: return
        }
        r.setPieceStyle(style)
        showPanel()
        refresh()
    }

    /// Transform, Skew or Distort chosen. Leaving Distort, the whole grid
    /// leans through the first copy dragged there (the others go back on
    /// the grid); Distort starts from the grid as it leans.
    private func modeChosen() {
        guard let r = renderer, var style = r.pieceStyle, var g = style.grid else { return }
        let i = modeControl.selectedSegmentIndex
        let mode = Self.modes.indices.contains(i) ? Self.modes[i] : .transform
        guard mode != g.mode else { return }
        r.notePieceEdit()
        if mode == .distort {
            g.mode = .distort
        } else {
            g = g.skewedFromFirstPin(size: SIMD2<Float>(1, 1))
            g.mode = mode
        }
        style.grid = g
        r.setPieceStyle(style)
        showPanel()
        refresh()
    }

    /// Straighten: the copies back on a square grid, as first laid.
    private func straighten() {
        guard let r = renderer, var style = r.pieceStyle, var g = style.grid, g.isShaped else { return }
        r.notePieceEdit()
        g.skewX = .zero
        g.skewY = .zero
        g.pins = []
        style.grid = g
        r.setPieceStyle(style)
        showPanel()
        refresh()
    }

    /// The sliders and labels as the piece's colour and repeats stand.
    private func showStyle() {
        guard let style = renderer?.pieceStyle else { return }
        hueSlider.value = style.hue
        hueValue.text = "\(Int((style.hue * 360).rounded()))°"
        tintAmountSlider.value = style.tint.w
        tintValue.text = "\(Int((style.tint.w * 100).rounded()))%"
        if style.tint.w > 0 {
            tintSwatch.backgroundColor = UIColor(red: CGFloat(style.tint.x), green: CGFloat(style.tint.y),
                                                 blue: CGFloat(style.tint.z), alpha: 1)
        } else {
            tintSwatch.backgroundColor = .clear
        }
        if let g = style.grid {
            modeControl.selectedSegmentIndex = Self.modes.firstIndex(of: g.mode) ?? 0
            copiesLabel.text = "\(g.columns.count) × \(g.rows.count)"
            straightenButton.isEnabled = g.isShaped
        }
        hueButton.accessibilityValue = style.hue == 0 ? nil : hueValue.text
        tintButton.accessibilityValue = style.tint.w == 0 ? nil : tintValue.text
    }

    // MARK: State from the controller

    /// Copy and Remove show for cut marks, not a pasted image; Copy is used
    /// once (after it, the frame holds the copy). While tearing, Copy,
    /// Remove, Guide and Place wait.
    ///
    /// For the guide taken up to be moved (`guide`), Cancel, Copy, Hue and
    /// Tint go; Remove deletes the guide, Guide (filled) holds it again (as
    /// a tap outside the frame does) and Place releases it onto the page.
    func update(cut: Bool, copied: Bool, tearing: Bool, guide: Bool = false) {
        editingGuide = guide
        cancelButton.isHidden = guide
        copyButton.isHidden = !cut || guide
        cutButton.isHidden = !cut || guide
        cutButton.isEnabled = !tearing
        removeButton.isHidden = !cut && !guide
        leftDivider.isHidden = removeButton.isHidden
        hueButton.isHidden = guide
        tintButton.isHidden = guide
        copyButton.isEnabled = !copied && !tearing
        removeButton.isEnabled = !tearing
        guideButton.isEnabled = !tearing
        placeButton.isEnabled = !tearing
        hueButton.isEnabled = !tearing
        tintButton.isEnabled = !tearing
        copyButton.accessibilityLabel = copied ? "Copied" : "Copy"
        copyButton.configuration?.image = UIImage(systemName: copied ? "doc.on.doc.fill" : "doc.on.doc",
                                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 17,
                                                                                                 weight: .medium))
        removeButton.accessibilityLabel = guide ? "Delete Guide" : "Remove"
        removeButton.toolTip = removeButton.accessibilityLabel
        removeButton.configuration?.baseForegroundColor = .systemRed
        guideButton.accessibilityLabel = guide ? "Done" : "Create Guide"
        guideButton.toolTip = guideButton.accessibilityLabel
        placeButton.accessibilityLabel = guide ? "Release Guide" : "Place"
        placeButton.toolTip = placeButton.accessibilityLabel
        tearButton.accessibilityLabel = tearing ? "Finish Tearing" : "Tear"
        tearButton.toolTip = tearButton.accessibilityLabel
        if guide { chosenPanel = nil }
        if tearing != self.tearing {
            self.tearing = tearing
            if !tearing { endTear() }
            for g in gestures { g.isEnabled = !tearing }
            if tearing {
                // The renderer's values (kept while the app runs).
                sizeSlider.value = renderer?.tearSize ?? sizeSlider.value
                scaleSlider.value = log2(renderer?.tearScale ?? 1)
                showTearValues()
            }
        }
        showPanel()
        refresh()
    }

    /// A new piece floats: the tray comes out with nothing chosen.
    func reset() {
        chosenPanel = nil
        setTrayHidden(false, animated: false)
        showPanel()
    }

    // MARK: Tearing

    // Touches stop here: none reach the canvas view to draw or cut. While
    // tearing, one touch at a time (the Pencil or a finger) tears.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard tearing, tearTouch == nil, let t = touches.first(where: { t in
            !(t.view is UIControl) && t.view?.isDescendant(of: panel) != true &&
                t.view?.isDescendant(of: tray) != true
        }) else { return }
        tearTouch = t
        tear(t, event: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = tearTouch, touches.contains(t) else { return }
        tear(t, event: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = tearTouch, touches.contains(t) else { return }
        tear(t, event: event)
        endTear()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = tearTouch, touches.contains(t) else { return }
        endTear()
    }

    private func tear(_ t: UITouch, event: UIEvent?) {
        for touch in event?.coalescedTouches(for: t) ?? [t] {
            // The Pencil's force; a finger tears at a medium press.
            var force: Float = 0.5
            if touch.type == .pencil, touch.maximumPossibleForce > 0 {
                force = Float(touch.force / touch.maximumPossibleForce)
            }
            renderer?.tearMoved(toViewPoint: touch.preciseLocation(in: self), force: force,
                                time: touch.timestamp, scale: viewScale)
        }
    }

    private func endTear() {
        guard tearTouch != nil else { return }
        tearTouch = nil
        renderer?.tearEnded()
    }

    // MARK: The frame

    override func layoutSubviews() {
        super.layoutSubviews()
        if trayHidden { tray.transform = CGAffineTransform(translationX: 0, y: trayHeightBelowHandle) }
        refresh()
    }

    /// Redraws the frame where the piece now sits.
    func refresh() {
        corners = renderer?.pieceCorners(scale: viewScale) ?? []
        cropHandles = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard corners.count == 4 else {
            knob = nil
            outer = []
            outline = nil
            copies = []
            dots = []
            repeatHandles = []
            for l in [frameLayer, frameShade, gridLayer, handleLayer, repeatLayer, meshLayer, dotLayer, pinLayer] { l.path = nil }
            return
        }
        copies = renderer?.pieceCopies(scale: viewScale) ?? []
        outer = gridCorners()
        outline = copiesOutline()
        // The knob stands off the middle of the top edge, away from the centre.
        let mid = CGPoint(x: (corners[0].x + corners[1].x) / 2, y: (corners[0].y + corners[1].y) / 2)
        let c = center(of: corners)
        var n = CGPoint(x: mid.x - c.x, y: mid.y - c.y)
        let len = hypot(n.x, n.y)
        n = len > 0.01 ? CGPoint(x: n.x / len, y: n.y / len) : CGPoint(x: 0, y: -1)
        let k = CGPoint(x: mid.x + n.x * Self.knobDistance, y: mid.y + n.y * Self.knobDistance)
        knob = k
        let frame = CGMutablePath()
        frame.addLines(between: corners)
        frame.closeSubpath()
        frame.move(to: mid)
        frame.addLine(to: k)
        frameLayer.path = frame
        frameShade.path = frame
        // The copies' outer edge, dashed.
        gridLayer.path = copies.count > 1 ? outline : nil
        // While tearing, the frame alone, dashed, and no handles.
        if tearing {
            let torn = CGMutablePath()
            torn.addLines(between: corners)
            torn.closeSubpath()
            frameLayer.path = torn
            frameShade.path = torn
            frameLayer.lineDashPattern = [6, 4]
            handleLayer.path = nil
            repeatLayer.path = nil
            meshLayer.path = nil
            dotLayer.path = nil
            pinLayer.path = nil
            repeatHandles = []
            dots = []
            return
        }
        frameLayer.lineDashPattern = nil
        let handles = CGMutablePath()
        for p in corners { handles.addEllipse(in: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)) }
        handles.addEllipse(in: CGRect(x: k.x - 7, y: k.y - 7, width: 14, height: 14))
        // The crop handles: a short bar at the middle of each side, along
        // it. With copies too: each copy is cropped the same, and the grid
        // closes up to the part kept.
        if !editingGuide {
            for i in 0..<4 {
                let a = corners[i], b = corners[(i + 1) % 4]
                let m = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                cropHandles.append(m)
                var t = CGAffineTransform(translationX: m.x, y: m.y).rotated(by: atan2(b.y - a.y, b.x - a.x))
                handles.addPath(CGPath(roundedRect: CGRect(x: -11, y: -3.5, width: 22, height: 7),
                                       cornerWidth: 3.5, cornerHeight: 3.5, transform: &t))
            }
        }
        handleLayer.path = handles
        // The repeat handles: off the copies' outer corners, away from the
        // middle (the guide being moved has none, nor copies).
        guard !editingGuide else {
            repeatHandles = []
            repeatLayer.path = nil
            meshLayer.path = nil
            dotLayer.path = nil
            pinLayer.path = nil
            dots = []
            return
        }
        let oc = center(of: outer)
        repeatHandles = outer.map { p in
            var d = CGPoint(x: p.x - oc.x, y: p.y - oc.y)
            let l = hypot(d.x, d.y)
            d = l > 0.01 ? CGPoint(x: d.x / l, y: d.y / l) : CGPoint(x: 0, y: -1)
            return CGPoint(x: p.x + d.x * Self.repeatDistance, y: p.y + d.y * Self.repeatDistance)
        }
        // Each drawn as a small square holding a 2 x 2 grid.
        let r = CGMutablePath()
        for p in repeatHandles {
            let box = CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)
            r.addRoundedRect(in: box, cornerWidth: 3, cornerHeight: 3)
            r.move(to: CGPoint(x: box.midX, y: box.minY + 3))
            r.addLine(to: CGPoint(x: box.midX, y: box.maxY - 3))
            r.move(to: CGPoint(x: box.minX + 3, y: box.midY))
            r.addLine(to: CGPoint(x: box.maxX - 3, y: box.midY))
        }
        repeatLayer.path = r
        drawDots()
    }

    /// Thin lines joining each copy's middle to its neighbours across and
    /// down (the grid as it is shaped); the blue dot of the copy hovered
    /// over or being dragged (the dots are there to grab all the same);
    /// and a red ring round each copy dragged in Distort, with an X while
    /// it is hovered over. The piece's own middle has no dot: dragging
    /// inside it moves everything.
    private func drawDots() {
        guard copies.count > 1, let g = renderer?.pieceStyle?.grid else {
            dots = []
            meshLayer.path = nil
            dotLayer.path = nil
            pinLayer.path = nil
            return
        }
        var at: [Int: CGPoint] = [:]
        let cols = g.columns.count
        func key(_ i: Int, _ j: Int) -> Int { (j - g.rows.lowerBound) * cols + (i - g.columns.lowerBound) }
        for k in copies { at[key(k.column, k.row)] = k.centre }
        let mesh = CGMutablePath()
        for k in copies {
            if g.columns.contains(k.column + 1), let e = at[key(k.column + 1, k.row)] {
                mesh.move(to: k.centre)
                mesh.addLine(to: e)
            }
            if g.rows.contains(k.row + 1), let e = at[key(k.column, k.row + 1)] {
                mesh.move(to: k.centre)
                mesh.addLine(to: e)
            }
        }
        meshLayer.path = mesh
        dots = copies.filter { $0.column != 0 || $0.row != 0 }.map { ($0.column, $0.row, $0.centre) }
        let pinned = Set(g.livePins.map { key($0.column, $0.row) })
        // The copy being dragged, and the one hovered over: its dot if
        // the hover is near one, else the copy it is over.
        var dragging: Int?
        if case .copy(let i, let j)? = grab { dragging = key(i, j) }
        var hoverDot: Int?, hoverCopy: Int?
        if let h = hoverPoint {
            if let d = dot(near: h) { hoverDot = key(d.column, d.row) }
            hoverCopy = hoverDot ?? copies.first(where: { k in
                (k.column != 0 || k.row != 0) && k.corners.count == 4 && Self.quad(k.corners).contains(h)
            }).map { key($0.column, $0.row) }
        }
        let d = CGMutablePath(), rings = CGMutablePath()
        let r = Self.dotRadius
        for dot in dots {
            let k = key(dot.column, dot.row)
            let ring = CGRect(x: dot.at.x - r - 3, y: dot.at.y - r - 3, width: 2 * r + 6, height: 2 * r + 6)
            if pinned.contains(k) {
                rings.addEllipse(in: ring)
                if k == hoverDot, k != dragging {
                    // An X: a tap lets this copy go back.
                    let x = r * 0.75
                    rings.move(to: CGPoint(x: dot.at.x - x, y: dot.at.y - x))
                    rings.addLine(to: CGPoint(x: dot.at.x + x, y: dot.at.y + x))
                    rings.move(to: CGPoint(x: dot.at.x + x, y: dot.at.y - x))
                    rings.addLine(to: CGPoint(x: dot.at.x - x, y: dot.at.y + x))
                    continue
                }
            }
            if k == hoverCopy || k == dragging {
                d.addEllipse(in: CGRect(x: dot.at.x - r, y: dot.at.y - r, width: 2 * r, height: 2 * r))
            }
        }
        dotLayer.path = d
        pinLayer.path = rings
    }

    private static func quad(_ pts: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: pts)
        path.closeSubpath()
        return path
    }

    /// The copy's dot nearest `p`, if it is within reach.
    private func dot(near p: CGPoint) -> (column: Int, row: Int, at: CGPoint)? {
        guard let d = dots.min(by: { hypot(p.x - $0.at.x, p.y - $0.at.y) < hypot(p.x - $1.at.x, p.y - $1.at.y) }),
              hypot(p.x - d.at.x, p.y - d.at.y) <= Self.dotReach else { return nil }
        return d
    }

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        switch g.state {
        case .began, .changed: hoverPoint = g.location(in: self)
        default: hoverPoint = nil
        }
        refresh()
    }

    /// A copy dragged in Distort, let go: it goes back where the grid
    /// puts it (a step Undo takes back).
    private func unpin(column i: Int, row j: Int) -> Bool {
        guard let r = renderer, var style = r.pieceStyle, var g = style.grid, g.mode == .distort,
              let k = g.pins.firstIndex(where: { $0.column == i && $0.row == j }) else { return false }
        r.notePieceEdit()
        g.pins.remove(at: k)
        style.grid = g
        r.setPieceStyle(style)
        refresh()
        return true
    }

    /// The piece's axes on screen: a step across and down its width and height.
    private var axes: (x: CGPoint, y: CGPoint)? {
        guard corners.count == 4 else { return nil }
        return (CGPoint(x: corners[1].x - corners[0].x, y: corners[1].y - corners[0].y),
                CGPoint(x: corners[3].x - corners[0].x, y: corners[3].y - corners[0].y))
    }

    private func copy(_ i: Int, _ j: Int) -> Renderer.PieceCopyOnScreen? {
        copies.first { $0.column == i && $0.row == j }
    }

    /// The grid of copies' outer corners on screen: the corner copies'
    /// own outer corners (the piece's corners with no copies).
    private func gridCorners() -> [CGPoint] {
        guard copies.count > 1, let g = renderer?.pieceStyle?.grid,
              let tl = copy(g.columns.lowerBound, g.rows.lowerBound), let tr = copy(g.columns.upperBound, g.rows.lowerBound),
              let br = copy(g.columns.upperBound, g.rows.upperBound), let bl = copy(g.columns.lowerBound, g.rows.upperBound)
        else { return corners }
        return [tl.corners[0], tr.corners[1], br.corners[2], bl.corners[3]]
    }

    /// The outline round the copies: along the outer edges of the copies
    /// on the grid's edge, clockwise from the top left.
    private func copiesOutline() -> CGPath? {
        let path = CGMutablePath()
        guard copies.count > 1, let g = renderer?.pieceStyle?.grid else {
            guard corners.count == 4 else { return nil }
            path.addLines(between: corners)
            path.closeSubpath()
            return path
        }
        var pts: [CGPoint] = []
        for i in g.columns { if let k = copy(i, g.rows.lowerBound) { pts += [k.corners[0], k.corners[1]] } }
        for j in g.rows { if let k = copy(g.columns.upperBound, j) { pts += [k.corners[1], k.corners[2]] } }
        for i in g.columns.reversed() { if let k = copy(i, g.rows.upperBound) { pts += [k.corners[2], k.corners[3]] } }
        for j in g.rows.reversed() { if let k = copy(g.columns.lowerBound, j) { pts += [k.corners[3], k.corners[0]] } }
        guard pts.count >= 3 else { return nil }
        path.addLines(between: pts)
        path.closeSubpath()
        return path
    }

    private func center(of pts: [CGPoint]) -> CGPoint {
        CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
    }

    /// Inside the piece, one of its copies, or the outline round them.
    private func isInside(_ p: CGPoint) -> Bool {
        if outline?.contains(p) == true { return true }
        for k in copies where k.corners.count == 4 {
            let path = CGMutablePath()
            path.addLines(between: k.corners)
            path.closeSubpath()
            if path.contains(p) { return true }
        }
        return false
    }

    private func grabKind(at p: CGPoint) -> Grab? {
        if let k = knob, hypot(p.x - k.x, p.y - k.y) <= Self.grabRadius { return .turn }
        if corners.contains(where: { hypot(p.x - $0.x, p.y - $0.y) <= Self.grabRadius }) { return .scale }
        if let i = cropHandles.indices.min(by: { a, b in
            hypot(p.x - cropHandles[a].x, p.y - cropHandles[a].y) <
                hypot(p.x - cropHandles[b].x, p.y - cropHandles[b].y)
        }), hypot(p.x - cropHandles[i].x, p.y - cropHandles[i].y) <= 22 {
            return .crop(side: i)
        }
        if let i = repeatHandles.indices.min(by: { a, b in
            hypot(p.x - repeatHandles[a].x, p.y - repeatHandles[a].y) <
                hypot(p.x - repeatHandles[b].x, p.y - repeatHandles[b].y)
        }), hypot(p.x - repeatHandles[i].x, p.y - repeatHandles[i].y) <= 24 {
            return .repeats(corner: i)
        }
        if let d = dot(near: p) { return .copy(column: d.column, row: d.row) }
        return isInside(p) ? .move : nil
    }

    private func canvasPoint(_ p: CGPoint) -> SIMD2<Float> {
        renderer?.canvasPoint(fromViewPoint: p, scale: viewScale) ?? SIMD2<Float>(0, 0)
    }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        guard let r = renderer else { return }
        let p = g.location(in: self)
        switch g.state {
        case .began:
            // Where the touch went down, not where the drag was recognised.
            let t = g.translation(in: self)
            grabStart = CGPoint(x: p.x - t.x, y: p.y - t.y)
            grab = grabKind(at: grabStart)
            startPose = r.piecePose
            startGrid = r.pieceStyle?.grid
            if case .copy(let i, let j)? = grab { startOffset = r.pieceCopyOffset(column: i, row: j) }
            startCrop = r.pieceCrop
            if grab != nil { r.notePieceEdit() }
        case .changed:
            guard let kind = grab, let start = startPose else { return }
            var pose = start
            let c = r.viewPoint(fromCanvasPoint: start.center, scale: viewScale)
            switch kind {
            case .move:
                pose.center = start.center + canvasPoint(p) - canvasPoint(grabStart)
            case .scale:
                let d0 = max(hypot(grabStart.x - c.x, grabStart.y - c.y), 1)
                pose.scale = start.scale * Float(hypot(p.x - c.x, p.y - c.y) / d0)
            case .turn:
                let a0 = atan2(grabStart.y - c.y, grabStart.x - c.x), a1 = atan2(p.y - c.y, p.x - c.x)
                pose.rotation = start.rotation + Float(a1 - a0)
            case .repeats(let corner):
                dragRepeats(corner: corner, by: CGPoint(x: p.x - grabStart.x, y: p.y - grabStart.y))
                return
            case .copy(let i, let j):
                dragCopy(column: i, row: j, by: CGPoint(x: p.x - grabStart.x, y: p.y - grabStart.y))
                return
            case .crop(let side):
                dragCrop(side: side, by: CGPoint(x: p.x - grabStart.x, y: p.y - grabStart.y))
                return
            }
            r.setPiecePose(pose)
            refresh()
        default:
            let wasCopy: Bool
            if case .copy? = grab { wasCopy = true } else { wasCopy = false }
            grab = nil
            startPose = nil
            startGrid = nil
            if wasCopy { refresh() }
        }
    }

    /// A copy's dot dragged by `d` (view points). Transform: the grid's
    /// spacing across and down grows or shrinks so that copy follows the
    /// touch as near as it can, the grid staying as it leans. Skew: the whole grid
    /// leans and spreads so that copy follows the touch, the piece staying
    /// put. Distort: the copy follows the touch and stays where it is
    /// left, and the grid bends smoothly between it, the other dragged
    /// copies, the piece and the corner copies.
    private func dragCopy(column i: Int, row j: Int, by d: CGPoint) {
        guard let r = renderer, var style = r.pieceStyle, var g = startGrid,
              let share = r.pieceShare(fromViewMove: d, at: grabStart, scale: viewScale, ofTile: true) else { return }
        switch g.mode {
        case .transform:
            g.stretch(column: i, row: j, by: share)
        case .skew:
            g.lean(column: i, row: j, by: share)
        case .distort:
            let offset = startOffset + share
            if let k = g.pins.firstIndex(where: { $0.column == i && $0.row == j }) {
                g.pins[k].offset = offset
            } else {
                g.pins.append(PieceGrid.Pin(column: i, row: j, offset: offset))
            }
        }
        style.grid = g
        r.setPieceStyle(style)
        refresh()
    }

    /// A side's crop handle dragged by `d` (view points): that side of the
    /// piece moves in or back out (never past its own edge), and only
    /// what lies inside is placed.
    private func dragCrop(side: Int, by d: CGPoint) {
        guard let r = renderer, var style = r.pieceStyle,
              let share = r.pieceShare(fromViewMove: d, at: grabStart, scale: viewScale) else { return }
        var k = startCrop
        switch side {
        case 0: k.y = startCrop.y + share.y
        case 1: k.z = startCrop.z + share.x
        case 2: k.w = startCrop.w + share.y
        default: k.x = startCrop.x + share.x
        }
        style.crop = k
        r.setPieceStyle(style)
        refresh()
    }

    /// A repeat handle dragged by `d` (view points): copies are added
    /// (or taken away) that way, one for each step of the grid the handle
    /// has gone, across and down (along the grid as it leans).
    private func dragRepeats(corner: Int, by d: CGPoint) {
        guard let r = renderer, var style = r.pieceStyle, let a = axes else { return }
        let start = startGrid ?? PieceGrid(columns: 0...0, rows: 0...0, gap: Self.usualGap)
        // The grid's steps on screen: across (one column) and down (one row).
        let st = start.steps(size: SIMD2<Float>(1, 1))
        let across = CGPoint(x: a.x.x * CGFloat(st.x.x) + a.y.x * CGFloat(st.x.y),
                             y: a.x.y * CGFloat(st.x.x) + a.y.y * CGFloat(st.x.y))
        let downStep = CGPoint(x: a.x.x * CGFloat(st.y.x) + a.y.x * CGFloat(st.y.y),
                               y: a.x.y * CGFloat(st.y.x) + a.y.y * CGFloat(st.y.y))
        let det = across.x * downStep.y - across.y * downStep.x
        guard abs(det) > 1 else { return }
        // The move in steps across and down.
        let along = (d.x * downStep.y - d.y * downStep.x) / det
        let down = (across.x * d.y - across.y * d.x) / det
        // Top left, top right, bottom right, bottom left: which way each grows.
        let right = corner == 1 || corner == 2, below = corner == 2 || corner == 3
        var grid = start
        let nx = Int(along.rounded()), ny = Int(down.rounded())
        if right {
            grid.columns = start.columns.lowerBound...max(start.columns.upperBound + nx, 0)
        } else {
            grid.columns = min(start.columns.lowerBound + nx, 0)...start.columns.upperBound
        }
        if below {
            grid.rows = start.rows.lowerBound...max(start.rows.upperBound + ny, 0)
        } else {
            grid.rows = min(start.rows.lowerBound + ny, 0)...start.rows.upperBound
        }
        guard grid.count <= PieceGrid.maxCopies else { return }
        // Copies taken away take their pins with them.
        grid.pins = grid.pins.filter { grid.columns.contains($0.column) && grid.rows.contains($0.row) }
        let next: PieceGrid? = grid.count > 1 ? grid : nil
        guard next != style.grid else { return }
        style.grid = next
        r.setPieceStyle(style)
        showPanel()
        refresh()
    }

    @objc private func twoFingers(_ g: UIGestureRecognizer) {
        guard let r = renderer else { return }
        let active: (UIGestureRecognizer) -> Bool = { $0.state == .began || $0.state == .changed }
        guard active(pinch) || active(twist) else {
            twoFingerStart = nil
            return
        }
        let centroid = g.location(in: self)
        if twoFingerStart == nil, let pose = r.piecePose {
            twoFingerStart = (pose, centroid)
            r.notePieceEdit()
            // Each gesture counts from here.
            pinch.scale = 1
            twist.rotation = 0
        }
        guard let start = twoFingerStart else { return }
        var pose = start.pose
        pose.scale = start.pose.scale * Float(pinch.scale)
        pose.rotation = start.pose.rotation + Float(twist.rotation)
        pose.center = start.pose.center + canvasPoint(centroid) - canvasPoint(start.centroid)
        r.setPiecePose(pose)
        refresh()
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        let kind = grabKind(at: p)
        // A tap on a copy dragged in Distort (its red ring) lets it go.
        if case .copy(let i, let j)? = kind { _ = unpin(column: i, row: j); return }
        if kind == nil { if editingGuide { onGuide?() } else { onPlace?() } }
    }

    @objc private func twoFingerTapped() {
        onUndo?()
    }

    @objc private func threeFingerTapped() {
        onRedo?()
    }

    /// After Undo: the frame, panel and sliders as the piece now stands.
    func pieceChanged() {
        showPanel()
        refresh()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === pinch && other === twist) || (g === twist && other === pinch)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // The tray and panel take their own touches.
        if let v = touch.view, v.isDescendant(of: tray) || v.isDescendant(of: panel) { return false }
        return !(touch.view is UIControl) && !(touch.view?.superview is UIControl)
    }
}

/// The guide's menu: a button at the guide's top right corner and, when it
/// is tapped, a panel with the guide's tint (none, or a hue), its opacity,
/// Edit Guide and Release Guide. Everywhere else, touches go through to the
/// canvas, which is drawn on as usual under the guide.
final class GuideOverlay: UIView {
    weak var renderer: Renderer?
    var onEdit: (() -> Void)?
    var onRelease: (() -> Void)?

    private let menuButton = UIButton(type: .system)
    private let panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let noTint = UIButton(type: .system)
    private let hues = HueStrip()
    private let opacity = UISlider()
    private let opacityValue = UILabel()
    private var corners: [CGPoint] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        var menu = UIButton.Configuration.filled()
        menu.image = UIImage(systemName: "line.3.horizontal")
        menu.cornerStyle = .capsule
        menuButton.configuration = menu
        menuButton.accessibilityLabel = "Guide"
        menuButton.frame = CGRect(x: 0, y: 0, width: 36, height: 36)
        menuButton.addAction(UIAction { [weak self] _ in self?.togglePanel() }, for: .touchUpInside)
        addSubview(menuButton)
        buildPanel()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private func buildPanel() {
        panel.layer.cornerRadius = 14
        panel.clipsToBounds = true
        panel.isHidden = true

        var none = UIButton.Configuration.gray()
        none.title = "None"
        none.cornerStyle = .capsule
        noTint.configuration = none
        noTint.addAction(UIAction { [weak self] _ in self?.setTint(nil) }, for: .touchUpInside)
        hues.accessibilityLabel = "Tint"
        hues.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.setTint(self.hues.hue)
        }, for: .valueChanged)
        let tintLabel = Self.label("Tint")
        let tintRow = UIStackView(arrangedSubviews: [tintLabel, noTint, hues])
        tintRow.spacing = 10
        tintRow.alignment = .center
        hues.heightAnchor.constraint(equalToConstant: 28).isActive = true

        opacity.minimumValue = 0.05
        opacity.maximumValue = 1
        opacity.accessibilityLabel = "Guide opacity"
        opacity.addAction(UIAction { [weak self] _ in self?.opacitySlid() }, for: .valueChanged)
        opacityValue.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        opacityValue.textAlignment = .right
        opacityValue.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let opacityRow = UIStackView(arrangedSubviews: [Self.label("Opacity"), opacity, opacityValue])
        opacityRow.spacing = 10
        opacityRow.alignment = .center

        var edit = UIButton.Configuration.gray()
        edit.title = "Edit Guide"
        edit.cornerStyle = .capsule
        let editButton = UIButton(configuration: edit)
        editButton.addAction(UIAction { [weak self] _ in self?.closePanel(); self?.onEdit?() }, for: .touchUpInside)
        var release = UIButton.Configuration.filled()
        release.title = "Release Guide"
        release.cornerStyle = .capsule
        let releaseButton = UIButton(configuration: release)
        releaseButton.addAction(UIAction { [weak self] _ in self?.closePanel(); self?.onRelease?() },
                                for: .touchUpInside)
        let buttons = UIStackView(arrangedSubviews: [editButton, releaseButton])
        buttons.spacing = 12
        buttons.distribution = .fillEqually

        let column = UIStackView(arrangedSubviews: [tintRow, opacityRow, buttons])
        column.axis = .vertical
        column.spacing = 12
        column.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 14),
            column.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor, constant: -14),
            column.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 12),
            column.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -12),
        ])
        addSubview(panel)
    }

    private static func label(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .preferredFont(forTextStyle: .subheadline)
        l.widthAnchor.constraint(equalToConstant: 60).isActive = true
        return l
    }

    private func setTint(_ hue: CGFloat?) {
        if let h = hue {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            UIColor(hue: h, saturation: 1, brightness: 1, alpha: 1).getRed(&r, green: &g, blue: &b, alpha: nil)
            renderer?.guideTint = SIMD3<Float>(Float(r), Float(g), Float(b))
        } else {
            renderer?.guideTint = nil
        }
        showValues()
    }

    private func opacitySlid() {
        renderer?.guideOpacity = opacity.value
        showValues()
    }

    private func showValues() {
        let tinted = renderer?.guideTint != nil
        hues.showsThumb = tinted
        noTint.configuration?.baseForegroundColor = tinted ? nil : .white
        noTint.configuration?.baseBackgroundColor = tinted ? nil : .tintColor
        opacityValue.text = "\(Int((opacity.value * 100).rounded()))%"
    }

    private func togglePanel() {
        if panel.isHidden {
            opacity.value = renderer?.guideOpacity ?? opacity.value
            if let t = renderer?.guideTint {
                var h: CGFloat = 0
                UIColor(red: CGFloat(t.x), green: CGFloat(t.y), blue: CGFloat(t.z), alpha: 1)
                    .getHue(&h, saturation: nil, brightness: nil, alpha: nil)
                hues.hue = h
            }
            showValues()
            panel.isHidden = false
            layoutPanel()
        } else {
            closePanel()
        }
    }

    func closePanel() {
        panel.isHidden = true
    }

    // Only the button and the open panel take touches; a touch anywhere
    // else closes the panel and goes on to the canvas.
    override func point(inside p: CGPoint, with event: UIEvent?) -> Bool {
        guard !isHidden else { return false }
        if !menuButton.isHidden, menuButton.frame.insetBy(dx: -6, dy: -6).contains(p) { return true }
        if !panel.isHidden {
            if panel.frame.contains(p) { return true }
            DispatchQueue.main.async { [weak self] in self?.closePanel() }
        }
        return false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        refresh()
    }

    /// Moves the button (and the panel with it) to where the guide now sits
    /// on screen; hides them when there is no guide.
    func refresh() {
        corners = renderer?.guideCorners(scale: (superview ?? self).contentScaleFactor) ?? []
        guard corners.count == 4 else {
            menuButton.isHidden = true
            closePanel()
            return
        }
        menuButton.isHidden = false
        // Off the top right corner, away from the centre, kept on screen.
        let c = CGPoint(x: corners.map(\.x).reduce(0, +) / 4, y: corners.map(\.y).reduce(0, +) / 4)
        let k = corners[1]
        var n = CGPoint(x: k.x - c.x, y: k.y - c.y)
        let len = hypot(n.x, n.y)
        n = len > 0.01 ? CGPoint(x: n.x / len, y: n.y / len) : CGPoint(x: 0.7, y: -0.7)
        let half = menuButton.bounds.width / 2
        let area = bounds.inset(by: safeAreaInsets).insetBy(dx: half + 8, dy: half + 8)
        var at = CGPoint(x: k.x + n.x * 26, y: k.y + n.y * 26)
        if area.width > 0, area.height > 0 {
            at.x = min(max(at.x, area.minX), area.maxX)
            at.y = min(max(at.y, area.minY), area.maxY)
        }
        menuButton.center = at
        if !panel.isHidden { layoutPanel() }
    }

    /// The panel hangs below the button (above it near the bottom), inside
    /// the screen.
    private func layoutPanel() {
        let size = panel.systemLayoutSizeFitting(CGSize(width: 340, height: UIView.layoutFittingCompressedSize.height),
                                                 withHorizontalFittingPriority: .required,
                                                 verticalFittingPriority: .fittingSizeLevel)
        let area = bounds.inset(by: safeAreaInsets).insetBy(dx: 12, dy: 12)
        let b = menuButton.frame
        var origin = CGPoint(x: b.maxX - size.width, y: b.maxY + 8)
        if origin.y + size.height > area.maxY { origin.y = b.minY - 8 - size.height }
        origin.x = min(max(origin.x, area.minX), max(area.minX, area.maxX - size.width))
        origin.y = min(max(origin.y, area.minY), max(area.minY, area.maxY - size.height))
        panel.frame = CGRect(origin: origin, size: size)
    }
}

/// A strip of every hue, left to right; dragging along it picks one.
final class HueStrip: UIControl {
    var hue: CGFloat = 0 { didSet { setNeedsLayout() } }
    var showsThumb = false { didSet { thumb.isHidden = !showsThumb } }
    private let strip = CAGradientLayer()
    private let thumb = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        strip.startPoint = CGPoint(x: 0, y: 0.5)
        strip.endPoint = CGPoint(x: 1, y: 0.5)
        strip.colors = (0...6).map { UIColor(hue: CGFloat($0) / 6, saturation: 1, brightness: 1, alpha: 1).cgColor }
        strip.cornerRadius = 6
        layer.addSublayer(strip)
        thumb.borderColor = UIColor.white.cgColor
        thumb.borderWidth = 3
        thumb.shadowOpacity = 0.4
        thumb.shadowRadius = 2
        thumb.shadowOffset = .zero
        thumb.isHidden = true
        layer.addSublayer(thumb)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.frame = bounds.insetBy(dx: 0, dy: 4)
        let d = bounds.height
        thumb.frame = CGRect(x: hue * bounds.width - d / 2, y: 0, width: d, height: d)
        thumb.cornerRadius = d / 2
        thumb.backgroundColor = UIColor(hue: hue, saturation: 1, brightness: 1, alpha: 1).cgColor
        CATransaction.commit()
    }

    private func pick(_ t: UITouch) {
        hue = min(max(t.location(in: self).x / max(bounds.width, 1), 0), 0.999)
        showsThumb = true
        setNeedsLayout()
        sendActions(for: .valueChanged)
    }

    override func beginTracking(_ t: UITouch, with event: UIEvent?) -> Bool {
        pick(t)
        return true
    }

    override func continueTracking(_ t: UITouch, with event: UIEvent?) -> Bool {
        pick(t)
        return true
    }
}

/// The guides' kinds: the sidebar's Ruler shows one of them at a time,
/// picked by the Type menu in the tray under it.
enum GuideKind: String, CaseIterable {
    case ruler, circle, square, curve

    var name: String {
        switch self {
        case .ruler: return "Ruler"
        case .circle: return "Circle"
        case .square: return "Square"
        case .curve: return "Curve"
        }
    }

    var symbol: String {
        switch self {
        case .ruler: return "ruler"
        case .circle: return "circle"
        case .square: return "square"
        case .curve: return "point.topleft.down.to.point.bottomright.curvepath"
        }
    }
}

/// Where a guide sits: its middle and turn (view points, radians), its
/// size (a circle's radius, half a square's side) and a curve's four
/// points (start, its control point, the end's control point, end).
struct GuidePose {
    var center: CGPoint
    var angle: CGFloat
    var size: CGFloat
    var points: [CGPoint]
}

/// The guides, drawn over the canvas in screen space in the same pale blue:
///
/// - The ruler: a long strip marked in real inches (sixteenths) out both
///   ways from 0, which starts at the middle of the screen. One finger
///   along it slides the markings; a double tap on it brings 0 back to the
///   middle of the screen. Pencil strokes that start near either edge (or
///   on the ruler) run along that edge.
/// - A circle or a square: a stencil, a hole in a blue frame. A stroke that
///   starts on the frame runs around the hole's edge; one that starts in
///   the hole stays inside it, as if masked. One finger on the frame moves
///   it; its round handle resizes it.
/// - A curve: a Bézier line with its two ends and two control points, each
///   dragged with one finger (one finger elsewhere on the curve moves it).
///   Strokes that start on or near it run along it.
///
/// While one shows, two fingers move and turn it anywhere on the screen (in
/// place of pan and turn; the ruler and square hold at each 45°) and pinch
/// to resize a circle, square or curve. Letting go keeps it exactly where
/// the two fingers left it. It takes no touches itself: its gestures sit on
/// the canvas view (`install`).
final class RulerOverlay: UIView {
    /// The guide is shown or hidden (the sidebar's Ruler).
    var onShownChanged: ((Bool) -> Void)?
    private(set) var isShown = false
    /// Which guide shows; each keeps where it was left.
    var kind: GuideKind = RulerOverlay.savedKind {
        didSet {
            guard kind != oldValue else { return }
            UserDefaults.standard.set(kind.rawValue, forKey: Self.kindKey)
            kindChanged()
        }
    }
    /// How far the brush's mark reaches from its middle, in view points: a
    /// stroke drawn in a circle or square keeps this far inside its edge.
    var brushReach: () -> CGFloat = { 0 }
    /// Across the ruler, in points (about three quarters of an inch).
    static let thickness: CGFloat = 96
    /// A stroke starting this far outside an edge still runs along it.
    static let snapReach: CGFloat = 28
    /// Across a circle's or square's frame (the blue round the hole).
    static let frameWidth: CGFloat = 64
    /// Across a curve's pale band.
    static let curveBand: CGFloat = 28
    /// A handle is grabbed this far from its middle.
    static let grabRadius: CGFloat = 30
    private static let kindKey = "GuideKind"
    private static var savedKind: GuideKind {
        GuideKind(rawValue: UserDefaults.standard.string(forKey: kindKey) ?? "") ?? .ruler
    }

    private let band = RulerBand()
    private let shapeView = GuideShapeView()
    private let curveView = GuideCurveView()
    private let angleLabel = UILabel()
    /// Each kind's place, once it has been laid out.
    private var poses: [GuideKind: GuidePose] = [:]
    private var gestures: [UIGestureRecognizer] = []
    private let move = UIPanGestureRecognizer()
    private let twist = UIRotationGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private let slide = UIPanGestureRecognizer()
    private let recentre = UITapGestureRecognizer()
    private let handle = UIPanGestureRecognizer()
    private var twoFingerStart: (pose: GuidePose, centroid: CGPoint)?
    /// The two-finger gestures that have begun since the fingers came down,
    /// and whether one of them has since let go (a finger lifted).
    private var begun: Set<ObjectIdentifier> = []
    private var frozen = false
    /// A handle being dragged: which (-1 for the whole guide), the touch's
    /// start and the guide as it was.
    private var handleGrab: (index: Int, start: CGPoint, pose: GuidePose)?
    private var slideStart: CGFloat = 0
    private lazy var gate = RulerGestureGate(ruler: self)
    /// Off while a piece floats in its frame (its overlay takes touches).
    var gesturesAllowed = true { didSet { updateGestures() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isHidden = true
        band.pointsPerInch = Self.pointsPerInch
        shapeView.pointsPerInch = Self.pointsPerInch
        addSubview(band)
        addSubview(shapeView)
        curveView.frame = bounds
        curveView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(curveView)
        angleLabel.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        angleLabel.textColor = RulerBand.ink
        angleLabel.backgroundColor = UIColor(white: 1, alpha: 0.85)
        angleLabel.textAlignment = .center
        angleLabel.layer.cornerRadius = 8
        angleLabel.clipsToBounds = true
        angleLabel.isHidden = true
        addSubview(angleLabel)
        showKind()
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
        pinch.addTarget(self, action: #selector(twoFingers(_:)))
        slide.maximumNumberOfTouches = 1
        slide.addTarget(self, action: #selector(slid(_:)))
        recentre.numberOfTapsRequired = 2
        recentre.addTarget(self, action: #selector(recentred))
        handle.maximumNumberOfTouches = 1
        handle.addTarget(self, action: #selector(handleDragged(_:)))
        gestures = [move, twist, pinch, slide, recentre, handle]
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

    private func updateGestures() {
        for g in gestures { g.isEnabled = isShown && gesturesAllowed }
    }

    private func kindChanged() {
        twoFingerStart = nil
        handleGrab = nil
        angleLabel.isHidden = true
        showKind()
        layoutGuide()
    }

    private func showKind() {
        band.isHidden = kind != .ruler
        shapeView.isHidden = kind != .circle && kind != .square
        curveView.isHidden = kind != .curve
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutGuide()
    }

    // MARK: Place

    /// The shown kind's place (its first place: the middle of the screen).
    private var pose: GuidePose {
        get { poses[kind] ?? defaultPose(kind) }
        set { poses[kind] = newValue }
    }

    private func defaultPose(_ k: GuideKind) -> GuidePose {
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let inch = Self.pointsPerInch
        switch k {
        case .ruler:
            return GuidePose(center: c, angle: 0, size: 0, points: [])
        case .circle, .square:
            return GuidePose(center: c, angle: 0, size: 1.25 * inch, points: [])
        case .curve:
            let w = 1.6 * inch, h = 0.9 * inch
            return GuidePose(center: c, angle: 0, size: 0, points: [
                CGPoint(x: c.x - w, y: c.y + h * 0.4), CGPoint(x: c.x - w * 0.4, y: c.y - h * 1.4),
                CGPoint(x: c.x + w * 0.4, y: c.y + h * 1.4), CGPoint(x: c.x + w, y: c.y - h * 0.4),
            ])
        }
    }

    private var rulerAxis: CGPoint { CGPoint(x: cos(pose.angle), y: sin(pose.angle)) }
    private var rulerNormal: CGPoint { CGPoint(x: -sin(pose.angle), y: cos(pose.angle)) }

    private func layoutGuide() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        var g = pose
        g.center = clamped(g.center)
        g.size = clampedSize(g.size)
        pose = g
        switch kind {
        case .ruler:
            // Long enough to cross the screen from anywhere on it, at any angle.
            let length = ceil(2 * hypot(bounds.width, bounds.height))
            let size = CGSize(width: length, height: Self.thickness)
            if band.bounds.size != size {
                band.transform = .identity
                band.bounds = CGRect(origin: .zero, size: size)
                band.setNeedsDisplay()
            }
            band.center = g.center
            band.transform = CGAffineTransform(rotationAngle: g.angle)
        case .circle, .square:
            shapeView.round = kind == .circle
            shapeView.size = g.size
            let side = 2 * (g.size + Self.frameWidth) + 24
            if shapeView.bounds.size.width != side {
                shapeView.transform = .identity
                shapeView.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            }
            shapeView.center = g.center
            shapeView.transform = CGAffineTransform(rotationAngle: g.angle)
        case .curve:
            curveView.points = g.points
        }
        angleLabel.sizeToFit()
        angleLabel.bounds.size = CGSize(width: angleLabel.bounds.width + 16, height: angleLabel.bounds.height + 8)
        angleLabel.center = kind == .curve ? Self.bezier(g.points, 0.5) : g.center
    }

    /// The middle stays on screen.
    private func clamped(_ p: CGPoint) -> CGPoint {
        let r = bounds.insetBy(dx: 20, dy: 20)
        guard r.width > 0, r.height > 0 else { return p }
        return CGPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
    }

    /// A circle or square from a finger's width across to most of the screen.
    private func clampedSize(_ s: CGFloat) -> CGFloat {
        guard kind == .circle || kind == .square else { return s }
        return min(max(s, 16), max(bounds.width, bounds.height))
    }

    /// A point in the guide's own unturned frame, about its middle.
    private func local(_ p: CGPoint, _ g: GuidePose) -> CGPoint {
        let d = CGPoint(x: p.x - g.center.x, y: p.y - g.center.y)
        let c = cos(g.angle), s = sin(g.angle)
        return CGPoint(x: d.x * c + d.y * s, y: -d.x * s + d.y * c)
    }

    private func world(_ l: CGPoint, _ g: GuidePose) -> CGPoint {
        let c = cos(g.angle), s = sin(g.angle)
        return CGPoint(x: g.center.x + l.x * c - l.y * s, y: g.center.y + l.x * s + l.y * c)
    }

    /// Across the ruler from its middle line (view points; + toward its normal).
    private func across(_ p: CGPoint) -> CGFloat {
        let c = pose.center, n = rulerNormal
        return (p.x - c.x) * n.x + (p.y - c.y) * n.y
    }

    func isOnRuler(_ p: CGPoint, slop: CGFloat = 8) -> Bool {
        isShown && kind == .ruler && abs(across(p)) <= Self.thickness / 2 + slop
    }

    // MARK: Strokes

    /// For a stroke starting at `p`: where each of its points goes (along
    /// an edge, kept inside a circle or square, along the curve), or nil
    /// when it starts away from the guide.
    func snap(startingAt p: CGPoint) -> ((CGPoint) -> CGPoint)? {
        guard isShown, bounds.width > 0 else { return nil }
        let g = pose
        switch kind {
        case .ruler: return rulerSnap(p, g)
        case .circle: return circleSnap(p, g)
        case .square: return squareSnap(p, g)
        case .curve: return curveSnap(p, g)
        }
    }

    private func rulerSnap(_ p: CGPoint, _ g: GuidePose) -> ((CGPoint) -> CGPoint)? {
        let y = across(p)
        guard abs(y) <= Self.thickness / 2 + Self.snapReach else { return nil }
        let e = y >= 0 ? Self.thickness / 2 : -Self.thickness / 2
        let u = rulerAxis, n = rulerNormal, c = g.center
        let o = CGPoint(x: c.x + n.x * e, y: c.y + n.y * e)
        return { q in
            let t = (q.x - o.x) * u.x + (q.y - o.y) * u.y
            return CGPoint(x: o.x + u.x * t, y: o.y + u.y * t)
        }
    }

    /// How far inside its edge a stroke drawn in a circle or square keeps.
    private func inset(_ size: CGFloat) -> CGFloat {
        max(size - min(max(brushReach(), 0), size * 0.9), 1)
    }

    private func circleSnap(_ p: CGPoint, _ g: GuidePose) -> ((CGPoint) -> CGPoint)? {
        let c = g.center, r = g.size
        let d = hypot(p.x - c.x, p.y - c.y)
        if d < r {
            // In the hole: kept inside it.
            let inner = inset(r)
            return { q in
                let v = CGPoint(x: q.x - c.x, y: q.y - c.y), l = hypot(v.x, v.y)
                guard l > inner else { return q }
                return CGPoint(x: c.x + v.x * inner / l, y: c.y + v.y * inner / l)
            }
        }
        guard d <= r + Self.frameWidth + Self.snapReach else { return nil }
        // On the frame: around the edge.
        var last = CGPoint(x: (p.x - c.x) / max(d, 0.001), y: (p.y - c.y) / max(d, 0.001))
        return { q in
            let v = CGPoint(x: q.x - c.x, y: q.y - c.y), l = hypot(v.x, v.y)
            if l > 0.001 { last = CGPoint(x: v.x / l, y: v.y / l) }
            return CGPoint(x: c.x + last.x * r, y: c.y + last.y * r)
        }
    }

    private func squareSnap(_ p: CGPoint, _ g: GuidePose) -> ((CGPoint) -> CGPoint)? {
        let h = g.size
        let lp = local(p, g)
        let m = max(abs(lp.x), abs(lp.y))
        if m < h {
            let e = inset(h)
            return { [weak self] q in
                guard let self = self else { return q }
                let l = self.local(q, g)
                return self.world(CGPoint(x: min(max(l.x, -e), e), y: min(max(l.y, -e), e)), g)
            }
        }
        guard m <= h + Self.frameWidth + Self.snapReach else { return nil }
        return { [weak self] q in
            guard let self = self else { return q }
            var l = self.local(q, g)
            if max(abs(l.x), abs(l.y)) < h {
                // Inside: out to the nearer side.
                if abs(l.x) >= abs(l.y) { l.x = l.x >= 0 ? h : -h } else { l.y = l.y >= 0 ? h : -h }
            } else {
                l = CGPoint(x: min(max(l.x, -h), h), y: min(max(l.y, -h), h))
            }
            return self.world(l, g)
        }
    }

    private func curveSnap(_ p: CGPoint, _ g: GuidePose) -> ((CGPoint) -> CGPoint)? {
        let pts = Self.samples(g.points)
        guard pts.count > 1 else { return nil }
        let first = Self.nearest(on: pts, to: p, in: 0..<(pts.count - 1))
        guard first.distance <= Self.curveBand / 2 + Self.snapReach else { return nil }
        // Along the curve from where the stroke is, so a curve that passes
        // near itself doesn't make the stroke jump across.
        var at = first.index
        return { q in
            let lo = max(0, at - 24), hi = min(pts.count - 1, at + 25)
            let n = Self.nearest(on: pts, to: q, in: lo..<hi)
            at = n.index
            return n.point
        }
    }

    /// The cubic Bézier through `p` (start, two controls, end) at `t`.
    static func bezier(_ p: [CGPoint], _ t: CGFloat) -> CGPoint {
        guard p.count == 4 else { return p.first ?? .zero }
        let u = 1 - t
        let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
        return CGPoint(x: a * p[0].x + b * p[1].x + c * p[2].x + d * p[3].x,
                       y: a * p[0].y + b * p[1].y + c * p[2].y + d * p[3].y)
    }

    static func samples(_ p: [CGPoint], count: Int = 240) -> [CGPoint] {
        guard p.count == 4 else { return [] }
        return (0...count).map { bezier(p, CGFloat($0) / CGFloat(count)) }
    }

    /// The point on the polyline's segments `range` nearest `q`.
    private static func nearest(on pts: [CGPoint], to q: CGPoint,
                                in range: Range<Int>) -> (point: CGPoint, index: Int, distance: CGFloat) {
        var best = (point: pts[range.lowerBound], index: range.lowerBound, distance: CGFloat.greatestFiniteMagnitude)
        for i in range {
            let a = pts[i], b = pts[i + 1]
            let ab = CGPoint(x: b.x - a.x, y: b.y - a.y)
            let len2 = ab.x * ab.x + ab.y * ab.y
            var t: CGFloat = 0
            if len2 > 0 { t = min(max(((q.x - a.x) * ab.x + (q.y - a.y) * ab.y) / len2, 0), 1) }
            let o = CGPoint(x: a.x + ab.x * t, y: a.y + ab.y * t)
            let d = hypot(q.x - o.x, q.y - o.y)
            if d < best.distance { best = (o, t > 0.5 ? i + 1 : i, d) }
        }
        return best
    }

    // MARK: Gestures

    fileprivate func together(_ g: UIGestureRecognizer, _ other: UIGestureRecognizer) -> Bool {
        let two: [UIGestureRecognizer] = [move, twist, pinch]
        return two.contains(where: { $0 === g }) && two.contains(where: { $0 === other })
    }

    /// Sliding and the double tap start only on the ruler; pinching only
    /// for a guide with a size; a handle only on one of the guide's handles
    /// (or its frame or line).
    fileprivate func shouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let v = g.view else { return true }
        var at = convert(g.location(in: v), from: v)
        if let pan = g as? UIPanGestureRecognizer {
            let t = pan.translation(in: v)
            at = CGPoint(x: at.x - t.x, y: at.y - t.y)
        }
        if g === slide || g === recentre { return kind == .ruler && isOnRuler(at) }
        if g === pinch { return kind != .ruler }
        if g === handle { return kind != .ruler && handleIndex(at: at) != nil }
        return true
    }

    /// The handle under `p`: a curve's point (0...3) or a circle's or
    /// square's resize handle (0), or -1 for the guide itself (a circle's or
    /// square's frame, the curve's line); nil elsewhere.
    private func handleIndex(at p: CGPoint) -> Int? {
        let g = pose
        switch kind {
        case .ruler:
            return nil
        case .circle, .square:
            if hypot(p.x - knob(g).x, p.y - knob(g).y) <= Self.grabRadius { return 0 }
            let l = local(p, g)
            let d = kind == .circle ? hypot(l.x, l.y) : max(abs(l.x), abs(l.y))
            return d >= g.size - 6 && d <= g.size + Self.frameWidth + 6 ? -1 : nil
        case .curve:
            var best: (Int, CGFloat)?
            for (i, q) in g.points.enumerated() {
                let d = hypot(p.x - q.x, p.y - q.y)
                if d <= Self.grabRadius, d < (best?.1 ?? .greatestFiniteMagnitude) { best = (i, d) }
            }
            if let b = best { return b.0 }
            let pts = Self.samples(g.points)
            guard pts.count > 1 else { return nil }
            return Self.nearest(on: pts, to: p, in: 0..<(pts.count - 1)).distance <= Self.curveBand / 2 + 6 ? -1 : nil
        }
    }

    /// A circle's or square's resize handle: on its frame, down and right.
    private func knob(_ g: GuidePose) -> CGPoint {
        let m = g.size + Self.frameWidth / 2
        let l = kind == .circle ? CGPoint(x: m * 0.7071, y: m * 0.7071) : CGPoint(x: m, y: m)
        return world(l, g)
    }

    /// Two fingers move, turn and (but for the ruler) resize the guide.
    /// When a finger lifts, the guide stays where the two left it: the
    /// fingers' middle would otherwise jump to the one left down, and the
    /// turn, ended, back to none.
    @objc private func twoFingers(_ g: UIGestureRecognizer) {
        guard let v = move.view else { return }
        let all: [UIGestureRecognizer] = [move, twist, pinch]
        let active: (UIGestureRecognizer) -> Bool = { $0.state == .began || $0.state == .changed }
        guard all.contains(where: active) else {
            twoFingerStart = nil
            begun.removeAll()
            frozen = false
            angleLabel.isHidden = true
            return
        }
        guard !frozen else { return }
        for r in all {
            let id = ObjectIdentifier(r)
            if active(r) {
                if r.numberOfTouches < 2 {
                    frozen = true
                    return
                }
                begun.insert(id)
            } else if begun.contains(id) {
                frozen = true
                return
            }
        }
        let centroid = convert(g.location(in: v), from: v)
        if twoFingerStart == nil {
            twoFingerStart = (pose, centroid)
            twist.rotation = 0
            pinch.scale = 1
        }
        guard let start = twoFingerStart else { return }
        var a = start.pose.angle + twist.rotation
        if kind == .ruler || kind == .square {
            // Holding at each 45° within 3°.
            let step = CGFloat.pi / 4
            let near = (a / step).rounded() * step
            if abs(a - near) < 3 * .pi / 180 { a = near }
        }
        let turn = a - start.pose.angle
        let scale = kind == .ruler ? 1 : max(pinch.scale, 0.05)
        let c = cos(turn), s = sin(turn)
        let carry: (CGPoint) -> CGPoint = { q in
            let d = CGPoint(x: (q.x - start.centroid.x) * scale, y: (q.y - start.centroid.y) * scale)
            return CGPoint(x: centroid.x + d.x * c - d.y * s, y: centroid.y + d.x * s + d.y * c)
        }
        var next = start.pose
        next.angle = a
        next.center = clamped(carry(start.pose.center))
        next.size = clampedSize(start.pose.size * scale)
        next.points = start.pose.points.map(carry)
        pose = next
        showLabel(turning: true)
        layoutGuide()
    }

    /// The angle (ruler, square) and size (circle, square) while it changes.
    private func showLabel(turning: Bool) {
        let g = pose
        var degrees = Int((g.angle * 180 / .pi).rounded()) % (kind == .square ? 90 : 180)
        if degrees < 0 { degrees += kind == .square ? 90 : 180 }
        let across = String(format: "%.2f in", 2 * g.size / Self.pointsPerInch)
        switch kind {
        case .ruler: angleLabel.text = "\(degrees)°"
        case .circle: angleLabel.text = across
        case .square: angleLabel.text = turning ? "\(degrees)° · \(across)" : across
        case .curve: angleLabel.text = nil
        }
        angleLabel.isHidden = angleLabel.text == nil
    }

    /// One finger on a handle: a circle's or square's size, a curve's
    /// point; on the frame or line, the whole guide.
    @objc private func handleDragged(_ g: UIPanGestureRecognizer) {
        guard let v = g.view else { return }
        let t = g.translation(in: v)
        switch g.state {
        case .began:
            let at = convert(g.location(in: v), from: v)
            let start = CGPoint(x: at.x - t.x, y: at.y - t.y)
            let g0 = pose
            handleGrab = handleIndex(at: start).map { (index: $0, start: start, pose: g0) }
        case .changed:
            guard let grab = handleGrab else { return }
            var next = grab.pose
            if grab.index < 0 {
                next.center = clamped(CGPoint(x: grab.pose.center.x + t.x, y: grab.pose.center.y + t.y))
                next.points = grab.pose.points.map { CGPoint(x: $0.x + t.x, y: $0.y + t.y) }
            } else if kind == .curve {
                if grab.index < next.points.count {
                    let p = grab.pose.points[grab.index]
                    next.points[grab.index] = CGPoint(x: p.x + t.x, y: p.y + t.y)
                }
            } else {
                // The handle follows the finger: the size is where it is.
                let k = knob(grab.pose)
                let l = local(CGPoint(x: k.x + t.x, y: k.y + t.y), grab.pose)
                let m = kind == .circle ? hypot(l.x, l.y) : (l.x + l.y) / 2
                next.size = clampedSize(m - Self.frameWidth / 2)
                pose = next
                showLabel(turning: false)
            }
            pose = next
            layoutGuide()
        default:
            handleGrab = nil
            angleLabel.isHidden = true
        }
    }

    @objc private func slid(_ g: UIPanGestureRecognizer) {
        guard let v = g.view else { return }
        switch g.state {
        case .began:
            slideStart = band.zeroOffset
        case .changed, .ended:
            let t = g.translation(in: v)
            let u = rulerAxis
            let along = t.x * u.x + t.y * u.y
            let limit = band.bounds.width / 2 - 40
            band.zeroOffset = min(max(slideStart + along, -limit), limit)
        default:
            break
        }
    }

    @objc private func recentred() {
        // 0 at the middle of the screen, where the ruler crosses it.
        let c = pose.center, u = rulerAxis
        let m = CGPoint(x: bounds.midX - c.x, y: bounds.midY - c.y)
        band.zeroOffset = m.x * u.x + m.y * u.y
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

/// A circle or square stencil, drawn unturned about its middle (the guide
/// turns it): a hole `size` from the middle (a radius, or half a side) in
/// a pale blue frame, outlined in blue, with ticks along the hole's edge
/// (every 5° round a circle, sixteenths of an inch out from the middle of
/// each of a square's sides) and a round handle that resizes it.
final class GuideShapeView: UIView {
    var round = true { didSet { if round != oldValue { setNeedsDisplay() } } }
    var size: CGFloat = 100 { didSet { if size != oldValue { setNeedsDisplay() } } }
    var pointsPerInch: CGFloat = 132

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func draw(_ rect: CGRect) {
        guard let g = UIGraphicsGetCurrentContext() else { return }
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let r = size, f = RulerOverlay.frameWidth
        let hole: CGPath, outer: CGPath
        if round {
            hole = CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil)
            outer = CGPath(ellipseIn: CGRect(x: c.x - r - f, y: c.y - r - f, width: 2 * (r + f), height: 2 * (r + f)),
                           transform: nil)
        } else {
            hole = CGPath(rect: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil)
            outer = CGPath(roundedRect: CGRect(x: c.x - r - f, y: c.y - r - f, width: 2 * (r + f), height: 2 * (r + f)),
                           cornerWidth: 12, cornerHeight: 12, transform: nil)
        }
        let frame = CGMutablePath()
        frame.addPath(outer)
        frame.addPath(hole)
        g.addPath(frame)
        g.setFillColor(RulerBand.fill.cgColor)
        g.fillPath(using: .evenOdd)
        g.setStrokeColor(RulerBand.ink.cgColor)
        g.setLineWidth(1)
        g.addPath(outer)
        g.strokePath()
        g.setLineWidth(1.25)
        g.addPath(hole)
        g.strokePath()

        let ticks = CGMutablePath()
        if round {
            for i in 0..<72 {
                let a = CGFloat(i) * .pi / 36
                let deg = i * 5
                let len: CGFloat = deg % 90 == 0 ? 24 : deg % 45 == 0 ? 17 : deg % 15 == 0 ? 11 : 6
                let u = CGPoint(x: cos(a), y: sin(a))
                ticks.move(to: CGPoint(x: c.x + u.x * r, y: c.y + u.y * r))
                ticks.addLine(to: CGPoint(x: c.x + u.x * (r + len), y: c.y + u.y * (r + len)))
            }
        } else {
            let step = pointsPerInch / 16
            let n = Int((r / step).rounded(.down))
            for side in 0..<4 {
                // Along the side, out from its middle; the tick points away
                // from the hole.
                let along: CGPoint, out: CGPoint
                switch side {
                case 0: along = CGPoint(x: 1, y: 0); out = CGPoint(x: 0, y: -1)
                case 1: along = CGPoint(x: 0, y: 1); out = CGPoint(x: 1, y: 0)
                case 2: along = CGPoint(x: -1, y: 0); out = CGPoint(x: 0, y: 1)
                default: along = CGPoint(x: 0, y: -1); out = CGPoint(x: -1, y: 0)
                }
                let mid = CGPoint(x: c.x + out.x * r, y: c.y + out.y * r)
                guard n >= 0 else { continue }
                for i in -n...n {
                    let k = abs(i)
                    let len: CGFloat = k % 16 == 0 ? 24 : k % 8 == 0 ? 17 : k % 4 == 0 ? 12 : k % 2 == 0 ? 8 : 5
                    let p = CGPoint(x: mid.x + along.x * CGFloat(i) * step, y: mid.y + along.y * CGFloat(i) * step)
                    ticks.move(to: p)
                    ticks.addLine(to: CGPoint(x: p.x + out.x * len, y: p.y + out.y * len))
                }
            }
        }
        g.addPath(ticks)
        g.setLineWidth(0.75)
        g.strokePath()

        // The resize handle, down and right on the frame.
        let m = r + f / 2
        let k = round ? CGPoint(x: c.x + m * 0.7071, y: c.y + m * 0.7071) : CGPoint(x: c.x + m, y: c.y + m)
        let knob = CGRect(x: k.x - 9, y: k.y - 9, width: 18, height: 18)
        g.setFillColor(UIColor.white.cgColor)
        g.fillEllipse(in: knob)
        g.setLineWidth(1.5)
        g.strokeEllipse(in: knob)
    }
}

/// The curve guide: a pale blue band along a cubic Bézier with a blue line
/// down its middle, its two ends (solid dots) and its control points
/// (open dots, on dashed arms from their ends).
final class GuideCurveView: UIView {
    var points: [CGPoint] = [] { didSet { update() } }
    private let bandLayer = CAShapeLayer()
    private let lineLayer = CAShapeLayer()
    private let armLayer = CAShapeLayer()
    private let endLayer = CAShapeLayer()
    private let controlLayer = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        bandLayer.fillColor = nil
        bandLayer.strokeColor = RulerBand.fill.cgColor
        bandLayer.lineWidth = RulerOverlay.curveBand
        bandLayer.lineCap = .round
        lineLayer.fillColor = nil
        lineLayer.strokeColor = RulerBand.ink.cgColor
        lineLayer.lineWidth = 1.5
        armLayer.fillColor = nil
        armLayer.strokeColor = RulerBand.ink.withAlphaComponent(0.7).cgColor
        armLayer.lineWidth = 1
        armLayer.lineDashPattern = [4, 3]
        endLayer.fillColor = RulerBand.ink.cgColor
        controlLayer.fillColor = UIColor.white.cgColor
        controlLayer.strokeColor = RulerBand.ink.cgColor
        controlLayer.lineWidth = 1.5
        for l in [bandLayer, lineLayer, armLayer, endLayer, controlLayer] { layer.addSublayer(l) }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private func update() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard points.count == 4 else {
            for l in [bandLayer, lineLayer, armLayer, endLayer, controlLayer] { l.path = nil }
            return
        }
        let p = points
        let curve = CGMutablePath()
        curve.move(to: p[0])
        curve.addCurve(to: p[3], control1: p[1], control2: p[2])
        bandLayer.path = curve
        lineLayer.path = curve
        let arms = CGMutablePath()
        arms.move(to: p[0])
        arms.addLine(to: p[1])
        arms.move(to: p[3])
        arms.addLine(to: p[2])
        armLayer.path = arms
        let dot: (CGPoint) -> CGRect = { CGRect(x: $0.x - 7, y: $0.y - 7, width: 14, height: 14) }
        let ends = CGMutablePath()
        ends.addEllipse(in: dot(p[0]))
        ends.addEllipse(in: dot(p[3]))
        endLayer.path = ends
        let controls = CGMutablePath()
        controls.addEllipse(in: dot(p[1]))
        controls.addEllipse(in: dot(p[2]))
        controlLayer.path = controls
    }
}

/// The ruler's strip, drawn lying flat (RulerOverlay turns it): a pale
/// blue fill, a blue outline, sixteenth-inch ticks along both edges and
/// the inches numbered down the middle, out both ways from 0.
final class RulerBand: UIView {
    static let ink = UIColor(red: 0.16, green: 0.45, blue: 0.85, alpha: 1)
    static let fill = UIColor(red: 0.62, green: 0.82, blue: 1.0, alpha: 0.32)
    var pointsPerInch: CGFloat = 132 { didSet { setNeedsDisplay() } }
    /// Where 0 sits, from the strip's middle along it (points).
    var zeroOffset: CGFloat = 0 { didSet { if zeroOffset != oldValue { setNeedsDisplay() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func draw(_ rect: CGRect) {
        guard let g = UIGraphicsGetCurrentContext() else { return }
        let b = bounds
        g.setFillColor(Self.fill.cgColor)
        g.fill(b)
        g.setStrokeColor(Self.ink.cgColor)
        g.setLineWidth(1)
        g.stroke(b.insetBy(dx: 0.5, dy: 0.5))

        let zero = b.midX + zeroOffset
        let step = pointsPerInch / 16
        let first = Int(((rect.minX - 2 - zero) / step).rounded(.down))
        let last = Int(((rect.maxX + 2 - zero) / step).rounded(.up))
        guard last >= first else { return }
        let ticks = CGMutablePath()
        for i in first...last {
            let x = (zero + CGFloat(i) * step).rounded() + 0.25
            let k = abs(i)
            let len: CGFloat = k % 16 == 0 ? 24 : k % 8 == 0 ? 17 : k % 4 == 0 ? 12 : k % 2 == 0 ? 8 : 5
            ticks.move(to: CGPoint(x: x, y: b.minY))
            ticks.addLine(to: CGPoint(x: x, y: b.minY + len))
            ticks.move(to: CGPoint(x: x, y: b.maxY))
            ticks.addLine(to: CGPoint(x: x, y: b.maxY - len))
        }
        g.addPath(ticks)
        g.setLineWidth(0.75)
        g.strokePath()
        // 0: a line across the strip.
        if zero >= rect.minX - 1, zero <= rect.maxX + 1 {
            g.move(to: CGPoint(x: zero, y: b.minY))
            g.addLine(to: CGPoint(x: zero, y: b.maxY))
            g.setLineWidth(1.25)
            g.strokePath()
        }
        let font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Self.ink]
        for i in Int((CGFloat(first) / 16).rounded(.down))...Int((CGFloat(last) / 16).rounded(.up)) {
            let x = zero + CGFloat(i) * pointsPerInch
            let text = "\(abs(i))" as NSString
            let size = text.size(withAttributes: attrs)
            // Beside its tick (0's number sits right of its line).
            let at = CGPoint(x: i == 0 ? x + 4 : x - size.width / 2, y: b.midY - size.height / 2)
            guard at.x + size.width >= rect.minX, at.x <= rect.maxX else { continue }
            text.draw(at: at, withAttributes: attrs)
        }
    }
}

/// The ruler's gestures' delegate (the ruler, a view, can't be: UIView has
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
}
