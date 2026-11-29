// GPU cost of scripted Pencil strokes through the iPad Renderer, offscreen.
//
// Every frame is a 120 Hz display refresh carrying two 240 Hz Pencil
// samples. The benchmark waits for each frame's GPU work before the next,
// so the reported GPU time is the cost of that frame alone. Absolute
// numbers depend on the GPU (CI uses Apple's paravirtual device); compare
// runs on the same machine.
import AppKit
import MetalKit

guard let device = MTLCreateSystemDefaultDevice(), device.readWriteTextureSupport == .tier2 else {
    print("Benchmark skipped: this host has no tier-2 Metal device.")
    exit(0)
}
let queue = device.makeCommandQueue()!
let library = try device.makeLibrary(URL: URL(fileURLWithPath: CommandLine.arguments[1]))
let canvas = CGSize(width: 2732, height: 2048)   // 12.9" iPad Pro, native pixels

struct StrokeSpec {
    var tool: ToolKind
    var radius: Float
    var water: Float = 0
    var load: Float = 1
    var color = SIMD3<Float>(0.02, 0.03, 0.10)
    var from: SIMD2<Float>
    var to: SIMD2<Float>
    var seconds: Double
    var wobble: Float = 0
}

enum Step {
    case stroke(StrokeSpec)
    case wait(Double)
}

struct Phase {
    var gpu: [Double] = []
    var cpu: [Double] = []
    var simTiles: [Int] = []
    var compositeTiles: [Int] = []
}

final class Bench {
    let renderer: Renderer
    let view: MTKView
    let queue: MTLCommandQueue
    var clock = 1000.0
    var painting = Phase(), drying = Phase()
    private var lastGPU = 0.0

    init(surface: SurfaceKind, device: MTLDevice, queue: MTLCommandQueue, library: MTLLibrary) {
        self.queue = queue
        view = MTKView(frame: .zero, device: device)
        renderer = Renderer(device: device, commandQueue: queue, library: library)!
        precondition(renderer.setupError == nil, renderer.setupError ?? "")
        renderer.offscreen = true
        view.isPaused = true
        view.autoResizeDrawable = false
        view.drawableSize = canvas
        renderer.willCommit = { [unowned self] cb in
            cb.addCompletedHandler { done in self.lastGPU = (done.gpuEndTime - done.gpuStartTime) * 1000 }
        }
        renderer.setSurface(surface)
        frame(.none)
    }

    enum Bucket { case none, painting, drying }

    /// One display refresh; returns after its GPU work has completed.
    func frame(_ bucket: Bucket) {
        lastGPU = 0
        let start = CACurrentMediaTime()
        renderer.draw(in: view, at: clock)
        let cpu = (CACurrentMediaTime() - start) * 1000
        let fence = queue.makeCommandBuffer()!
        fence.commit()
        fence.waitUntilCompleted()
        func record(_ phase: inout Phase) {
            phase.gpu.append(lastGPU)
            phase.cpu.append(cpu)
            phase.simTiles.append(renderer.lastSimulatedTiles)
            phase.compositeTiles.append(renderer.lastCompositedTiles)
        }
        switch bucket {
        case .none: break
        case .painting: record(&painting)
        case .drying: record(&drying)
        }
        clock += 1.0 / 120
    }

    func run(_ steps: [Step]) {
        for step in steps {
            switch step {
            case .wait(let seconds):
                for _ in 0..<Int(seconds * 120) { frame(.drying) }
            case .stroke(let s):
                renderer.tool = ToolState(kind: s.tool, radius: s.radius, load: s.load, water: s.water, color: s.color)
                let samples = max(2, Int(s.seconds * 240))
                func sample(_ i: Int) -> StylusSample {
                    let t = Float(i) / Float(samples)
                    var p = s.from + (s.to - s.from) * t
                    let d = s.to - s.from
                    let n = SIMD2<Float>(-d.y, d.x) / max((d.x * d.x + d.y * d.y).squareRoot(), 1)
                    p += n * (s.wobble * sin(t * 6.283 * 1.5))
                    let pressure = 0.35 + 0.55 * sin(Float.pi * t)
                    let force = 0.66 * Float(pow(Double(pressure), 1 / 0.8))
                    return StylusSample(position: p, force: force, altitude: 1.2,
                                        azimuth: SIMD2(0.7071, 0.7071), timestamp: clock + Double(i) / 240)
                }
                renderer.strokeBegan(sample(0))
                var i = 1
                while i <= samples {
                    // Two Pencil samples arrive before each refresh.
                    let end = min(i + 1, samples)
                    for k in i...end where k < samples { renderer.strokeMoved(sample(k)) }
                    if end == samples { renderer.strokeEnded(sample(samples)) }
                    clock = sample(end).timestamp
                    frame(.painting)
                    i = end + 1
                }
            }
        }
    }
}

func report(_ name: String, _ phase: Phase) {
    guard !phase.gpu.isEmpty else { return }
    let g = phase.gpu.sorted()
    func pct(_ p: Double) -> Double { g[min(g.count - 1, Int(p * Double(g.count)))] }
    let over = phase.gpu.filter { $0 > 8.33 }.count
    let cpu = phase.cpu.reduce(0, +) / Double(phase.cpu.count)
    let sim = Double(phase.simTiles.reduce(0, +)) / Double(phase.simTiles.count)
    let comp = Double(phase.compositeTiles.reduce(0, +)) / Double(phase.compositeTiles.count)
    let total = phase.gpu.reduce(0, +)
    print(String(format: "  %-9@ %5d frames | GPU ms p50 %6.2f  p95 %6.2f  max %7.2f  total %8.1f | >8.3ms %4d | CPU %5.2f ms | tiles sim %7.0f  comp %7.0f",
                 name as NSString, phase.gpu.count, pct(0.5), pct(0.95), g.last!, total, over, cpu, sim, comp))
}

func scenario(_ name: String, surface: SurfaceKind, _ steps: [Step]) {
    let b = Bench(surface: surface, device: device, queue: queue, library: library)
    b.run(steps)
    print("\(name) (\(surface)):")
    report("painting", b.painting)
    report("drying", b.drying)
}

let W = Float(canvas.width), H = Float(canvas.height)

// Broad wet washes zig-zagging down the sheet, then drying.
var washes: [Step] = []
for row in 0..<8 {
    let y = 180 + Float(row) * 230
    let leftToRight = row % 2 == 0
    washes.append(.stroke(StrokeSpec(tool: .ink, radius: 36, water: 0.7,
                                     from: SIMD2(leftToRight ? 150 : W - 150, y),
                                     to: SIMD2(leftToRight ? W - 150 : 150, y + 60),
                                     seconds: 0.7, wobble: 40)))
    washes.append(.wait(0.15))
}
washes.append(.wait(6))

// Handwriting-sized ink lines.
var lines: [Step] = []
for i in 0..<30 {
    let x = 200 + Float(i % 10) * 240, y = 300 + Float(i / 10) * 500
    lines.append(.stroke(StrokeSpec(tool: .ink, radius: 6, water: 0.15,
                                    from: SIMD2(x, y), to: SIMD2(x + 180, y + 260), seconds: 0.35, wobble: 30)))
    lines.append(.wait(0.1))
}
lines.append(.wait(4))

var pencil: [Step] = []
for i in 0..<30 {
    let y = 120 + Float(i) * 60
    pencil.append(.stroke(StrokeSpec(tool: .pencil, radius: 4, from: SIMD2(200, y), to: SIMD2(W - 200, y + 40), seconds: 0.4)))
}

var oil: [Step] = []
for i in 0..<8 {
    let y = 250 + Float(i) * 220
    oil.append(.stroke(StrokeSpec(tool: .oil, radius: 40, color: SIMD3(0.8, 0.3, 0.05),
                                  from: SIMD2(300, y), to: SIMD2(W - 300, y + 80), seconds: 0.8, wobble: 30)))
}

print("Splat GPU benchmark on \(device.name), canvas \(Int(canvas.width)) x \(Int(canvas.height))")
scenario("Ink washes", surface: .watercolor, washes)
scenario("Ink lines", surface: .flat, lines)
scenario("Pencil", surface: .flat, pencil)
scenario("Oil", surface: .flat, oil)
