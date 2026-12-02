// CanvasSnapshot.swift
//
// A drawing's canvas as it was left: every layer of the 64 px blocks that
// may hold marks, and the coarse ink fields (water, fibre moisture, the
// stir). Saved beside the drawing's strokes so it opens as it was instead
// of being redrawn stroke by stroke. `modified` and `eventCount` name the
// version of the strokes it shows; a drawing whose strokes changed since
// is redrawn as before.
//
// File layout (little-endian): the header fields in the order below, the
// block, water-soluble-tile and paint-tile lists (u32 count, then u32
// indices), then the payload: each block's layers (Renderer.undoLayers,
// full-size blocks, as the undo levels hold them), then cWater and cField (rows padded to 256 bytes).

import Foundation

struct CanvasSnapshot {
    static let magic: UInt32 = 0x434C_5053   // "SPLC"
    static let version: UInt32 = 1

    var modified: Double
    var eventCount: Int
    var width: Int
    var height: Int
    var blockSize: Int
    /// Bytes per pixel, all layers of a block together.
    var layerBytes: Int
    var coarseW: Int
    var coarseH: Int
    /// The paper as it was (after any change of paper).
    var surface: Int
    /// Ink was still wet or the fibres damp: the restored tiles resume drying.
    var wet: Bool
    var blocks: [UInt32]
    var solubleTiles: [UInt32]
    var oilTiles: [UInt32]
    var payload: Data

    var blockBytes: Int { layerBytes * blockSize * blockSize }
    /// Coarse rows are padded to 256 bytes (buffer-texture copies).
    static func coarseRowBytes(_ coarseW: Int) -> Int { (coarseW * 8 + 255) / 256 * 256 }
    var coarseBytes: Int { Self.coarseRowBytes(coarseW) * coarseH }
    var expectedPayload: Int { blocks.count * blockBytes + 2 * coarseBytes }

    /// Shows this version of the document's strokes, at its canvas size.
    func matches(_ doc: StrokeDocument) -> Bool {
        let c = doc.canvasSize
        return abs(modified - doc.modified.timeIntervalSince1970) < 0.0005 && eventCount == doc.events.count &&
            width == c.width && height == c.height && payload.count == expectedPayload
    }

    func encoded() -> Data {
        var d = header()
        d.append(payload)
        return d
    }

    /// Everything before the payload (`encoded` is this and the payload),
    /// so a large canvas can be written out without being copied whole.
    func header() -> Data {
        var d = Data()
        d.reserveCapacity(96 + 4 * (blocks.count + solubleTiles.count + oilTiles.count))
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func i32(_ v: Int) { u32(UInt32(bitPattern: Int32(clamping: v))) }
        func list(_ l: [UInt32]) { u32(UInt32(l.count)); for v in l { u32(v) } }
        u32(Self.magic); u32(Self.version)
        withUnsafeBytes(of: modified.bitPattern.littleEndian) { d.append(contentsOf: $0) }
        i32(eventCount); i32(width); i32(height); i32(blockSize); i32(layerBytes)
        i32(coarseW); i32(coarseH); i32(surface); u32(wet ? 1 : 0)
        list(blocks); list(solubleTiles); list(oilTiles)
        return d
    }

    static func decode(_ data: Data) -> CanvasSnapshot? {
        var at = data.startIndex
        func u32() -> UInt32? {
            guard data.endIndex - at >= 4 else { return nil }
            var v: UInt32 = 0
            for i in 0..<4 { v |= UInt32(data[at + i]) << (8 * UInt32(i)) }
            at += 4
            return v
        }
        func i32() -> Int? { u32().map { Int(Int32(bitPattern: $0)) } }
        func list(limit: Int) -> [UInt32]? {
            guard let n = u32(), Int(n) <= limit, data.endIndex - at >= Int(n) * 4 else { return nil }
            var l: [UInt32] = []
            l.reserveCapacity(Int(n))
            for _ in 0..<n { guard let v = u32() else { return nil }; l.append(v) }
            return l
        }
        guard u32() == magic, let v = u32(), v == version, let lo = u32(), let hi = u32() else { return nil }
        let modified = Double(bitPattern: UInt64(lo) | UInt64(hi) << 32)
        guard let events = i32(), let w = i32(), let h = i32(), let bs = i32(), let lb = i32(),
              let cw = i32(), let ch = i32(), let surface = i32(), let wet = u32(),
              w > 0, h > 0, bs > 0, lb > 0, cw > 0, ch > 0 else { return nil }
        let maxBlocks = ((w + bs - 1) / bs) * ((h + bs - 1) / bs)
        let maxTiles = (w / 4 + 1) * (h / 4 + 1)
        guard let blocks = list(limit: maxBlocks), let soluble = list(limit: maxTiles),
              let oil = list(limit: maxTiles) else { return nil }
        let s = CanvasSnapshot(modified: modified, eventCount: events, width: w, height: h, blockSize: bs,
                               layerBytes: lb, coarseW: cw, coarseH: ch, surface: surface, wet: wet != 0,
                               blocks: blocks, solubleTiles: soluble, oilTiles: oil,
                               payload: data[at..<data.endIndex])   // shares the bytes, no copy
        return s.payload.count == s.expectedPayload ? s : nil
    }
}
