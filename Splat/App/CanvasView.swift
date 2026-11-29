// CanvasView.swift
//
// The Metal view that receives Apple Pencil input. Finger touches are
// ignored (palm rejection for free); in the Simulator, mouse/finger input is
// accepted so the app can be clicked through.

import MetalKit
import UIKit

final class CanvasView: MTKView {

    weak var renderer: Renderer?
    private var activeTouch: UITouch?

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
        return t.type == .pencil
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

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let t = touches.first(where: { accepts($0) }) else { return }
        activeTouch = t
        let all = event?.coalescedTouches(for: t) ?? [t]
        renderer?.strokeBegan(sample(all.first ?? t))
        for touch in all.dropFirst() { renderer?.strokeMoved(sample(touch)) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        // Apple Pencil reports at 240 Hz; UIKit batches the extra samples
        // into coalesced touches delivered with each 120 Hz event.
        let all = event?.coalescedTouches(for: t) ?? [t]
        for touch in all { renderer?.strokeMoved(sample(touch)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        let all = event?.coalescedTouches(for: t) ?? [t]
        for touch in all.dropLast() { renderer?.strokeMoved(sample(touch)) }
        renderer?.strokeEnded(sample(t))
        activeTouch = nil
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        renderer?.strokeEnded(nil)
        activeTouch = nil
    }
}
