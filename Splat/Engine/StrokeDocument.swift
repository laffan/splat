// StrokeDocument.swift
//
// A drawing kept as the strokes that made it, in reference units, so it can
// be redrawn at any canvas resolution (Resize) or for any region (Crop,
// New). Pure Swift: no UIKit or Metal, so the harness can test it on Linux.
//
// Reference units: pixels at 264 ppi (the iPad Pro display), the density at
// which the paint physics is tuned. A canvas renders a document at `scale`
// canvas pixels per reference pixel: stroke positions and brush sizes.
// Separately, `density` is the canvas's pixels per reference pixel of the
// paper itself: paper grain, and everything physical (ink flow distances,
// hair spacing, graphite tooth) follows it (SplatSurfaceParams.resScale).
// A resize changes both together. A crop magnifies the strokes (scale)
// but keeps the paper at the canvas's density, so the strokes are drawn
// larger on the same paper rather than the paper being enlarged.

import Foundation

/// Tool settings of a recorded stroke. Sizes are in reference pixels.
public struct RecordedTool {
    public var kind: ToolKind
    public var radius: Float
    public var load: Float
    public var water: Float
    public var presence: Float
    /// Oil: 0 = soft paint that levels smooth .. 1 = stiff impasto.
    public var paintDensity: Float
    /// Linear-light RGB.
    public var color: SIMD3<Float>
    /// The stroke's brush form (bristle clumps, hair pattern, nib shape).
    public var seed: Float
    /// Sponge outline: 0 = roughly round, 1 = roughly square, 2 = torn.
    public var shape: Float

    public init(kind: ToolKind, radius: Float, load: Float, water: Float, presence: Float,
                paintDensity: Float = 0.5, color: SIMD3<Float>, seed: Float, shape: Float = 0) {
        self.kind = kind
        self.radius = radius
        self.load = load
        self.water = water
        self.presence = presence
        self.paintDensity = paintDensity
        self.color = color
        self.seed = seed
        self.shape = shape
    }
}

/// Stylus samples in reference pixels; timestamps in document seconds.
public struct RecordedStroke {
    public var tool: RecordedTool
    public var samples: [StylusSample]
    /// Set when the stroke is a part of a longer one: the brush starts
    /// with the load and travel it had at the first sample.
    public var resume: StrokeResume?

    public init(tool: RecordedTool, samples: [StylusSample], resume: StrokeResume? = nil) {
        self.tool = tool
        self.samples = samples
        self.resume = resume
    }
}

public enum DocumentEvent {
    case stroke(RecordedStroke)
    case dry(time: Double)
    case surface(kind: Int, time: Double)
    /// How long a typical ink stroke stays wet from here on, in seconds
    /// (nil: the paper's natural drying).
    case dryTime(seconds: Float?, time: Double)

    /// Document time at which the event starts.
    public var time: Double {
        switch self {
        case .stroke(let s): return s.samples.first?.timestamp ?? 0
        case .dry(let t): return t
        case .surface(_, let t): return t
        case .dryTime(_, let t): return t
        }
    }
}

public final class StrokeDocument {
    /// Size in reference pixels.
    public var size: SIMD2<Float>
    /// Where this document sits on the (unbounded) sheet of paper, in
    /// reference pixels. Cropping moves it, so the paper grain stays put.
    public var paperOrigin: SIMD2<Float>
    /// Paper at the start of the document (later changes are events).
    public var surface: Int
    /// Dry time at the start of the document (later changes are events).
    public var dryTime: Float?
    /// Dry time after the last change.
    public var currentDryTime: Float? {
        for e in events.reversed() { if case .dryTime(let s, _) = e { return s } }
        return dryTime
    }
    /// Canvas pixels per reference pixel when rendered: stroke geometry.
    public private(set) var scale: Float
    /// Canvas pixels per reference pixel of paper: paper grain and the
    /// physical scale of the paint. Equal to `scale` unless cropped.
    public private(set) var density: Float
    /// How much larger the strokes are drawn than on the paper they were
    /// made on (1 except after a magnifying crop).
    public var magnification: Float { scale / density }
    public var name: String
    /// Document time when it was last shown (a redraw catches up to it).
    public var elapsed: Double = 0

    public private(set) var events: [DocumentEvent] = []
    private var ids: [Int] = []
    private var nextID = 0
    // Events Undo can still remove, most recent last (the renderer keeps
    // two undo levels: a stroke or a Dry each).
    private var undoable: [Int] = []
    public static let undoLevels = 2
    private var openStroke: Int?

    public init(name: String, size: SIMD2<Float>, scale: Float, surface: Int,
                paperOrigin: SIMD2<Float> = SIMD2<Float>(0, 0), density: Float? = nil) {
        self.name = name
        self.size = size
        self.scale = scale
        self.density = density ?? scale
        self.surface = surface
        self.paperOrigin = paperOrigin
    }

    /// Render at a new scale (Resize): the paper's density changes with it,
    /// so the result looks the same, with more or fewer pixels.
    public func setScale(_ s: Float) {
        density *= s / scale
        scale = s
    }

    /// Canvas size in pixels at the document's scale.
    public var canvasSize: (width: Int, height: Int) {
        StrokeDocument.canvasSize(size: size, scale: scale)
    }

    public static func canvasSize(size: SIMD2<Float>, scale: Float) -> (width: Int, height: Int) {
        (max(1, Int((size.x * scale).rounded())), max(1, Int((size.y * scale).rounded())))
    }

    public var isEmpty: Bool { events.isEmpty }
    public var duration: Double {
        events.reduce(0) { t, e in
            if case .stroke(let s) = e { return max(t, s.samples.last?.timestamp ?? 0) }
            return max(t, e.time)
        }
    }

    // MARK: Recording (reference pixels, document seconds)

    private func append(_ e: DocumentEvent, undoable isUndoable: Bool) {
        events.append(e)
        ids.append(nextID)
        if isUndoable {
            undoable.append(nextID)
            if undoable.count > StrokeDocument.undoLevels { undoable.removeFirst() }
        }
        nextID += 1
    }

    public func beginStroke(tool: RecordedTool, sample: StylusSample) {
        endStroke()
        append(.stroke(RecordedStroke(tool: tool, samples: [sample])), undoable: true)
        openStroke = events.count - 1
    }

    public func addSample(_ sample: StylusSample) {
        guard let i = openStroke, case .stroke(var s) = events[i] else { return }
        s.samples.append(sample)
        events[i] = .stroke(s)
    }

    public func endStroke() { openStroke = nil }

    public func recordDry(time: Double) {
        endStroke()
        append(.dry(time: time), undoable: true)
    }

    public func recordSurface(_ kind: Int, time: Double) {
        endStroke()
        append(.surface(kind: kind, time: time), undoable: false)
    }

    public func recordDryTime(_ seconds: Float?, time: Double) {
        endStroke()
        append(.dryTime(seconds: seconds, time: time), undoable: false)
    }

    /// Mirrors the renderer's Undo: removes the latest stroke or Dry that
    /// is still within the undo levels.
    public func undo() {
        endStroke()
        guard let id = undoable.popLast(), let i = ids.firstIndex(of: id) else { return }
        events.remove(at: i)
        ids.remove(at: i)
    }

    public func clear() {
        dryTime = currentDryTime
        events.removeAll()
        ids.removeAll()
        undoable.removeAll()
        openStroke = nil
    }

    /// After a redraw the renderer's undo levels hold the last strokes or
    /// Dry of the replay; make Undo here match them.
    public func resetUndoToEnd() {
        undoable = []
        for (i, e) in events.enumerated().reversed() {
            switch e {
            case .surface, .dryTime: continue
            default: break
            }
            undoable.insert(ids[i], at: 0)
            if undoable.count == StrokeDocument.undoLevels { break }
        }
    }

    // MARK: New resolutions and regions

    /// Same document redrawn so that it fits `width` x `height` canvas
    /// pixels, keeping its aspect ratio (the tighter side wins).
    public func scaleToFit(width: Int, height: Int) -> Float {
        min(Float(width) / size.x, Float(height) / size.y)
    }

    /// A document showing only `rect` (reference pixels, in this document's
    /// frame) whose long edge is rendered at `longEdge` canvas pixels.
    /// The paper keeps the density it has on a canvas of `longEdge` pixels
    /// for this whole document, so only the strokes are magnified.
    ///
    /// `onlyInside` (faster): each stroke keeps just the stretches that
    /// pass near the region, resumed with the brush load and travel they
    /// had there; strokes that never come near are left out. Paint or ink
    /// carried in from far outside the region is then missing. Otherwise
    /// every stroke is redrawn whole.
    public func cropped(origin: SIMD2<Float>, size cropSize: SIMD2<Float>, longEdge: Int,
                        name: String, onlyInside: Bool = true) -> StrokeDocument {
        let s = Float(longEdge) / max(cropSize.x, cropSize.y)
        let fullLong = Float(max(canvasSize.width, canvasSize.height))
        let doc = StrokeDocument(name: name, size: cropSize, scale: s, surface: surface,
                                 paperOrigin: paperOrigin + origin,
                                 density: density * Float(longEdge) / fullLong)
        doc.dryTime = dryTime
        for e in events {
            switch e {
            case .stroke(let stroke):
                let parts = onlyInside ? StrokeDocument.parts(of: stroke, near: origin, size: cropSize)
                                       : [stroke]
                for var part in parts {
                    for i in part.samples.indices { part.samples[i].position -= origin }
                    doc.append(.stroke(part), undoable: false)
                }
            case .dry, .surface, .dryTime:
                doc.append(e, undoable: false)
            }
        }
        doc.resetUndoToEnd()
        return doc
    }

    /// The stretches of `stroke` within reach of a region: runs of samples
    /// inside it (plus a margin for the brush and a little ink flow), each
    /// with one sample before and after so it enters and leaves along its
    /// path. A stretch that does not start at the stroke's beginning resumes
    /// with the brush load and travel the whole stroke had there.
    static func parts(of stroke: RecordedStroke, near origin: SIMD2<Float>,
                      size: SIMD2<Float>) -> [RecordedStroke] {
        let margin = stroke.tool.radius * 3 + 40
        let lo = origin - margin, hi = origin + size + margin
        let samples = stroke.samples
        func near(_ p: StylusSample) -> Bool {
            p.position.x > lo.x && p.position.y > lo.y && p.position.x < hi.x && p.position.y < hi.y
        }
        var runs: [ClosedRange<Int>] = []
        var start: Int?
        for i in samples.indices {
            if near(samples[i]) {
                if start == nil { start = i }
            } else if let s0 = start {
                runs.append(s0...(i - 1))
                start = nil
            }
        }
        if let s0 = start { runs.append(s0...(samples.count - 1)) }
        guard !runs.isEmpty else { return [] }
        if runs.count == 1 && runs[0] == samples.indices.lowerBound...(samples.count - 1) { return [stroke] }

        // Brush state along the stroke, from the same stroke engine the
        // renderer uses (load drains with distance and, for ink, time).
        let engine = StrokeEngine()
        let config = BrushConfig(kind: stroke.tool.kind, radius: stroke.tool.radius,
                                 load: stroke.tool.kind == .ink ? max(stroke.tool.load, stroke.tool.water) : stroke.tool.load,
                                 seed: stroke.tool.seed, resume: stroke.resume,
                                 neverDry: stroke.tool.kind == .ink && stroke.tool.load >= StrokeEngine.fullInkLoad)
        var state: [StrokeResume] = []
        engine.begin(samples[0], config: config)
        state.append(StrokeResume(reservoir: engine.currentReservoir, travel: engine.currentTravel))
        for p in samples.dropFirst() {
            engine.add(p)
            _ = engine.drainDabs()
            state.append(StrokeResume(reservoir: engine.currentReservoir, travel: engine.currentTravel))
        }
        return runs.map { run in
            let a = max(run.lowerBound - 1, 0), b = min(run.upperBound + 1, samples.count - 1)
            return RecordedStroke(tool: stroke.tool, samples: Array(samples[a...b]),
                                  resume: a == 0 ? stroke.resume : state[a])
        }
    }
}
