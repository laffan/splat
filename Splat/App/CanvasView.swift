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
// is the ruler.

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
        // Zoomed in, the canvas is shown only inside its boundary at zoom
        // 1: a stroke starting outside it would mark paper nobody can see.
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
/// and twist with two fingers. A tap outside it, or Place, puts it down;
/// Cancel drops it (cut marks go back where they were). Tear puts the
/// handles away while the Pencil or a finger tears the piece, until
/// Finish Tearing.
final class PieceOverlay: UIView, UIGestureRecognizerDelegate {
    weak var renderer: Renderer?
    var onPlace: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?
    var onRemove: (() -> Void)?
    /// Tear or Finish Tearing was pressed.
    var onTear: (() -> Void)?
    /// Create Guide (or, for a guide being moved, Done) was pressed, or,
    /// for a guide, the canvas outside the frame was tapped.
    var onGuide: (() -> Void)?
    private let copyButton: UIButton
    private let cancelButton: UIButton
    private let guideButton: UIButton
    private let placeButton: UIButton
    /// The piece is the guide, taken up to be moved (Edit Guide).
    private var editingGuide = false
    private let tearButton: UIButton
    private let removeButton: UIButton
    /// Over Finish Tearing while tearing: the tear's Size and Scale.
    private let tearPanel = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let sizeSlider = UISlider()
    private let scaleSlider = UISlider()
    private let sizeValue = UILabel()
    private let scaleValue = UILabel()
    /// The tear tool is on: touches tear the piece instead of moving it.
    private(set) var tearing = false
    private var tearTouch: UITouch?
    private var gestures: [UIGestureRecognizer] = []

    private let frameLayer = CAShapeLayer()
    private let frameShade = CAShapeLayer()
    private let handleLayer = CAShapeLayer()
    private var corners: [CGPoint] = []
    private var knob: CGPoint?
    private enum Grab { case move, scale, turn }
    private var grab: Grab?
    private var grabStart = CGPoint.zero
    private var startPose: Renderer.PiecePose?
    private var twoFingerStart: (pose: Renderer.PiecePose, centroid: CGPoint)?
    private let pinch = UIPinchGestureRecognizer()
    private let twist = UIRotationGestureRecognizer()
    private static let knobDistance: CGFloat = 32
    private static let grabRadius: CGFloat = 28

    override init(frame: CGRect) {
        // Between Cancel and Place, for cut marks only (see `update`).
        var copy = UIButton.Configuration.gray()
        copy.title = "Copy"
        copy.cornerStyle = .capsule
        copyButton = UIButton(configuration: copy)
        var tear = UIButton.Configuration.gray()
        tear.title = "Tear"
        tear.cornerStyle = .capsule
        tearButton = UIButton(configuration: tear)
        var remove = UIButton.Configuration.gray()
        remove.title = "Remove"
        remove.cornerStyle = .capsule
        remove.baseForegroundColor = .systemRed
        removeButton = UIButton(configuration: remove)
        var cancel = UIButton.Configuration.gray()
        cancel.title = "Cancel"
        cancel.cornerStyle = .capsule
        cancelButton = UIButton(configuration: cancel)
        var guide = UIButton.Configuration.gray()
        guide.title = "Create Guide"
        guide.cornerStyle = .capsule
        guideButton = UIButton(configuration: guide)
        var place = UIButton.Configuration.filled()
        place.title = "Place"
        place.cornerStyle = .capsule
        placeButton = UIButton(configuration: place)
        super.init(frame: frame)
        backgroundColor = .clear
        frameShade.strokeColor = UIColor(white: 0, alpha: 0.45).cgColor
        frameShade.fillColor = nil
        frameShade.lineWidth = 3
        frameLayer.strokeColor = UIColor.white.cgColor
        frameLayer.fillColor = nil
        frameLayer.lineWidth = 1.5
        handleLayer.fillColor = UIColor.white.cgColor
        handleLayer.strokeColor = UIColor.tintColor.cgColor
        handleLayer.lineWidth = 2
        for l in [frameShade, frameLayer, handleLayer] { layer.addSublayer(l) }

        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.maximumNumberOfTouches = 1
        pinch.addTarget(self, action: #selector(twoFingers(_:)))
        twist.addTarget(self, action: #selector(twoFingers(_:)))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let touchTypes = [UITouch.TouchType.direct, .pencil, .indirectPointer].map { NSNumber(value: $0.rawValue) }
        for g in [drag, pinch, twist, tap] as [UIGestureRecognizer] {
            g.delegate = self
            g.allowedTouchTypes = touchTypes
            addGestureRecognizer(g)
        }
        gestures = [drag, pinch, twist, tap]

        cancelButton.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        guideButton.addAction(UIAction { [weak self] _ in self?.onGuide?() }, for: .touchUpInside)
        placeButton.addAction(UIAction { [weak self] _ in self?.onPlace?() }, for: .touchUpInside)
        copyButton.addAction(UIAction { [weak self] _ in self?.onCopy?() }, for: .touchUpInside)
        removeButton.addAction(UIAction { [weak self] _ in self?.onRemove?() }, for: .touchUpInside)
        tearButton.addAction(UIAction { [weak self] _ in self?.onTear?() }, for: .touchUpInside)
        let bar = UIStackView(arrangedSubviews: [cancelButton, copyButton, tearButton, removeButton, guideButton,
                                              placeButton])
        bar.axis = .horizontal
        bar.spacing = 12
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([
            bar.centerXAnchor.constraint(equalTo: centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -24),
        ])
        buildTearPanel(over: bar)
    }

    /// Size: how wide the tear is at a medium press (4 to 60 points).
    /// Scale: how large its wander and fibres are (a quarter to four times
    /// the usual, evenly by ratio). Each pull keeps the scale it began with.
    private func buildTearPanel(over bar: UIView) {
        tearPanel.layer.cornerRadius = 14
        tearPanel.clipsToBounds = true
        tearPanel.isHidden = true
        tearPanel.translatesAutoresizingMaskIntoConstraints = false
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
        var rows: [UIView] = []
        for (name, slider, value) in [("Size", sizeSlider, sizeValue), ("Scale", scaleSlider, scaleValue)] {
            let label = UILabel()
            label.text = name
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.widthAnchor.constraint(equalToConstant: 44).isActive = true
            value.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
            value.textAlignment = .right
            value.widthAnchor.constraint(equalToConstant: 52).isActive = true
            let row = UIStackView(arrangedSubviews: [label, slider, value])
            row.spacing = 10
            row.alignment = .center
            rows.append(row)
        }
        let column = UIStackView(arrangedSubviews: rows)
        column.axis = .vertical
        column.spacing = 6
        column.translatesAutoresizingMaskIntoConstraints = false
        tearPanel.contentView.addSubview(column)
        addSubview(tearPanel)
        let middle = tearPanel.centerXAnchor.constraint(equalTo: tearButton.centerXAnchor)
        middle.priority = .defaultHigh
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: tearPanel.contentView.leadingAnchor, constant: 14),
            column.trailingAnchor.constraint(equalTo: tearPanel.contentView.trailingAnchor, constant: -14),
            column.topAnchor.constraint(equalTo: tearPanel.contentView.topAnchor, constant: 10),
            column.bottomAnchor.constraint(equalTo: tearPanel.contentView.bottomAnchor, constant: -10),
            tearPanel.widthAnchor.constraint(equalToConstant: 300),
            tearPanel.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -12),
            middle,
            tearPanel.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: 12),
            tearPanel.trailingAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.trailingAnchor, constant: -12),
        ])
        showTearValues()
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

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private var viewScale: CGFloat { (superview ?? self).contentScaleFactor }

    /// Copy and Remove show for cut marks, not a pasted image; Copy is
    /// used once (after it, the frame holds the copy). Tear shows for
    /// both; while tearing it reads Finish Tearing, and Copy and Remove
    /// wait.
    ///
    /// For the guide taken up to be moved (`guide`), the bar is Tear,
    /// Delete Guide, Done (back to a guide, as a tap outside the frame
    /// does) and Release Guide (placed on the page). Otherwise Create Guide
    /// sits before Place.
    func update(cut: Bool, copied: Bool, tearing: Bool, guide: Bool = false) {
        editingGuide = guide
        cancelButton.isHidden = guide
        copyButton.isHidden = !cut || guide
        removeButton.isHidden = !cut && !guide
        copyButton.isEnabled = !copied && !tearing
        removeButton.isEnabled = !tearing
        guideButton.isEnabled = !tearing
        placeButton.isEnabled = !tearing
        copyButton.configuration?.title = copied ? "Copied" : "Copy"
        removeButton.configuration?.title = guide ? "Delete Guide" : "Remove"
        guideButton.configuration = Self.barButton(guide ? "Done" : "Create Guide", filled: guide)
        placeButton.configuration = Self.barButton(guide ? "Release Guide" : "Place", filled: !guide)
        tearButton.configuration?.title = tearing ? "Finish Tearing" : "Tear"
        tearButton.configuration?.baseForegroundColor = tearing ? .white : nil
        tearButton.configuration?.baseBackgroundColor = tearing ? .tintColor : nil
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
            tearPanel.isHidden = !tearing
            refresh()
        }
    }

    private static func barButton(_ title: String, filled: Bool) -> UIButton.Configuration {
        var c = filled ? UIButton.Configuration.filled() : UIButton.Configuration.gray()
        c.title = title
        c.cornerStyle = .capsule
        return c
    }

    // Touches stop here: none reach the canvas view to draw or cut. While
    // tearing, one touch at a time (the Pencil or a finger) tears.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard tearing, tearTouch == nil, let t = touches.first(where: { t in
            !(t.view is UIControl) && t.view?.isDescendant(of: tearPanel) != true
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

    override func layoutSubviews() {
        super.layoutSubviews()
        refresh()
    }

    /// Redraws the frame where the piece now sits.
    func refresh() {
        corners = renderer?.pieceCorners(scale: viewScale) ?? []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard corners.count == 4 else {
            knob = nil
            frameLayer.path = nil
            frameShade.path = nil
            handleLayer.path = nil
            return
        }
        // The knob stands off the middle of the top edge, away from the centre.
        let mid = CGPoint(x: (corners[0].x + corners[1].x) / 2, y: (corners[0].y + corners[1].y) / 2)
        let c = center(of: corners)
        var n = CGPoint(x: mid.x - c.x, y: mid.y - c.y)
        let len = hypot(n.x, n.y)
        n = len > 0.01 ? CGPoint(x: n.x / len, y: n.y / len) : CGPoint(x: 0, y: -1)
        let k = CGPoint(x: mid.x + n.x * Self.knobDistance, y: mid.y + n.y * Self.knobDistance)
        knob = k
        let outline = CGMutablePath()
        outline.addLines(between: corners)
        outline.closeSubpath()
        outline.move(to: mid)
        outline.addLine(to: k)
        frameLayer.path = outline
        frameShade.path = outline
        // While tearing, the frame alone, dashed, and no handles.
        if tearing {
            let frame = CGMutablePath()
            frame.addLines(between: corners)
            frame.closeSubpath()
            frameLayer.path = frame
            frameShade.path = frame
            frameLayer.lineDashPattern = [6, 4]
            handleLayer.path = nil
            return
        }
        frameLayer.lineDashPattern = nil
        let handles = CGMutablePath()
        for p in corners { handles.addEllipse(in: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)) }
        handles.addEllipse(in: CGRect(x: k.x - 7, y: k.y - 7, width: 14, height: 14))
        handleLayer.path = handles
    }

    private func center(of pts: [CGPoint]) -> CGPoint {
        CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
    }

    private func isInside(_ p: CGPoint) -> Bool {
        guard corners.count == 4 else { return false }
        let path = CGMutablePath()
        path.addLines(between: corners)
        path.closeSubpath()
        return path.contains(p)
    }

    private func grabKind(at p: CGPoint) -> Grab? {
        if let k = knob, hypot(p.x - k.x, p.y - k.y) <= Self.grabRadius { return .turn }
        if corners.contains(where: { hypot(p.x - $0.x, p.y - $0.y) <= Self.grabRadius }) { return .scale }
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
            }
            r.setPiecePose(pose)
            refresh()
        default:
            grab = nil
            startPose = nil
        }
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
        if grabKind(at: p) == nil { if editingGuide { onGuide?() } else { onPlace?() } }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === pinch && other === twist) || (g === twist && other === pinch)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // The buttons take their own taps.
        !(touch.view is UIControl) && !(touch.view?.superview is UIControl)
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

/// The ruler: a long, light blue strip drawn over the canvas in screen
/// space, marked in real inches (sixteenths) out both ways from 0, which
/// starts at the middle of the screen. While it shows, two fingers move
/// and turn it (in place of zoom and pan; it holds at each 45°), one finger
/// along it slides the markings, and a double tap on it brings 0 back to
/// the middle of the screen. Pencil strokes that start near either edge
/// (or on the ruler) run along that edge. It takes no touches itself:
/// its gestures sit on the canvas view (`install`).
final class RulerOverlay: UIView {
    /// The ruler is shown or hidden (the sidebar's Ruler).
    var onShownChanged: ((Bool) -> Void)?
    private(set) var isShown = false
    /// Across the ruler, in points (about three quarters of an inch).
    static let thickness: CGFloat = 96
    /// A stroke starting this far outside an edge still runs along it.
    static let snapReach: CGFloat = 28

    private let band = RulerBand()
    private let angleLabel = UILabel()
    /// Where the ruler's middle line sits and which way it runs (view
    /// points, radians); nil until first laid out.
    private var rulerCenter: CGPoint?
    private var angle: CGFloat = 0
    private var gestures: [UIGestureRecognizer] = []
    private let move = UIPanGestureRecognizer()
    private let twist = UIRotationGestureRecognizer()
    private let slide = UIPanGestureRecognizer()
    private let recentre = UITapGestureRecognizer()
    private var twoFingerStart: (center: CGPoint, angle: CGFloat, centroid: CGPoint)?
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
        addSubview(band)
        angleLabel.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        angleLabel.textColor = RulerBand.ink
        angleLabel.backgroundColor = UIColor(white: 1, alpha: 0.85)
        angleLabel.textAlignment = .center
        angleLabel.layer.cornerRadius = 8
        angleLabel.clipsToBounds = true
        angleLabel.isHidden = true
        addSubview(angleLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Puts the ruler's gestures on `view` (the canvas view); `undoTap`
    /// (the two-finger tap) waits for the two-finger move to fail.
    func install(on view: UIView, undoTap: UIGestureRecognizer?) {
        move.minimumNumberOfTouches = 2
        move.maximumNumberOfTouches = 2
        move.addTarget(self, action: #selector(twoFingers(_:)))
        twist.addTarget(self, action: #selector(twoFingers(_:)))
        slide.maximumNumberOfTouches = 1
        slide.addTarget(self, action: #selector(slid(_:)))
        recentre.numberOfTapsRequired = 2
        recentre.addTarget(self, action: #selector(recentred))
        gestures = [move, twist, slide, recentre]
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
        if shown { layoutRuler() }
        onShownChanged?(shown)
    }

    private func updateGestures() {
        for g in gestures { g.isEnabled = isShown && gesturesAllowed }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutRuler()
    }

    private var axis: CGPoint { CGPoint(x: cos(angle), y: sin(angle)) }
    private var normal: CGPoint { CGPoint(x: -sin(angle), y: cos(angle)) }

    private func layoutRuler() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let c = clamped(rulerCenter ?? CGPoint(x: bounds.midX, y: bounds.midY))
        rulerCenter = c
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
        angleLabel.sizeToFit()
        angleLabel.bounds.size = CGSize(width: angleLabel.bounds.width + 16, height: angleLabel.bounds.height + 8)
        angleLabel.center = c
    }

    /// The middle stays on screen.
    private func clamped(_ p: CGPoint) -> CGPoint {
        let r = bounds.insetBy(dx: 20, dy: 20)
        guard r.width > 0, r.height > 0 else { return p }
        return CGPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
    }

    /// Across the ruler from its middle line (view points; + toward `normal`).
    private func across(_ p: CGPoint) -> CGFloat {
        guard let c = rulerCenter else { return .greatestFiniteMagnitude }
        return (p.x - c.x) * normal.x + (p.y - c.y) * normal.y
    }

    func isOnRuler(_ p: CGPoint, slop: CGFloat = 8) -> Bool {
        isShown && abs(across(p)) <= Self.thickness / 2 + slop
    }

    /// For a stroke starting at `p`: the edge it runs along (each later
    /// point is put on that edge, at its own place along the ruler), or
    /// nil when it starts away from the ruler.
    func snap(startingAt p: CGPoint) -> ((CGPoint) -> CGPoint)? {
        guard isShown, let c = rulerCenter else { return nil }
        let y = across(p)
        guard abs(y) <= Self.thickness / 2 + Self.snapReach else { return nil }
        let e = y >= 0 ? Self.thickness / 2 : -Self.thickness / 2
        let u = axis, n = normal
        let o = CGPoint(x: c.x + n.x * e, y: c.y + n.y * e)
        return { q in
            let t = (q.x - o.x) * u.x + (q.y - o.y) * u.y
            return CGPoint(x: o.x + u.x * t, y: o.y + u.y * t)
        }
    }

    // MARK: Gestures

    fileprivate func together(_ g: UIGestureRecognizer, _ other: UIGestureRecognizer) -> Bool {
        (g === move && other === twist) || (g === twist && other === move)
    }

    /// Sliding and the double tap start only on the ruler.
    fileprivate func shouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === slide || g === recentre, let v = g.view {
            return isOnRuler(convert(g.location(in: v), from: v))
        }
        return true
    }

    @objc private func twoFingers(_ g: UIGestureRecognizer) {
        guard let v = move.view else { return }
        let active: (UIGestureRecognizer) -> Bool = { $0.state == .began || $0.state == .changed }
        guard active(move) || active(twist) else {
            twoFingerStart = nil
            angleLabel.isHidden = true
            return
        }
        let centroid = convert(g.location(in: v), from: v)
        if twoFingerStart == nil, let c = rulerCenter {
            twoFingerStart = (c, angle, centroid)
            twist.rotation = 0
        }
        guard let start = twoFingerStart else { return }
        // Turned about the fingers, holding at each 45° within 3°.
        var a = start.angle + twist.rotation
        let step = CGFloat.pi / 4
        let near = (a / step).rounded() * step
        if abs(a - near) < 3 * .pi / 180 { a = near }
        let turn = a - start.angle
        let d = CGPoint(x: start.center.x - start.centroid.x, y: start.center.y - start.centroid.y)
        let rd = CGPoint(x: d.x * cos(turn) - d.y * sin(turn), y: d.x * sin(turn) + d.y * cos(turn))
        angle = a
        rulerCenter = clamped(CGPoint(x: centroid.x + rd.x, y: centroid.y + rd.y))
        var degrees = Int((a * 180 / .pi).rounded()) % 180
        if degrees < 0 { degrees += 180 }
        angleLabel.text = "\(degrees)°"
        angleLabel.isHidden = false
        layoutRuler()
    }

    @objc private func slid(_ g: UIPanGestureRecognizer) {
        guard let v = g.view else { return }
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
    }

    @objc private func recentred() {
        // 0 at the middle of the screen, where the ruler crosses it.
        guard let c = rulerCenter else { return }
        let m = CGPoint(x: bounds.midX - c.x, y: bounds.midY - c.y)
        band.zeroOffset = m.x * axis.x + m.y * axis.y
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
