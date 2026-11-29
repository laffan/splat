// StrokeDocument.swift
//
// A drawing kept as the strokes that made it, in reference units, so it can
// be redrawn at any canvas resolution (Resize) or for any region (Crop,
// New). Pure Swift: no UIKit or Metal, so the harness can test it on Linux.
//
// Reference units: pixels at 264 ppi (the iPad Pro display), the density at
// which the paint physics is tuned. A canvas renders a document at `scale`
// canvas pixels per reference pixel; brush sizes, paper grain and ink flow
// all scale with it (see SplatSurfaceParams.resScale).

import Foundation

/// Tool settings of a recorded stroke. Sizes are in reference pixels.
public struct RecordedTool {
    public var kind: ToolKind
    public var radius: Float
    public var load: Float
    public var water: Float
    public var presence: Float
    /// Linear-light RGB.
    public var color: SIMD3<Float>
    /// The stroke's brush form (bristle clumps, hair pattern, nib shape).
    public var seed: Float

    public init(kind: ToolKind, radius: Float, load: Float, water: Float, presence: Float,
                color: SIMD3<Float>, seed: Float) {
        self.kind = kind
        self.radius = radius
        self.load = load
        self.water = water
        self.presence = presence
        self.color = color
        self.seed = seed
    }
}

/// Stylus samples in reference pixels; timestamps in document seconds.
public struct RecordedStroke {
    public var tool: RecordedTool
    public var samples: [StylusSample]
}

public enum DocumentEvent {
    case stroke(RecordedStroke)
    case dry(time: Double)
    case surface(kind: Int, time: Double)

    /// Document time at which the event starts.
    public var time: Double {
        switch self {
        case .stroke(let s): return s.samples.first?.timestamp ?? 0
        case .dry(let t): return t
        case .surface(_, let t): return t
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
    /// Canvas pixels per reference pixel when rendered.
    public var scale: Float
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
                paperOrigin: SIMD2<Float> = SIMD2<Float>(0, 0)) {
        self.name = name
        self.size = size
        self.scale = scale
        self.surface = surface
        self.paperOrigin = paperOrigin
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

    /// Mirrors the renderer's Undo: removes the latest stroke or Dry that
    /// is still within the undo levels.
    public func undo() {
        endStroke()
        guard let id = undoable.popLast(), let i = ids.firstIndex(of: id) else { return }
        events.remove(at: i)
        ids.remove(at: i)
    }

    public func clear() {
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
            if case .surface = e { continue }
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
    /// Strokes that cannot reach the region are left out.
    public func cropped(origin: SIMD2<Float>, size cropSize: SIMD2<Float>, longEdge: Int,
                        name: String) -> StrokeDocument {
        let s = Float(longEdge) / max(cropSize.x, cropSize.y)
        let doc = StrokeDocument(name: name, size: cropSize, scale: s, surface: surface,
                                 paperOrigin: paperOrigin + origin)
        let lo = origin, hi = origin + cropSize
        for e in events {
            switch e {
            case .stroke(var stroke):
                // Margin: brush reach plus ink that can flow a little way.
                let margin = stroke.tool.radius * 3 + 40
                let inside = stroke.samples.contains { p in
                    p.position.x > lo.x - margin && p.position.y > lo.y - margin &&
                        p.position.x < hi.x + margin && p.position.y < hi.y + margin
                }
                guard inside else { continue }
                for i in stroke.samples.indices { stroke.samples[i].position -= origin }
                doc.append(.stroke(stroke), undoable: false)
            case .dry, .surface:
                doc.append(e, undoable: false)
            }
        }
        doc.resetUndoToEnd()
        return doc
    }
}
