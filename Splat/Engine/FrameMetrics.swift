// Opt-in device measurements. Set SPLAT_PROFILE=1 in the Xcode Run scheme.
import Foundation
import Metal
import QuartzCore

final class FrameMetrics {
    static func configured() -> FrameMetrics? {
        ProcessInfo.processInfo.environment["SPLAT_PROFILE"] == "1" ? FrameMetrics() : nil
    }

    // Pen-down times follow edits on the main thread until a drawable is
    // presented. Timing aggregation runs off the input and Metal callbacks.
    var touchdowns: [Double] = []
    private let queue = DispatchQueue(label: "org.splatpaint.frame-metrics")
    private var cpu: [Double] = [], gpu: [Double] = [], firstMark: [Double] = []
    private var busy = 0, peakBytes = 0
    private var reportPending = false

    func missedSlot() {
        queue.async { self.busy += 1 }
    }

    func presenting(_ drawable: MTLDrawable) {
        guard !touchdowns.isEmpty else { return }
        let times = touchdowns
        touchdowns.removeAll()
        drawable.addPresentedHandler { presented in
            let time = presented.presentedTime
            guard time > 0 else { return }
            self.queue.async {
                for start in times where time >= start {
                    self.firstMark.append((time - start) * 1000)
                }
                self.scheduleReport()
            }
        }
    }

    func encoded(_ cb: MTLCommandBuffer, since start: Double, bytes: Int) {
        let encodeTime = (CACurrentMediaTime() - start) * 1000
        cb.addCompletedHandler { completed in
            let gpuTime = (completed.gpuEndTime - completed.gpuStartTime) * 1000
            self.queue.async {
                self.cpu.append(encodeTime)
                if gpuTime > 0 { self.gpu.append(gpuTime) }
                self.peakBytes = max(self.peakBytes, bytes)
                self.scheduleReport()
            }
        }
    }

    private func scheduleReport() {
        guard !reportPending else { return }
        reportPending = true
        queue.asyncAfter(deadline: .now() + 1) {
            func percentiles(_ values: [Double]) -> String {
                guard !values.isEmpty else { return "n/a" }
                let sorted = values.sorted()
                func percentile(_ p: Double) -> Double { sorted[Int(ceil(p * Double(sorted.count))) - 1] }
                return String(format: "%.2f/%.2f ms", percentile(0.5), percentile(0.95))
            }
            print("Splat profile | \(self.cpu.count) submissions | p50/p95 CPU encode \(percentiles(self.cpu))" +
                  " | GPU \(percentiles(self.gpu)) | first mark \(percentiles(self.firstMark)) (\(self.firstMark.count) touches)" +
                  " | GPU-busy refreshes \(self.busy) | peak Metal allocation \(self.peakBytes / 1048576) MiB")
            self.cpu.removeAll(keepingCapacity: true)
            self.gpu.removeAll(keepingCapacity: true)
            self.firstMark.removeAll(keepingCapacity: true)
            self.busy = 0
            self.peakBytes = 0
            self.reportPending = false
        }
    }
}
