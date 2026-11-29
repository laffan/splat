// Renderer.swift
//
// Owns the canvas textures and schedules the Metal kernels in Kernels.metal.
//
// Dabs can be presented on every display refresh. Water advances at 60 Hz
// over wet tiles and a one-tile halo. At most two submissions are in flight,
// each with at most four one-pixel transport steps, within the 16px halo.
// The GPU reports wet tiles in dispatch order when a frame slot is reused.

import Metal
import MetalKit
import QuartzCore
#if canImport(UIKit)
import UIKit
#endif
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

    // Hooks for the offscreen checks and benchmarks in harness/.
    /// Called with each command buffer just before it is committed.
    var willCommit: ((MTLCommandBuffer) -> Void)?
    /// Never acquire a drawable (no window to present into).
    var offscreen = false
    /// Work scheduled by the last submission, in 16 x 16 tiles.
    private(set) var lastSimulatedTiles = 0
    private(set) var lastCompositedTiles = 0

    // MARK: Metal objects

    let device: MTLDevice
    private let metrics = FrameMetrics.configured()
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
    private(set) var display: MTLTexture!
    private var brushA: MTLTexture!
    private var brushB: MTLTexture!

    private var grid: CanvasTiles!
    private var wet: WetRegion!
    private var oilTiles = TileSet(capacity: 0)
    private var blockGrid: CanvasTiles!
    private var pendingBlocks = TileSet(capacity: 0)
    private var dirty = TileSet(capacity: 0)
    private var dabBins = DabBins(capacity: 0)

    // Two submissions keep the GPU fed without queueing a third refresh
    // of brush latency. The main thread never waits for a busy slot.
    private static let frameSlots = 2
    private let inFlight = DispatchSemaphore(value: Renderer.frameSlots)
    private var slot = 0
    private var lastSimTime: Double?
    private var simListBuffers: [MTLBuffer] = []
    private var compositeListBuffers: [MTLBuffer] = []
    private var wetFlagBuffers: [MTLBuffer] = []

    // MARK: Strokes

    let strokes = StrokeEngine()

    private struct Segment {
        var touchdown: Double?
        var begins: Bool { touchdown != nil }
        var tool: ToolState
        var dabs: [Dab]
    }
    private var strokeTool: ToolState?
    private var touchdown: Double?

    // Keep UI commands and stroke boundaries ordered even when they arrive
    // between the same two GPU submissions.
    private enum Edit {
        case stroke(Segment)
        case clear(SurfaceKind?)
        case dry
        case undo
    }
    private var edits: [Edit] = [.clear(.flat)]
    private var needsFullComposite = true
    private var needsPresent = true
    private var drawableSize = CGSize.zero

    // MARK: Undo

    // Allocate undo storage on the first write to each 64px square.
    // Width is a multiple of 64 so all texture-to-buffer rows are 256-byte aligned.
    private let undoBlockSize = 64
    private struct UndoLevel {
        var blocks: [MTLBuffer?]
        var saved: [Int] = []
    }
    private var undoStack: [UndoLevel] = []
    private let maxUndo = 2

    // MARK: - Setup

    init?(device: MTLDevice, commandQueue: MTLCommandQueue? = nil, library: MTLLibrary? = nil) {
        guard let q = commandQueue ?? device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = q
        super.init()
        do {
            try buildPipelines(library ?? device.makeDefaultLibrary())
        } catch {
            setupError = "Metal pipeline setup failed: \(error)"
            print(setupError!)
        }
        if device.readWriteTextureSupport != .tier2 {
            setupError = "This GPU lacks tier 2 read-write textures."
        }
    }

    private func buildPipelines(_ library: MTLLibrary?) throws {
        guard let lib = library else {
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
        #if canImport(UIKit)
        if let screen = view.window?.windowScene?.screen {
            w = Int(screen.nativeBounds.width)
            h = Int(screen.nativeBounds.height)
        }
        #endif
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

        grid = CanvasTiles(width: w, height: h, side: Int(SPLAT_TILE_SIZE))
        let n = grid.count
        wet = WetRegion(grid: grid, slots: Self.frameSlots)
        oilTiles = TileSet(capacity: n)
        blockGrid = CanvasTiles(width: w, height: h, side: undoBlockSize)
        pendingBlocks = TileSet(capacity: blockGrid.count)
        dirty = TileSet(capacity: n)
        dabBins = DabBins(capacity: n)
        for _ in 0..<Self.frameSlots {
            simListBuffers.append(device.makeBuffer(length: n * 4, options: .storageModeShared)!)
            compositeListBuffers.append(device.makeBuffer(length: n * 8, options: .storageModeShared)!)
            wetFlagBuffers.append(device.makeBuffer(length: n, options: .storageModeShared)!)
        }
    }

    // MARK: - UI commands

    private func enqueue(_ command: Edit) {
        if strokes.isActive { strokeEnded(nil) }
        edits.append(command)
    }

    func setSurface(_ s: SurfaceKind) { enqueue(.clear(s)) }
    func clear() { enqueue(.clear(nil)) }
    func dryAll() { enqueue(.dry) }
    func undo() { enqueue(.undo) }

    // MARK: - Input (main thread)

    func strokeBegan(_ s: StylusSample) {
        if strokes.isActive { strokeEnded(nil) }
        strokeTool = tool
        touchdown = s.timestamp
        strokes.begin(s, config: BrushConfig(kind: tool.kind, radius: tool.radius, load: tool.load))
    }

    func strokeMoved(_ s: StylusSample) { strokes.add(s) }

    func strokeEnded(_ s: StylusSample?) {
        strokes.end(s)
        flushStrokeDabs()
        strokeTool = nil
    }

    private func flushStrokeDabs() {
        guard let tool = strokeTool, strokes.hasPendingDabs else { return }
        edits.append(.stroke(Segment(touchdown: touchdown, tool: tool, dabs: strokes.drainDabs())))
        touchdown = nil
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
        draw(in: view, at: CACurrentMediaTime())
    }

    func draw(in view: MTKView, at now: Double) {
        let encodeStart = metrics == nil ? 0 : CACurrentMediaTime()
        guard setupError == nil else { return }
        if drawableSize == .zero { drawableSize = view.drawableSize }
        guard ensureCanvas(for: view) else { return }

        strokes.tick(now: now)
        let simDue = simulationDue(at: now)
        guard !edits.isEmpty || strokes.hasPendingDabs || needsPresent || needsFullComposite ||
                (wet.hasWater ? simDue : wet.awaitingFeedback) else { return }

        guard inFlight.wait(timeout: .now()) == .success else { metrics?.missedSlot(); return }
        guard let cb = queue.makeCommandBuffer() else { inFlight.signal(); return }
        let fi = slot
        slot = (slot + 1) % Self.frameSlots
        wet.collect(slot: fi, flags: wetFlagBuffers[fi].contents().assumingMemoryBound(to: UInt8.self))
        let sem = inFlight
        cb.addCompletedHandler { _ in sem.signal() }

        flushStrokeDabs()
        dirty.clear()
        lastCompositedTiles = 0
        var compute: MTLComputeCommandEncoder?
        func encoder() -> MTLComputeCommandEncoder {
            if let existing = compute { return existing }
            let next = cb.makeComputeCommandEncoder()!
            compute = next
            return next
        }

        for edit in edits {
            switch edit {
            case .undo:
                metrics?.touchdowns.removeAll()
                compute?.endEncoding()
                compute = nil
                undoLast(cb)
            case .clear(let next):
                metrics?.touchdowns.removeAll()
                if let next = next { surface = next }
                undoStack.removeAll()
                encodeClear(encoder())
                wet.reset()
                oilTiles.clear()
                lastSimTime = nil
                needsFullComposite = true
            case .dry:
                // Dry writes only possible wet oil/ink (including fibre
                // moisture). Snapshot and bake the same domain.
                for tile in wet.activeTiles() { oilTiles.insert(tile) }
                let tiles = oilTiles.indices
                if !tiles.isEmpty {
                    openUndoLevel()
                    markBlocks(for: tiles)
                    saveBlocks(cb: cb, compute: &compute)
                    encodeDryAll(encoder(), tiles: tiles)
                    for tile in tiles { grid.addHalo(around: tile, to: &dirty) }
                }
                wet.reset()
                oilTiles.clear()
                lastSimTime = nil
            case .stroke(let segment):
                if let start = segment.touchdown {
                    openUndoLevel()
                    metrics?.touchdowns.append(start)
                }
                pendingBlocks.clear()
                for d in segment.dabs {
                    let r = grid.contact(d, kind: segment.tool.kind, radius: segment.tool.radius)
                    blockGrid.forEachTile(r) { pendingBlocks.insert($0) }
                }
                saveBlocks(cb: cb, compute: &compute)
                encodeSegment(segment, enc: encoder())
            }
        }
        edits.removeAll(keepingCapacity: true)

        var simulated: [Int] = []
        if wet.hasWater {
            if let previous = lastSimTime, simulationDue(at: now) {
                simulated = wet.beginStep(slot: fi)
                markBlocks(for: simulated)
                saveBlocks(cb: cb, compute: &compute)
                encodeInkSim(encoder(), slot: fi, tiles: simulated, elapsed: now - previous)
                lastSimTime = now
            } else if lastSimTime == nil {
                // Show the fresh deposit immediately. Start its clock at lift
                // or touchdown even if the dry canvas has been idle for hours.
                lastSimTime = now
            }
        } else {
            lastSimTime = nil
        }

        if needsFullComposite || !dirty.indices.isEmpty || !simulated.isEmpty {
            encodeComposite(encoder(), slot: fi, full: needsFullComposite, simulated: simulated)
            needsFullComposite = false
            needsPresent = true
        }
        compute?.endEncoding()

        // Present when dirty. Retry on the next refresh if the drawable is unavailable.
        if needsPresent && !offscreen {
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
                metrics?.presenting(drawable)
                cb.present(drawable)
                needsPresent = false
            }
        }
        metrics?.encoded(cb, since: encodeStart, bytes: device.currentAllocatedSize)
        lastSimulatedTiles = simulated.count
        willCommit?(cb)
        cb.commit()
    }

    // MARK: - Uniforms

    private func uniforms(tool t: ToolState? = nil) -> SplatUniforms {
        var u = SplatUniforms()
        u.canvasSize = SIMD2<Int32>(Int32(canvasWidth), Int32(canvasHeight))
        u.surfaceKind = Int32(surface.rawValue)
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

    private func encodeDryAll(_ enc: MTLComputeCommandEncoder, tiles: [Int]) {
        setUniforms(enc, uniforms())
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(inkA, index: Int(TEX_INK_IN))
        enc.setTexture(inkB, index: Int(TEX_INK_OUT))
        enc.setTexture(moistA, index: Int(TEX_MOIST_IN))
        enc.setTexture(moistB, index: Int(TEX_MOIST_OUT))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        upload(tiles.map { grid.packed($0) }, to: enc, index: Int(BUF_TILES))
        dispatchTiles(enc, "k_dryAll", count: tiles.count)
    }

    // MARK: - Tools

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

    private func encodeSegment(_ seg: Segment, enc: MTLComputeCommandEncoder) {
        let t = seg.tool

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
            encodeDabTiles(seg, enc: enc)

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
                let r = grid.contact(d, kind: t.kind, radius: t.radius)
                u.rectOrigin = SIMD2<Int32>(Int32(r.x0), Int32(r.y0))
                u.rectSize = SIMD2<Int32>(Int32(max(r.width, 0)), Int32(max(r.height, 0)))
                setUniforms(enc, u)

                enc.setTexture(brushA, index: Int(TEX_BRUSH_IN))
                enc.setTexture(brushB, index: Int(TEX_BRUSH_OUT))
                dispatchRect(enc, "k_oilBrush", width: Int(SPLAT_BRUSH_RES), height: Int(SPLAT_BRUSH_RES))
                if !r.isEmpty {
                    dispatchRect(enc, "k_oilCanvas", width: r.width, height: r.height)
                    grid.forEachTile(r) { oilTiles.insert($0) }
                    grid.forEachTile(r, margin: 1) { dirty.insert($0) }
                }
                let t = brushA
                brushA = brushB
                brushB = t
            }
        }
    }

    private func encodeDabTiles(_ seg: Segment, enc: MTLComputeCommandEncoder) {
        let t = seg.tool
        let isInk = t.kind == .ink
        setUniforms(enc, uniforms(tool: t))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        if isInk {
            enc.setTexture(inkA, index: Int(TEX_INK_IN))
        } else {
            enc.setTexture(oil, index: Int(TEX_OIL))
            enc.setTexture(surf, index: Int(TEX_SURF))
        }

        var dabs: [SplatDab] = []
        var bins: [SIMD2<UInt32>] = []
        // Each bit selects one dab for this 16x16 tile. The shader visits
        // set bits from low to high so wet deposition sees earlier dabs.
        let batchSize = UInt32.bitWidth
        for start in stride(from: 0, to: seg.dabs.count, by: batchSize) {
            dabs.removeAll(keepingCapacity: true)
            bins.removeAll(keepingCapacity: true)
            for d in seg.dabs[start..<min(start + batchSize, seg.dabs.count)] {
                let bit = UInt32(1) << dabs.count
                let r = grid.contact(d, kind: t.kind, radius: t.radius)
                dabs.append(toSplat(d))
                grid.forEachTile(r) { dabBins.insert(tile: $0, bit: bit) }
                grid.forEachTile(r, margin: 1) { dirty.insert($0) }
            }
            dabBins.drain { tile, mask in
                bins.append(SIMD2<UInt32>(grid.packed(tile), mask))
                if isInk { wet.mark(tile) }
            }
            guard !bins.isEmpty else { continue }
            upload(dabs, to: enc, index: Int(BUF_DABS))
            upload(bins, to: enc, index: Int(BUF_TILES))
            dispatchTiles(enc, isInk ? "k_inkDeposit" : "k_pencil", count: bins.count)
        }
    }

    // Small arguments are copied into the encoder. A long sweep or a
    // canvas-wide Dry can exceed Metal's 4 KiB inline argument limit.
    private func upload<T>(_ values: [T], to enc: MTLComputeCommandEncoder, index: Int) {
        values.withUnsafeBytes { bytes in
            if bytes.count <= 4096 {
                enc.setBytes(bytes.baseAddress!, length: bytes.count, index: index)
            } else {
                let buffer = device.makeBuffer(length: bytes.count, options: .storageModeShared)!
                buffer.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
                enc.setBuffer(buffer, offset: 0, index: index)
            }
        }
    }

    // MARK: - Ink simulation

    private func simulationDue(at now: Double) -> Bool {
        guard let last = lastSimTime else { return true }
        return SplatInkAdvance(now - last).count > 0
    }

    private func encodeInkSim(_ enc: MTLComputeCommandEncoder, slot fi: Int, tiles: [Int], elapsed: Double) {
        let count = tiles.count
        guard count > 0 else { return }
        let list = simListBuffers[fi].contents().assumingMemoryBound(to: UInt32.self)
        for (i, tile) in tiles.enumerated() { list[i] = grid.packed(tile) }

        let step = SplatInkAdvance(elapsed)
        var u = uniforms()
        u.tileCount = Int32(count)
        u.dt = step.dt
        enc.setBuffer(simListBuffers[fi], offset: 0, index: Int(BUF_TILES))
        enc.setBuffer(wetFlagBuffers[fi], offset: 0, index: Int(BUF_WET_FLAGS))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        for pass in 0..<step.count {
            u.flags = pass
            setUniforms(enc, u)
            enc.setTexture(inkA, index: Int(TEX_INK_IN))
            enc.setTexture(inkB, index: Int(TEX_INK_OUT))
            enc.setTexture(moistA, index: Int(TEX_MOIST_IN))
            enc.setTexture(moistB, index: Int(TEX_MOIST_OUT))
            dispatchTiles(enc, "k_inkSim", count: count)
            swap(&inkA, &inkB)
            swap(&moistA, &moistB)
        }
    }

    // MARK: - Composite

    private func encodeComposite(_ enc: MTLComputeCommandEncoder, slot fi: Int, full: Bool, simulated: [Int]) {
        let list = compositeListBuffers[fi].contents().assumingMemoryBound(to: SIMD2<UInt32>.self)
        var count = full ? grid.count : dirty.indices.count
        for i in 0..<count {
            list[i] = SIMD2(grid.packed(full ? i : dirty.indices[i]), 0)
        }
        if !full {
            for (i, tile) in simulated.enumerated() where !dirty.contains(tile) {
                // A dry halo tile can skip compositing once the solver has
                // checked it. Direct edits always composite unconditionally.
                list[count] = SIMD2(grid.packed(tile), UInt32(i + 1))
                count += 1
            }
        }
        lastCompositedTiles = count
        var u = uniforms()
        u.tileCount = Int32(count)
        setUniforms(enc, u)
        enc.setBuffer(compositeListBuffers[fi], offset: 0, index: Int(BUF_TILES))
        enc.setBuffer(wetFlagBuffers[fi], offset: 0, index: Int(BUF_WET_FLAGS))
        enc.setTexture(paper, index: Int(TEX_PAPER))
        enc.setTexture(base, index: Int(TEX_BASE))
        enc.setTexture(surf, index: Int(TEX_SURF))
        enc.setTexture(oil, index: Int(TEX_OIL))
        enc.setTexture(inkA, index: Int(TEX_INK_IN))
        enc.setTexture(moistA, index: Int(TEX_MOIST_IN))
        enc.setTexture(stain, index: Int(TEX_STAIN))
        enc.setTexture(display, index: Int(TEX_DISPLAY))
        dispatchTiles(enc, "k_composite", count: count)
    }

    // MARK: - Undo

    // Bytes per pixel and order match the private canvas textures above.
    private var undoLayers: [(texture: MTLTexture, bytes: Int)] {
        [(base, 8), (surf, 8), (oil, 8), (inkA, 16), (moistA, 4), (stain, 16)]
    }

    private func markBlocks(for tiles: [Int]) {
        pendingBlocks.clear()
        let ratio = undoBlockSize / grid.side
        for i in tiles {
            let x = (i % grid.columns) / ratio, y = (i / grid.columns) / ratio
            pendingBlocks.insert(y * blockGrid.columns + x)
        }
    }

    private func openUndoLevel() {
        if undoStack.count >= maxUndo { undoStack.removeFirst() }
        undoStack.append(UndoLevel(blocks: Array(repeating: nil, count: blockGrid.count)))
    }

    private func saveBlocks(cb: MTLCommandBuffer, compute: inout MTLComputeCommandEncoder?) {
        guard !undoStack.isEmpty else { return }
        let level = undoStack.count - 1
        var blit: MTLBlitCommandEncoder?
        let layers = undoLayers
        for block in pendingBlocks.indices where undoStack[level].blocks[block] == nil {
            if blit == nil {
                compute?.endEncoding()
                compute = nil
                blit = cb.makeBlitCommandEncoder()!
            }
            let size = blockRegion(block).size
            let bytes = layers.reduce(0) { $0 + $1.bytes } * undoBlockSize * size.height
            guard let buffer = device.makeBuffer(length: bytes, options: .storageModePrivate) else {
                // An incomplete snapshot cannot be restored safely.
                undoStack.removeAll()
                break
            }
            undoStack[level].saved.append(block)
            undoStack[level].blocks[block] = buffer
            transferBlock(block, buffer: buffer, layers: layers, blit: blit!, restore: false)
        }
        blit?.endEncoding()
    }

    private func blockRegion(_ block: Int) -> (origin: MTLOrigin, size: MTLSize) {
        let x = (block % blockGrid.columns) * undoBlockSize
        let y = (block / blockGrid.columns) * undoBlockSize
        return (MTLOrigin(x: x, y: y, z: 0),
                MTLSize(width: min(undoBlockSize, canvasWidth - x),
                        height: min(undoBlockSize, canvasHeight - y), depth: 1))
    }

    private func transferBlock(_ block: Int, buffer: MTLBuffer, layers: [(texture: MTLTexture, bytes: Int)],
                               blit: MTLBlitCommandEncoder, restore: Bool) {
        let region = blockRegion(block)
        var offset = 0
        for layer in layers {
            let stride = undoBlockSize * layer.bytes
            let bytes = stride * region.size.height
            if restore {
                blit.copy(from: buffer, sourceOffset: offset, sourceBytesPerRow: stride, sourceBytesPerImage: bytes,
                          sourceSize: region.size, to: layer.texture, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: region.origin)
            } else {
                blit.copy(from: layer.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: region.origin,
                          sourceSize: region.size, to: buffer, destinationOffset: offset,
                          destinationBytesPerRow: stride, destinationBytesPerImage: bytes)
            }
            offset += bytes
        }
    }

    private func undoLast(_ cb: MTLCommandBuffer) {
        guard let level = undoStack.popLast() else { return }
        let layers = undoLayers
        let blit = cb.makeBlitCommandEncoder()!
        for block in level.saved {
            transferBlock(block, buffer: level.blocks[block]!, layers: layers, blit: blit, restore: true)
            // Restored blocks may contain wet oil or an earlier ink state.
            // Seed them until fresh feedback arrives and repaint the lighting halo.
            let region = blockRegion(block)
            let rect = PixelRect(x0: region.origin.x, y0: region.origin.y,
                                 x1: region.origin.x + region.size.width, y1: region.origin.y + region.size.height)
            grid.forEachTile(rect) { wet.mark($0); oilTiles.insert($0) }
            grid.forEachTile(rect, margin: 1) { dirty.insert($0) }
        }
        blit.endEncoding()
    }
}
