// Exercise command ordering, sparse snapshots and ping-pong textures through
// the same Renderer used on iPad. Compare the composited RGBA pixels exactly.
import AppKit
import ImageIO
import MetalKit

guard let device = MTLCreateSystemDefaultDevice(), device.readWriteTextureSupport == .tier2 else {
    print("Offscreen renderer execution skipped: this host has no tier-2 Metal device.")
    exit(0)
}
let queue = device.makeCommandQueue()!
let library = try device.makeLibrary(URL: URL(fileURLWithPath: CommandLine.arguments[1]))
let renderer = Renderer(device: device, commandQueue: queue, library: library)!
precondition(renderer.setupError == nil, renderer.setupError ?? "")
let view = MTKView(frame: .zero, device: device)
view.isPaused = true
view.autoResizeDrawable = false
let width = 151, height = 77  // partial 16px tiles and partial 64px undo blocks
view.drawableSize = CGSize(width: width, height: height)
let rowBytes = (width * 4 + 255) / 256 * 256
let pixels = device.makeBuffer(length: rowBytes * height, options: .storageModeShared)!
var clock = 1000.0

func image(after seconds: Double = 0) -> [UInt8] {
    clock += seconds
    renderer.draw(in: view, at: clock)
    // Flowing ink recomposites at 30 Hz; show the latest state before reading.
    if renderer.hasDeferredComposite { renderer.draw(in: view, at: clock) }
    let cb = queue.makeCommandBuffer()!
    let blit = cb.makeBlitCommandEncoder()!
    blit.copy(from: renderer.display, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
              sourceSize: MTLSize(width: width, height: height, depth: 1), to: pixels, destinationOffset: 0,
              destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * height)
    blit.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    precondition(cb.status == .completed, "Metal readback failed")
    let p = pixels.contents().assumingMemoryBound(to: UInt8.self)
    var data: [UInt8] = []
    for y in 0..<height { data += UnsafeBufferPointer(start: p + y * rowBytes, count: width * 4) }
    return data
}

func stroke(_ tool: ToolKind, _ a: SIMD2<Float>, _ b: SIMD2<Float>) {
    renderer.tool = ToolState(kind: tool, radius: tool == .pencil ? 5 : 9, load: 1,
                              water: 0.8, color: SIMD3(0.02, 0.08, 0.25))
    func point(_ i: Int) -> StylusSample {
        StylusSample(position: a + (b - a) * Float(i) / 24, force: 0.45, altitude: 1.4,
                     azimuth: SIMD2(1, 0), timestamp: clock - Double(24 - i) / 240)
    }
    renderer.strokeBegan(point(0))
    for i in 1..<24 { renderer.strokeMoved(point(i)) }
    renderer.strokeEnded(point(24))
}

func first() { stroke(.pencil, SIMD2(12, 6), SIMD2(105, 54)) }
func second() { stroke(.pencil, SIMD2(115, 4), SIMD2(10, 71)) }

let paper = image()
first()
let a = image()
precondition(a != paper, "first stroke produced no mark")
renderer.clear()
first()
second()
let both = image()
precondition(both != a && both != paper)
renderer.undo()
precondition(image() == a, "undo B failed to preserve A from the same frame")
renderer.undo()
precondition(image() == paper, "second undo failed to restore paper")

stroke(.ink, SIMD2(22, 33), SIMD2(149, 60))
let atLift = image()
let wet = image(after: 1.0 / 60)
precondition(wet != atLift, "wet stroke did not move after lift")
second()
_ = image()
for _ in 0..<5 { _ = image(after: 1.0 / 60) }
renderer.undo()
precondition(image() == wet, "undo lost wet ink or its dry stain")

stroke(.oil, SIMD2(140, 42), SIMD2(73, 55))
let mixed = image()
renderer.dryAll()
precondition(image() != mixed, "Dry failed to bake mixed wet media")
renderer.undo()
precondition(image() == mixed, "undo Dry failed to restore mixed media")
renderer.undo()
precondition(image() == wet, "undo oil failed to restore the underlying wash")

// The paper changes under the marks and can change back.
renderer.dryAll()
let dried = image()
renderer.setSurface(.graph)
let graphMarks = image()
precondition(graphMarks != dried, "surface change did not change the paper")
renderer.setSurface(.flat)
precondition(image() == dried, "switching the paper back changed the marks")
renderer.setSurface(.graph)
renderer.clear()
let graph = image()
precondition(graph != paper && graph != graphMarks)
first()
renderer.clear()
precondition(image() == graph, "clear must follow queued drawing")
renderer.undo()
precondition(image(after: 1.0 / 30) == graph, "stale feedback revived a cleared stroke")
// Deliver a large graphite scribble before a single refresh. Only the last
// segment reaches the bottom-right region, after the former 4096-dab cap.
renderer.tool = ToolState(kind: .pencil, radius: 1.2, load: 1, color: SIMD3(repeating: 0))
func burstPoint(_ x: Float, _ y: Float, _ tick: Int) -> StylusSample {
    StylusSample(position: SIMD2(x, y), force: 0.62, altitude: 1.5,
                 azimuth: SIMD2(1, 0), timestamp: clock + Double(tick) / 240)
}
renderer.strokeBegan(burstPoint(8, 9, 0))
for i in 1...40 {
    renderer.strokeMoved(burstPoint(i.isMultiple(of: 2) ? 8 : 100, 9, i))
}
renderer.strokeEnded(burstPoint(148, 73, 41))
let burst = image(after: 41.0 / 240)
var tailVisible = false
for y in 67..<75 {
    for x in 134..<149 {
        let i = 4 * (y * width + x)
        if Int(graph[i]) - Int(burst[i]) > 40 { tailVisible = true }
    }
}
precondition(tailVisible, "batched GPU input lost the end of a long pencil stroke")
// Export: the empty canvas is fully transparent; a pencil mark is not.
func exported(transparent: Bool) -> Data? {
    var result: Data?
    var done = false
    renderer.export(transparent: transparent) { result = $0; done = true }
    _ = image()
    while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    return result
}
func alphaRange(_ png: Data) -> (min: UInt8, max: UInt8) {
    guard let source = CGImageSourceCreateWithData(png as CFData, nil),
          let img = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8,
                              bytesPerRow: img.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let data = ctx.data else { preconditionFailure("exported PNG did not decode") }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    let p = data.assumingMemoryBound(to: UInt8.self)
    var lo: UInt8 = 255, hi: UInt8 = 0
    for i in 0..<(img.width * img.height) { lo = min(lo, p[4 * i + 3]); hi = max(hi, p[4 * i + 3]) }
    return (lo, hi)
}
renderer.clear()
guard let blank = exported(transparent: true) else { preconditionFailure("PNG export failed") }
precondition(alphaRange(blank).max == 0, "transparent export of an empty canvas is not transparent")
precondition(exported(transparent: false) != nil, "JPEG export failed")
first()
guard let marked = exported(transparent: true) else { preconditionFailure("PNG export failed") }
precondition(alphaRange(marked).max > 200, "pencil missing from the transparent export")
renderer.clear()

print("Offscreen renderer passed on \(device.name): same-frame strokes, two undos, drying wet ink and oil, paper changes under existing marks, a long input burst and export.")
