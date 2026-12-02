// CanvasView.swift
//
// The Metal view that receives Apple Pencil input. Finger touches are
// ignored for drawing (palm rejection for free) but drag with the move tool,
// as does a mouse; in the Simulator, mouse/finger input is accepted so the
// app can be clicked through.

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
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private func accepts(_ t: UITouch) -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        // The move tool also takes a finger, or a mouse or trackpad click
        // (an indirect pointer, as the app supports indirect input).
        return t.type == .pencil || (moveMode && (t.type == .direct || t.type == .indirectPointer))
        #endif
    }

    private func sample(_ t: UITouch) -> StylusSample {
        let p = t.preciseLocation(in: self)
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
        for s in held.dropFirst() { renderer?.strokeMoved(s) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let t = touches.first(where: { accepts($0) }) else { return }
        activeTouch = t
        if moveMode {
            // The preview starts once the touch actually moves.
            moveStart = t.location(in: self)
            return
        }
        strokeStarted = false
        heldSamples.removeAll()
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
        let all = event?.coalescedTouches(for: t) ?? [t]
        for touch in all.dropLast() { feed(touch) }
        let last = sample(t)
        // A stroke still held here began and ended within the estimate.
        if !strokeStarted { startHeldStroke(force: forceIsEstimated(t) ? nil : last.force) }
        renderer?.strokeEnded(last)
        activeTouch = nil
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        if moveStart != nil {
            renderer?.cancelMove()
            moveStart = nil
            activeTouch = nil
            return
        }
        if strokeStarted { renderer?.strokeEnded(nil) }
        heldSamples.removeAll()
        strokeStarted = false
        activeTouch = nil
    }
}
