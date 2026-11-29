// Renderer.swift
//
// Owns the canvas textures and schedules the Metal kernels in Kernels.metal.
//
// Frame outline (draw(in:)):
//   1. Wait for a free frame slot; read back which 16x16 tiles were still
//      wet when that slot's GPU work finished (3 frames ago).
//   2. Drain dabs from the StrokeEngine.
//   3. Encode: undo snapshot (blit) -> tool kernels -> ink simulation over
//      active tiles -> composite of changed tiles -> draw to the view.
//
// Wet tiles: the ink simulation only runs where there is water. A tile is
// active if it was wet in the latest read-back or received ink in the last
// few frames, plus one ring of neighbouring tiles. Water moves at most one
// pixel per substep, so a one-tile (16 px) ring covers the read-back latency
// (3 frames x 4 substeps = 12 px). Inactive tiles are treated as dry by the
// kernel, which is exactly what they are.

import Metal
import MetalKit
import QuartzCore
import UIKit
import simd

/// Frozen tool parameters for one stroke.
struct ToolState {
    var kind: ToolKind
    var radius: Float
    var load: Float
    /// Ink dilution, 0 = straight ink .. 1 = very dilute wash.
    var water: Float = 0
    /// Linear-light RGB.
    var color: SIMD3<Float>

    var params: SplatToolParams {
        var p = SplatToolParams()
        p.color = SIMD4<Float>(color, 1)
        p.radius = radius
        p.load = load
        p.kind = Int32(kind.rawValue)
        p.bristles = max(16, min(radius * 0.5, 80))
        p.water = kind == .ink ? water : 0
        return p
    }
}

enum SurfaceKind: Int, CaseIterable {
    case flat = 0
    case graph = 1
    case watercolor = 2
}

final class Renderer: NSObject, MTKViewDelegate {

    // MARK: Public state (set by the UI)

    var tool = ToolState(kind: .ink, radius: 14, load: 1, color: SIMD3<Float>(0.004, 0.004, 0.005))
    private(set) var surface: SurfaceKind = .flat

    /// Message for the UI if Metal setup failed.
    private(set) var setupError: String?

    // MARK: Metal objects

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private var kernels: [String: MTLComputePipelineState] = [:]
    private var displayPipeline: MTLRenderPipelineState?

    // MARK: Canvas

    private(set) var canvasWidth = 0
    private(set) var canvasHeight = 0
    private var paper: MTLTexture!
    private var base: MTLTexture!
    private var surf: MTLTexture!
    private var oil: MTLTexture!
    private var inkA: MTLTexture!
    private var inkB: MTLTexture!
    private var moistA: MTLTexture!
    private var moistB: MTLTexture!
    private var stain: MTLTexture!
    private var display: MTLTexture!
    private var brushA: MTLTexture!
    private var brushB: MTLTexture!

    private var tilesX = 0
    private var tilesY = 0
    private var wetTiles: [UInt8] = []
    private var recentTiles: [UInt8] = []

    // MARK: Per-frame resources

    private let maxInFlight = 3
    private let inFlight = DispatchSemaphore(value: 3)
    private var slot = 0
    private var dabBuffers: [MTLBuffer] = []
    private var simListBuffers: [MTLBuffer] = []
    private var compositeListBuffers: [MTLBuffer] = []
    private var tileMaskBuffers: [MTLBuffer] = []
    private var wetFlagBuffers: [MTLBuffer] = []
    private var wetFlagsValid: [Bool] = []

    // MARK: Strokes

    let strokes = StrokeEngine()

    private struct Segment {
        var begins: Bool
        var tool: ToolState
        var dabs: [Dab]
    }
    private var segments: [Segment] = []
    private var strokeTool: ToolState?

    // MARK: Commands from the UI

    private var pendingClear = true
    private var pendingDry = false
    private var pendingUndo = false
    private var needsFullComposite = true
    private var needsPresent = true
    private var drawableSize = CGSize.zero

    // MARK: Undo

    /// Copy-on-write undo: when a stroke starts, a level opens; before any
    /// 16x16 tile is changed for the first time while that level is open,
    /// its current content is copied into the level. Undo copies those tiles
    /// back. Only touched tiles are copied, so pen-down costs nothing.
    private struct UndoLevel {
        var textures: [MTLTexture]
        var saved: [UInt8]   // per tile: 1 = pre-change content stored
        var wet: [UInt8]     // tiles that may have held water when it opened
    }
    private var undoStack: [UndoLevel] = []
    private var spareLevels: [UndoLevel] = []
    /// Each level owns full-size textures (~330 MB at 2732 x 2048) even
    /// though it only fills the tiles it needs, so keep this small.
    private let maxUndo = 2

    // MARK: - Setup

    init?(device: MTLDevice) {
        guard let q = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = q
        super.init()
        do {
            try buildPipelines()
        } catch {
            setupError = "Metal pipeline setup failed: \(error)"
            print(setupError!)
        }
        if device.readWriteTextureSupport != .tier2 {
            setupError = "This GPU lacks tier 2 read-write textures."
        }
    }

    private func buildPipelines() throws {
        guard let lib = device.makeDefaultLibrary() else {
            throw NSError(domain: "Splat", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "default.metallib not found"])
        }
        let names = ["k_paperInit", "k_pencil", "k_inkDeposit", "k_inkSim", "k_oilBrushLoad",
                     "k_oilBrush", "k_oilCanvas", "k_dryAll", "k_composite"]
        for n in names {
            guard let f = lib.makeFunction(name: n) else {
                throw NSError(domain: "Splat", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "missing kernel \(n)"])
            }
            let p = try device.makeComputePipelineState(function: f)
            if p.maxTotalThreadsPerThreadgroup < 256 {
                print("warning: \(n) allows only \(p.maxTotalThreadsPerThreadgroup) threads per threadgroup")
            }
            kernels[n] = p
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "v_display")
        d.fragmentFunction = lib.makeFunction(name: "f_display")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        displayPipeline = try device.makeRenderPipelineState(descriptor: d)
    }

    /// Creates the canvas the first time the view knows its screen.
    private func ensureCanvas(for view: MTKView) -> Bool {
        if canvasWidth > 0 { return true }
        var w = Int(view.drawableSize.width)
        var h = Int(view.drawableSize.height)
        if let screen = view.window?.windowScene?.screen {
            w = Int(screen.nativeBounds.width)
            h = Int(screen.nativeBounds.height)
        }
        guard w > 0, h > 0 else { return false }
        // Landscape canvas the size of the physical display.
        canvasWidth = max(w, h)
        canvasHeight = min(w, h)
        allocateCanvas()
        return true
    }

    private func makeTexture(_ format: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else {
            fatalError("Could not allocate a \(w)x\(h) \(format) texture")
        }
        return t
    }

    private func allocateCanvas() {
        let w = canvasWidth, h = canvasHeight
        paper = makeTexture(.rgba16Float, w, h)
        base = makeTexture(.rgba16Float, w, h)
        surf = makeTexture(.rgba16Float, w, h)
        oil = makeTexture(.rgba16Float, w, h)
        inkA = makeTexture(.rgba32Float, w, h)
        inkB = makeTexture(.rgba32Float, w, h)
        moistA = makeTexture(.r32Float, w, h)
        moistB = makeTexture(.r32Float, w, h)
        stain = makeTexture(.rgba32Float, w, h)
        display = makeTexture(.rgba8Unorm, w, h)
        let br = Int(SPLAT_BRUSH_RES)
        brushA = makeTexture(.rgba32Float, br, br)
        brushB = makeTexture(.rgba32Float, br, br)

        let tile = Int(SPLAT_TILE_SIZE)
        tilesX = (w + tile - 1) / tile
        tilesY = (h + tile - 1) / tile
        let n = tilesX * tilesY
        wetTiles = [UInt8](repeating: 0, count: n)
        recentTiles = [UInt8](repeating: 0, count: n)

        let dabBytes = MemoryLayout<SplatDab>.stride * Int(SPLAT_MAX_DABS)
        dabBuffers = []
        simListBuffers = []
        compositeListBuffers = []
        tileMaskBuffers = []
        wetFlagBuffers = []
        for _ in 0..<maxInFlight {
            dabBuffers.append(device.makeBuffer(length: dabBytes, options: .storageModeShared)!)
            simListBuffers.append(device.makeBuffer(length: n * 4, options: .storageModeShared)!)
            compositeListBuffers.append(device.makeBuffer(length: n * 4, options: .storageModeShared)!)
            tileMaskBuffers.append(device.makeBuffer(length: n, options: .storageModeShared)!)
            wetFlagBuffers.append(device.makeBuffer(length: n, options: .storageModeShared)!)
        }
        wetFlagsValid = [Bool](repeating: false, count: maxInFlight)
        pendingClear = true
    }

    // MARK: - UI commands

    func setSurface(_ s: SurfaceKind) {
        surface = s
        pendingClear = true
    }

    func clear() { pendingClear = true }
    func dryAll() { pendingDry = true }
    func undo() { pendingUndo = true }
    var canUndo: Bool { !undoStack.isEmpty }

    // MARK: - Input (main thread)

    func strokeBegan(_ s: StylusSample) {
        // Anything still queued belongs to the previous stroke.
        flushStrokeDabs()
        strokeTool = tool
        strokes.begin(s, config: BrushConfig(kind: tool.kind, radius: tool.radius, load: tool.load))
        segments.append(Segment(begins: true, tool: tool, dabs: []))
        flushStrokeDabs()
    }

    func strokeMoved(_ samples: [StylusSample]) {
        for s in samples { strokes.add(s) }
    }

    func strokeEnded(_ s: StylusSample?) {
        strokes.end(s)
        flushStrokeDabs()
        strokeTool = nil
    }

    private func flushStrokeDabs() {
        let d = strokes.drainDabs()
        guard !d.isEmpty else { return }
        if segments.isEmpty {
            segments.append(Segment(begins: false, tool: strokeTool ?? tool, dabs: d))
        } else {
            segments[segments.count - 1].dabs.append(contentsOf: d)
        }
    }

    /// View point (UIKit points) -> canvas pixel.
    func canvasPoint(fromViewPoint p: CGPoint, scale: CGFloat) -> SIMD2<Float> {
        let m = displayMapping()
        let x = (Float(p.x * scale) - m.offset.x) / m.scale
        let y = (Float(p.y * scale) - m.offset.y) / m.scale
        return SIMD2<Float>(x, y)
    }

    /// Canvas -> drawable mapping (aspect fit, centred).
    private func displayMapping() -> (scale: Float, offset: SIMD2<Float>) {
        let dw = Float(drawableSize.width), dh = Float(drawableSize.height)
        guard canvasWidth > 0, dw > 0, dh > 0 else { return (1, SIMD2<Float>(0, 0)) }
        let s = min(dw / Float(canvasWidth), dh / Float(canvasHeight))
        let off = SIMD2<Float>((dw - Float(canvasWidth) * s) * 0.5, (dh - Float(canvasHeight) * s) * 0.5)
        return (s, off)
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        drawableSize = size
        needsPresent = true
    }

    func draw(in view: MTKView) {
        guard setupError == nil else { return }
        if drawableSize == .zero { drawableSize = view.drawableSize }
        guard ensureCanvas(for: view) else { return }

        strokes.tick(now: CACurrentMediaTime())
        flushStrokeDabs()

        let hasDabs = segments.contains { !$0.dabs.isEmpty || $0.begins }
        let anyRecent = recentTiles.contains { $0 > 0 }
        let anyWet = wetTiles.contains { $0 > 0 }
        let anyFlagsInFlight = wetFlagsValid.contains(true)
        let work = pendingClear || pendingDry || pendingUndo || hasDabs || anyRecent || anyWet
            || anyFlagsInFlight || needsFullComposite || needsPresent
        guard work else { return }

        inFlight.wait()
        let fi = slot
        slot = (slot + 1) % maxInFlight

        // 1. What was wet when this slot last finished?
        harvestWetFlags(slot: fi)

        guard let cb = queue.makeCommandBuffer() else { inFlight.signal(); return }
        let sem = inFlight
        cb.addCompletedHandler { _ in sem.signal() }

        let frameSegments = segments
        segments.removeAll(keepingCapacity: true)
        var compositeTiles = [UInt8](repeating: 0, count: tilesX * tilesY)
        wetFlagsValid[fi] = false

        // 2. Undo bookkeeping (blits) before anything changes.
        if pendingUndo {
            pendingUndo = false
            undoLast(cb)
        }
        if pendingClear {
            spareLevels.append(contentsOf: undoStack)
            undoStack.removeAll()
        } else {
            saveTilesAboutToChange(frameSegments, cb: cb)
        }

        guard let enc = cb.makeComputeCommandEncoder() else { cb.commit(); return }

        if pendingClear {
            pendingClear = false
            encodeClear(enc)
            for i in wetTiles.indices { wetTiles[i] = 0; recentTiles[i] = 0 }
            for i in wetFlagsValid.indices { wetFlagsValid[i] = false }
            needsFullComposite = true
        }
        if pendingDry {
            pendingDry = false
            encodeDryAll(enc)
            for i in wetTiles.indices { wetTiles[i] = 0; recentTiles[i] = 0 }
            needsFullComposite = true
        }

        // 3. Tools.
        var dabOffset = 0
        for seg in frameSegments {
            encodeSegment(seg, enc: enc, slot: fi, dabOffset: &dabOffset, compositeTiles: &compositeTiles)
        }

        // 4. Ink simulation over the active tiles.
        let active = activeTileMask()
        let simCount = encodeInkSim(enc, slot: fi, active: active)
        if simCount > 0 { wetFlagsValid[fi] = true }
        for i in active.indices where active[i] != 0 { compositeTiles[i] = 1 }
        for i in recentTiles.indices where recentTiles[i] > 0 { recentTiles[i] -= 1 }

        // 5. Composite.
        var compositeCount = 0
        if needsFullComposite {
            needsFullComposite = false
            compositeCount = encodeComposite(enc, slot: fi, mask: nil)
        } else if compositeTiles.contains(where: { $0 != 0 }) {
            compositeCount = encodeComposite(enc, slot: fi, mask: compositeTiles)
        }
        enc.endEncoding()

        // 6. Present if anything changed on screen (kept pending until a
        //    drawable is actually available).
        if compositeCount > 0 { needsPresent = true }
        if needsPresent {
            if let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
               let pipe = displayPipeline,
               let re = cb.makeRenderCommandEncoder(descriptor: rpd) {
                let m = displayMapping()
                var du = SplatDisplayUniforms(canvasSize: SIMD2<Float>(Float(canvasWidth), Float(canvasHeight)),
                                              offset: m.offset, scale: m.scale,
                                              pad0: 0, pad1: 0, pad2: 0)
                re.setRenderPipelineState(pipe)
                re.setFragmentBytes(&du, length: MemoryLayout<SplatDisplayUniforms>.stride, index: 0)
                re.setFragmentTexture(display, index: 0)
                re.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                re.endEncoding()
                cb.present(drawable)
                needsPresent = false
            }
        }
        cb.commit()
    }

    // MARK: - Uniforms

    private func uniforms(tool t: ToolState? = nil) -> SplatUniforms {
        var u = SplatUniforms()
        u.canvasSize = SIMD2<Int32>(Int32(canvasWidth), Int32(canvasHeight))
        u.surfaceKind = Int32(surface.rawValue)
        u.time = Float(CACurrentMediaTime().truncatingRemainder(dividingBy: 10000))
        u.dt = 1.0 / 120.0
        u.pxPerMM = 264.0 / 25.4
        u.seed = 0
        let L = simd_normalize(SIMD3<Float>(-0.45, -0.55, 0.70))
        u.light = SIMD4<Float>(L, 0)
        u.surface = SplatDefaultSurface(Int32(surface.rawValue))
        u.tool = (t ?? tool).params
        return u
    }

    private func setUniforms(_ enc: MTLComputeCommandEncoder, _ u: SplatUniforms) {
        var u = u
        enc.setBytes(&u, length: MemoryLayout<SplatUniforms>.stride, index: Int(BUF_UNIFORMS))
    }

    private func dispatchRect(_ enc: MTLComputeCommandEncoder, _ name: String, width: Int, height: Int) {
        guard width > 0, height > 0, let p = kernels[name] else { return }
        enc.setComputePipelineState(p)
        // Register-heavy kernels (the spectral paint mixing) may allow fewer
        // than 256 threads per threadgroup; size the group from the pipeline.
        let w = max(p.threadExecutionWidth, 1)
        let h = max(1, min(16, p.maxTotalThreadsPerThreadgroup / w))
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    private func dispatchTiles(_ enc: MTLComputeCommandEncoder, _ name: String, count: Int) {
        guard count > 0, let p = kernels[name] else { return }
        enc.setComputePipelineState(p)
        enc.dispatchThreadgroups(MTLSize(width: count, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: Int(SPLAT_TILE_SIZE),
                                                                height: Int(SPLAT_TILE_SIZE), depth: 1))
    }

    // MARK: - Clear / dry

    private func encodeClear(_ enc: MTLComputeCommandEncoder) {
        setUniforms(enc, uniforms())
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(inkA, index: Int(TEX_INK_IN))
        enc.setTexture(inkB, index: Int(TEX_INK_OUT))
        enc.setTexture(moistA, index: Int(TEX_MOIST_IN))
        enc.setTexture(moistB, index: Int(TEX_MOIST_OUT))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        dispatchRect(enc, "k_paperInit", width: canvasWidth, height: canvasHeight)
    }

    private func encodeDryAll(_ enc: MTLComputeCommandEncoder) {
        setUniforms(enc, uniforms())
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(inkA, index: Int(TEX_INK_IN))
        enc.setTexture(inkB, index: Int(TEX_INK_OUT))
        enc.setTexture(moistA, index: Int(TEX_MOIST_IN))
        enc.setTexture(moistB, index: Int(TEX_MOIST_OUT))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        dispatchRect(enc, "k_dryAll", width: canvasWidth, height: canvasHeight)
    }

    // MARK: - Tools

    private struct PixelRect {
        var x0: Int, y0: Int, x1: Int, y1: Int
        var width: Int { x1 - x0 }
        var height: Int { y1 - y0 }
        var isEmpty: Bool { x1 <= x0 || y1 <= y0 }
    }

    private func rect(around dabs: ArraySlice<Dab>, reach: Float) -> PixelRect {
        var r = PixelRect(x0: Int.max, y0: Int.max, x1: Int.min, y1: Int.min)
        for d in dabs {
            r.x0 = min(r.x0, Int((d.pos.x - reach).rounded(.down)))
            r.y0 = min(r.y0, Int((d.pos.y - reach).rounded(.down)))
            r.x1 = max(r.x1, Int((d.pos.x + reach).rounded(.up)) + 1)
            r.y1 = max(r.y1, Int((d.pos.y + reach).rounded(.up)) + 1)
        }
        r.x0 = max(r.x0, 0)
        r.y0 = max(r.y0, 0)
        r.x1 = min(r.x1, canvasWidth)
        r.y1 = min(r.y1, canvasHeight)
        return r
    }

    private func markTiles(_ r: PixelRect, margin: Int, in mask: inout [UInt8], value: UInt8 = 1) {
        guard !r.isEmpty else { return }
        let t = Int(SPLAT_TILE_SIZE)
        let tx0 = max((r.x0 - margin) / t, 0)
        let ty0 = max((r.y0 - margin) / t, 0)
        let tx1 = min((r.x1 + margin - 1) / t, tilesX - 1)
        let ty1 = min((r.y1 + margin - 1) / t, tilesY - 1)
        guard tx0 <= tx1, ty0 <= ty1 else { return }
        for ty in ty0...ty1 {
            for tx in tx0...tx1 {
                let i = ty * tilesX + tx
                mask[i] = max(mask[i], value)
            }
        }
    }

    private func toSplat(_ d: Dab) -> SplatDab {
        var s = SplatDab()
        s.pos = d.pos
        s.dir = d.dir
        s.azimuth = d.azimuth
        s.pressure = d.pressure
        s.altitude = d.altitude
        s.dt = d.dt
        s.ds = d.ds
        s.speed = d.speed
        s.reservoir = d.reservoir
        s.seed = d.seed
        s.strokeTime = d.strokeTime
        return s
    }

    private func encodeSegment(_ seg: Segment, enc: MTLComputeCommandEncoder, slot fi: Int,
                               dabOffset: inout Int, compositeTiles: inout [UInt8]) {
        let t = seg.tool
        let reach = StrokeEngine.reach(for: BrushConfig(kind: t.kind, radius: t.radius, load: t.load))

        if t.kind == .oil && seg.begins {
            // Fresh, clean brush loaded with the current colour.
            var u = uniforms(tool: t)
            u.dab.seed = StrokeEngine.seed(for: .oil)
            setUniforms(enc, u)
            enc.setTexture(brushA, index: Int(TEX_BRUSH_OUT))
            dispatchRect(enc, "k_oilBrushLoad", width: Int(SPLAT_BRUSH_RES), height: Int(SPLAT_BRUSH_RES))
        }
        guard !seg.dabs.isEmpty else { return }

        switch t.kind {
        case .pencil, .ink:
            // Batched: all of this frame's dabs in one dispatch per chunk.
            let maxDabs = Int(SPLAT_MAX_DABS)
            var start = 0
            while start < seg.dabs.count {
                let room = maxDabs - dabOffset
                if room <= 0 { break }
                let end = min(seg.dabs.count, start + min(room, 512))
                let chunk = seg.dabs[start..<end]
                let ptr = dabBuffers[fi].contents().bindMemory(to: SplatDab.self, capacity: maxDabs)
                for (i, d) in chunk.enumerated() { ptr[dabOffset + i] = toSplat(d) }
                let r = rect(around: chunk, reach: reach)
                if !r.isEmpty {
                    var u = uniforms(tool: t)
                    u.rectOrigin = SIMD2<Int32>(Int32(r.x0), Int32(r.y0))
                    u.rectSize = SIMD2<Int32>(Int32(r.width), Int32(r.height))
                    u.dabCount = Int32(chunk.count)
                    setUniforms(enc, u)
                    enc.setBuffer(dabBuffers[fi], offset: dabOffset * MemoryLayout<SplatDab>.stride,
                                  index: Int(BUF_DABS))
                    enc.setTexture(paper, index: Int(TEX_PAPER))
                    if t.kind == .pencil {
                        enc.setTexture(oil, index: Int(TEX_OIL))
                        enc.setTexture(surf, index: Int(TEX_SURF))
                        dispatchRect(enc, "k_pencil", width: r.width, height: r.height)
                    } else {
                        enc.setTexture(inkA, index: Int(TEX_INK_IN))
                        dispatchRect(enc, "k_inkDeposit", width: r.width, height: r.height)
                        markTiles(r, margin: 0, in: &recentTiles, value: 4)
                    }
                    markTiles(r, margin: 2, in: &compositeTiles)
                }
                dabOffset += chunk.count
                start = end
            }

        case .oil:
            // Sequential: each dab trades paint with the result of the last.
            enc.setTexture(paper, index: Int(TEX_PAPER))
            enc.setTexture(base, index: Int(TEX_BASE))
            enc.setTexture(surf, index: Int(TEX_SURF))
            enc.setTexture(oil, index: Int(TEX_OIL))
            enc.setTexture(inkA, index: Int(TEX_INK_IN))
            enc.setTexture(stain, index: Int(TEX_STAIN))
            for d in seg.dabs {
                var u = uniforms(tool: t)
                u.dab = toSplat(d)
                let r = rect(around: [d][...], reach: reach)
                u.rectOrigin = SIMD2<Int32>(Int32(r.x0), Int32(r.y0))
                u.rectSize = SIMD2<Int32>(Int32(max(r.width, 0)), Int32(max(r.height, 0)))
                setUniforms(enc, u)

                enc.setTexture(brushA, index: Int(TEX_BRUSH_IN))
                enc.setTexture(brushB, index: Int(TEX_BRUSH_OUT))
                dispatchRect(enc, "k_oilBrush", width: Int(SPLAT_BRUSH_RES), height: Int(SPLAT_BRUSH_RES))
                if !r.isEmpty {
                    dispatchRect(enc, "k_oilCanvas", width: r.width, height: r.height)
                    markTiles(r, margin: 2, in: &compositeTiles)
                }
                let t = brushA
                brushA = brushB
                brushB = t
            }
        }
    }

    // MARK: - Ink simulation

    private func activeTileMask() -> [UInt8] {
        let n = tilesX * tilesY
        var seed = [UInt8](repeating: 0, count: n)
        var any = false
        for i in 0..<n where wetTiles[i] != 0 || recentTiles[i] != 0 {
            seed[i] = 1
            any = true
        }
        guard any else { return seed }
        var out = seed
        for ty in 0..<tilesY {
            for tx in 0..<tilesX where seed[ty * tilesX + tx] != 0 {
                for dy in -1...1 {
                    let y = ty + dy
                    if y < 0 || y >= tilesY { continue }
                    for dx in -1...1 {
                        let x = tx + dx
                        if x < 0 || x >= tilesX { continue }
                        out[y * tilesX + x] = 1
                    }
                }
            }
        }
        return out
    }

    private func harvestWetFlags(slot fi: Int) {
        let n = tilesX * tilesY
        guard n > 0 else { return }
        if wetFlagsValid[fi] {
            let p = wetFlagBuffers[fi].contents().bindMemory(to: UInt8.self, capacity: n)
            for i in 0..<n { wetTiles[i] = p[i] }
        } else {
            for i in 0..<n { wetTiles[i] = 0 }
        }
    }

    /// Returns the number of tiles simulated.
    private func encodeInkSim(_ enc: MTLComputeCommandEncoder, slot fi: Int, active: [UInt8]) -> Int {
        let n = tilesX * tilesY
        let list = simListBuffers[fi].contents().bindMemory(to: UInt32.self, capacity: n)
        let mask = tileMaskBuffers[fi].contents().bindMemory(to: UInt8.self, capacity: n)
        let flags = wetFlagBuffers[fi].contents().bindMemory(to: UInt8.self, capacity: n)
        var count = 0
        for ty in 0..<tilesY {
            for tx in 0..<tilesX {
                let i = ty * tilesX + tx
                mask[i] = active[i]
                flags[i] = 0
                if active[i] != 0 {
                    list[count] = UInt32(tx) | (UInt32(ty) << 16)
                    count += 1
                }
            }
        }
        guard count > 0 else { return 0 }

        var u = uniforms()
        u.tileCount = Int32(count)
        // Two substeps per 120 Hz frame; always an even number so the
        // authoritative state ends up back in inkA / moistA.
        let substeps = 2
        u.dt = (1.0 / 120.0) / Float(substeps)
        setUniforms(enc, u)
        enc.setBuffer(simListBuffers[fi], offset: 0, index: Int(BUF_TILES))
        enc.setBuffer(tileMaskBuffers[fi], offset: 0, index: Int(BUF_TILE_MASK))
        enc.setBuffer(wetFlagBuffers[fi], offset: 0, index: Int(BUF_WET_FLAGS))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        for s in 0..<substeps {
            let forward = s % 2 == 0
            enc.setTexture(forward ? inkA : inkB, index: Int(TEX_INK_IN))
            enc.setTexture(forward ? inkB : inkA, index: Int(TEX_INK_OUT))
            enc.setTexture(forward ? moistA : moistB, index: Int(TEX_MOIST_IN))
            enc.setTexture(forward ? moistB : moistA, index: Int(TEX_MOIST_OUT))
            dispatchTiles(enc, "k_inkSim", count: count)
        }
        return count
    }

    // MARK: - Composite

    private func encodeComposite(_ enc: MTLComputeCommandEncoder, slot fi: Int, mask: [UInt8]?) -> Int {
        let n = tilesX * tilesY
        let list = compositeListBuffers[fi].contents().bindMemory(to: UInt32.self, capacity: n)
        var count = 0
        for ty in 0..<tilesY {
            for tx in 0..<tilesX {
                let i = ty * tilesX + tx
                if mask == nil || mask![i] != 0 {
                    list[count] = UInt32(tx) | (UInt32(ty) << 16)
                    count += 1
                }
            }
        }
        guard count > 0 else { return 0 }
        var u = uniforms()
        u.tileCount = Int32(count)
        setUniforms(enc, u)
        enc.setBuffer(compositeListBuffers[fi], offset: 0, index: Int(BUF_TILES))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(inkA, index: Int(TEX_INK_IN))
        enc.setTexture(moistA, index: Int(TEX_MOIST_IN))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        enc.setTexture(display, index: Int(TEX_DISPLAY))
        dispatchTiles(enc, "k_composite", count: count)
        return count
    }

    // MARK: - Undo

    private var undoTextures: [MTLTexture] { [base, surf, oil, inkA, moistA, stain] }

    private func openUndoLevel() {
        var level: UndoLevel
        if undoStack.count >= maxUndo {
            level = undoStack.removeFirst()
        } else if let spare = spareLevels.popLast() {
            level = spare
        } else {
            level = UndoLevel(textures: undoTextures.map { makeTexture($0.pixelFormat, $0.width, $0.height) },
                              saved: [], wet: [])
        }
        level.saved = [UInt8](repeating: 0, count: tilesX * tilesY)
        var wet = wetTiles
        for i in wet.indices where recentTiles[i] != 0 { wet[i] = 1 }
        level.wet = wet
        undoStack.append(level)
    }

    /// Saves the tiles this frame's dabs, dry command and ink simulation are
    /// about to modify, opening a new level where a stroke begins.
    private func saveTilesAboutToChange(_ frameSegments: [Segment], cb: MTLCommandBuffer) {
        let n = tilesX * tilesY
        for seg in frameSegments {
            if seg.begins { openUndoLevel() }
            guard !seg.dabs.isEmpty else { continue }
            let t = seg.tool
            let reach = StrokeEngine.reach(for: BrushConfig(kind: t.kind, radius: t.radius, load: t.load))
            let r = rect(around: seg.dabs[...], reach: reach)
            var touched = [UInt8](repeating: 0, count: n)
            markTiles(r, margin: 0, in: &touched)
            if t.kind == .ink {
                // The simulation must cover the new ink this very frame.
                markTiles(r, margin: 0, in: &recentTiles, value: 4)
            }
            saveTiles(touched, cb: cb)
        }
        if pendingDry {
            openUndoLevel()
            saveTiles([UInt8](repeating: 1, count: n), cb: cb)
        }
        saveTiles(activeTileMask(), cb: cb)
    }

    private struct TileRun {
        var x: Int, y: Int, w: Int, h: Int
    }

    /// Horizontal runs of tiles selected by `pick`, in pixels.
    private func runs(where pick: (Int) -> Bool) -> [TileRun] {
        let t = Int(SPLAT_TILE_SIZE)
        var out: [TileRun] = []
        for ty in 0..<tilesY {
            var tx = 0
            while tx < tilesX {
                if pick(ty * tilesX + tx) {
                    let start = tx
                    while tx < tilesX && pick(ty * tilesX + tx) { tx += 1 }
                    let x0 = start * t, y0 = ty * t
                    out.append(TileRun(x: x0, y: y0, w: min((tx - start) * t, canvasWidth - x0),
                                       h: min(t, canvasHeight - y0)))
                } else {
                    tx += 1
                }
            }
        }
        return out
    }

    private func copy(_ runs: [TileRun], from src: [MTLTexture], to dst: [MTLTexture], cb: MTLCommandBuffer) {
        guard !runs.isEmpty, let blit = cb.makeBlitCommandEncoder() else { return }
        for (s, d) in zip(src, dst) {
            for r in runs {
                let o = MTLOrigin(x: r.x, y: r.y, z: 0)
                blit.copy(from: s, sourceSlice: 0, sourceLevel: 0, sourceOrigin: o,
                          sourceSize: MTLSize(width: r.w, height: r.h, depth: 1),
                          to: d, destinationSlice: 0, destinationLevel: 0, destinationOrigin: o)
            }
        }
        blit.endEncoding()
    }

    /// Copy-on-write into the open level.
    private func saveTiles(_ tiles: [UInt8], cb: MTLCommandBuffer) {
        guard var level = undoStack.popLast() else { return }
        let todo = runs(where: { tiles[$0] != 0 && level.saved[$0] == 0 })
        for i in tiles.indices where tiles[i] != 0 { level.saved[i] = 1 }
        copy(todo, from: undoTextures, to: level.textures, cb: cb)
        undoStack.append(level)
    }

    private func undoLast(_ cb: MTLCommandBuffer) {
        guard let level = undoStack.popLast() else { return }
        copy(runs(where: { level.saved[$0] != 0 }), from: level.textures, to: undoTextures, cb: cb)
        spareLevels.append(level)
        // Restored ink may be wet: simulate it until the GPU reports back.
        for i in recentTiles.indices where level.saved[i] != 0 || level.wet[i] != 0 {
            recentTiles[i] = 4
        }
        for i in wetFlagsValid.indices { wetFlagsValid[i] = false }
        needsFullComposite = true
    }
}
