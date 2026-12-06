// LayeredScrap.swift
//
// A layered scrap: a scrap made from a Photoshop file, the one kind of
// drawing with layers. Its layers are listed top first, as Photoshop's
// Layers panel lists them, and may sit in folders. Each layer is a
// drawing of its own (strokes, canvas, kept like a notebook's pages and
// hidden from the desk); the scrap itself is an empty drawing that the
// desk shows, with a thumbnail of all the layers. Only the open layer is
// on the canvas; the others are pictures (each layer's transparent
// export, kept beside it as <layer id>.layer.png), shown under and over
// it (Renderer.setLayers) and written into exports.
//
// PSDFile below turns a .psd into rows of layers and back, through
// PSDCodec.c.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One row of a layered scrap's list: a layer (its marks are the drawing
/// `id`) or a folder of rows.
struct LayerNode: Codable, Equatable {
    var id: UUID
    var name: String
    var isFolder: Bool
    var hidden: Bool = false
    /// 0...1. A folder's opacity applies to everything in it.
    var opacity: Float = 1
    /// A folder's rows show in the list.
    var expanded: Bool = true
    /// A folder's rows, top first.
    var children: [LayerNode] = []
}

/// Where a row sits: in a folder (nil: at the top level), at an index of
/// its rows (top first).
struct LayerSlot: Equatable {
    var folder: UUID?
    var index: Int
}

/// A layered scrap's layers (<scrap id>.layers, JSON).
struct LayerStack: Codable {
    /// The scrap: the desk's entry (name, size, the thumbnail of every layer).
    var id: UUID
    /// Pixels of the picture (the PSD's size), at the scrap's scale 1.
    var width: Int
    var height: Int
    /// Top first.
    var rows: [LayerNode]
    /// The layer last open, which the scrap opens to.
    var current: UUID?
    var modified: Date
    /// Each layer's drawing as its picture was last written (the drawing's
    /// modified date then): a picture older than its drawing is written
    /// again once the layer is open.
    var pictureOf: [UUID: Date] = [:]

    // MARK: Reading the tree

    /// Every layer (not folders), top first.
    var layerIDs: [UUID] {
        var out: [UUID] = []
        func walk(_ rows: [LayerNode]) {
            for r in rows {
                if r.isFolder { walk(r.children) } else { out.append(r.id) }
            }
        }
        walk(rows)
        return out
    }

    func node(_ id: UUID) -> LayerNode? {
        func find(_ rows: [LayerNode]) -> LayerNode? {
            for r in rows {
                if r.id == id { return r }
                if let f = find(r.children) { return f }
            }
            return nil
        }
        return find(rows)
    }

    /// The rows of a folder (nil: the top level).
    func rows(in folder: UUID?) -> [LayerNode] {
        guard let folder = folder else { return rows }
        return node(folder)?.children ?? []
    }

    func slot(of id: UUID) -> LayerSlot? {
        func find(_ rows: [LayerNode], _ folder: UUID?) -> LayerSlot? {
            for (i, r) in rows.enumerated() {
                if r.id == id { return LayerSlot(folder: folder, index: i) }
                if let s = find(r.children, r.id) { return s }
            }
            return nil
        }
        return find(rows, nil)
    }

    /// Whether `id` is `folder` or inside it, however deep.
    func isInside(_ id: UUID, _ folder: UUID) -> Bool {
        guard let f = node(folder) else { return false }
        if f.id == id { return true }
        func has(_ rows: [LayerNode]) -> Bool { rows.contains { $0.id == id || has($0.children) } }
        return has(f.children)
    }

    /// The folders `id` is in, outermost first.
    func folders(holding id: UUID) -> [LayerNode] {
        var path: [LayerNode] = []
        func walk(_ rows: [LayerNode]) -> Bool {
            for r in rows {
                if r.id == id { return true }
                if r.isFolder {
                    path.append(r)
                    if walk(r.children) { return true }
                    path.removeLast()
                }
            }
            return false
        }
        return walk(rows) ? path : []
    }

    /// Shown: the row and every folder it is in have their eyes on.
    func isShown(_ id: UUID) -> Bool {
        guard let n = node(id), !n.hidden else { return false }
        return !folders(holding: id).contains { $0.hidden }
    }

    /// The opacity it is shown at: its own times its folders'.
    func shownOpacity(_ id: UUID) -> Float {
        let own = node(id)?.opacity ?? 1
        return folders(holding: id).reduce(own) { $0 * $1.opacity }
    }

    /// Every folder, top first, with how deep it sits (for Move Into).
    var folderList: [(node: LayerNode, depth: Int)] {
        var out: [(LayerNode, Int)] = []
        func walk(_ rows: [LayerNode], _ depth: Int) {
            for r in rows where r.isFolder {
                out.append((r, depth))
                walk(r.children, depth + 1)
            }
        }
        walk(rows, 0)
        return out.map { (node: $0.0, depth: $0.1) }
    }

    /// The list as shown: rows top first with their depth, a closed
    /// folder's rows left out.
    var listed: [(node: LayerNode, depth: Int)] {
        var out: [(LayerNode, Int)] = []
        func walk(_ rows: [LayerNode], _ depth: Int) {
            for r in rows {
                out.append((r, depth))
                if r.isFolder && r.expanded { walk(r.children, depth + 1) }
            }
        }
        walk(rows, 0)
        return out.map { (node: $0.0, depth: $0.1) }
    }

    /// The layers in the order they are laid down (bottom first), each
    /// shown or not and at what opacity.
    var paintOrder: [(id: UUID, shown: Bool, opacity: Float)] {
        var out: [(UUID, Bool, Float)] = []
        func walk(_ rows: [LayerNode], shown: Bool, opacity: Float) {
            for r in rows.reversed() {
                let s = shown && !r.hidden, o = opacity * r.opacity
                if r.isFolder { walk(r.children, shown: s, opacity: o) } else { out.append((r.id, s, o)) }
            }
        }
        walk(rows, shown: true, opacity: 1)
        return out.map { (id: $0.0, shown: $0.1, opacity: $0.2) }
    }

    // MARK: Changing the tree

    mutating func update(_ id: UUID, _ change: (inout LayerNode) -> Void) {
        func walk(_ rows: inout [LayerNode]) -> Bool {
            for i in rows.indices {
                if rows[i].id == id { change(&rows[i]); return true }
                if walk(&rows[i].children) { return true }
            }
            return false
        }
        _ = walk(&rows)
    }

    /// Takes a row (and, for a folder, all it holds) out of the list.
    @discardableResult
    mutating func remove(_ id: UUID) -> LayerNode? {
        func walk(_ rows: inout [LayerNode]) -> LayerNode? {
            if let i = rows.firstIndex(where: { $0.id == id }) { return rows.remove(at: i) }
            for i in rows.indices {
                if let r = walk(&rows[i].children) { return r }
            }
            return nil
        }
        return walk(&rows)
    }

    /// Puts a row in a folder (nil: the top level) at `index` (clamped).
    mutating func insert(_ node: LayerNode, at slot: LayerSlot) {
        guard let folder = slot.folder else {
            rows.insert(node, at: min(max(slot.index, 0), rows.count))
            return
        }
        update(folder) { f in f.children.insert(node, at: min(max(slot.index, 0), f.children.count)) }
    }

    /// Moves a row to a slot. A folder never goes inside itself.
    mutating func move(_ id: UUID, to slot: LayerSlot) {
        if let f = slot.folder, isInside(f, id) { return }
        guard let from = self.slot(of: id), let n = remove(id) else { return }
        var to = slot
        // Taken out above its new place in the same folder: one up.
        if from.folder == to.folder && from.index < to.index { to.index -= 1 }
        insert(n, at: to)
    }

    /// Up (towards the top of the list) or down among the rows of its folder.
    mutating func shift(_ id: UUID, up: Bool) {
        guard let s = slot(of: id) else { return }
        let count = rows(in: s.folder).count
        let target = up ? s.index - 1 : s.index + 1
        guard target >= 0, target < count, let n = remove(id) else { return }
        insert(n, at: LayerSlot(folder: s.folder, index: target))
    }

    /// Out of its folder, just above the folder.
    mutating func moveOut(_ id: UUID) {
        guard let s = slot(of: id), let folder = s.folder, let fs = slot(of: folder), let n = remove(id) else { return }
        insert(n, at: fs)
    }

    /// Into a folder, at the top of its rows.
    mutating func moveInto(_ id: UUID, folder: UUID) {
        guard id != folder, !isInside(folder, id), node(folder)?.isFolder == true, let n = remove(id) else { return }
        insert(n, at: LayerSlot(folder: folder, index: 0))
    }
}

// MARK: - Pictures

/// The layers' pictures, flattened on the CPU (CoreGraphics), in sRGB with
/// premultiplied alpha, as Photoshop combines normal layers.
enum LayerPictures {
    /// RGBA bytes, `width` x `height`, rows top to bottom, premultiplied:
    /// each picture stretched over the whole, at its opacity, bottom first.
    static func flatten(_ pictures: [(image: CGImage, opacity: Float)], width: Int, height: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: max(width, 0) * max(height, 0) * 4)
        guard width > 0, height > 0, !pictures.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            return bytes
        }
        bytes.withUnsafeMutableBytes { b in
            guard let ctx = CGContext(data: b.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.interpolationQuality = .high
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            for p in pictures where p.opacity > 0 {
                ctx.setAlpha(CGFloat(min(p.opacity, 1)))
                ctx.draw(p.image, in: rect)
            }
        }
        return bytes
    }

    /// A picture of premultiplied RGBA bytes.
    static func image(premultiplied bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, bytes.count >= width * height * 4,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// A picture of straight-alpha RGBA bytes (as PSDCodec gives them).
    static func image(straight bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        var p = bytes
        premultiply(&p)
        return image(premultiplied: p, width: width, height: height)
    }

    static func premultiply(_ px: inout [UInt8]) {
        px.withUnsafeMutableBufferPointer { b in
            var i = 0
            while i + 3 < b.count {
                let a = UInt32(b[i + 3])
                if a < 255 {
                    b[i] = UInt8((UInt32(b[i]) * a + 127) / 255)
                    b[i + 1] = UInt8((UInt32(b[i + 1]) * a + 127) / 255)
                    b[i + 2] = UInt8((UInt32(b[i + 2]) * a + 127) / 255)
                }
                i += 4
            }
        }
    }

    static func unpremultiply(_ px: inout [UInt8]) {
        px.withUnsafeMutableBufferPointer { b in
            var i = 0
            while i + 3 < b.count {
                let a = UInt32(b[i + 3])
                if a == 0 {
                    b[i] = 0; b[i + 1] = 0; b[i + 2] = 0
                } else if a < 255 {
                    b[i] = UInt8(min(255, (UInt32(b[i]) * 255 + a / 2) / a))
                    b[i + 1] = UInt8(min(255, (UInt32(b[i + 1]) * 255 + a / 2) / a))
                    b[i + 2] = UInt8(min(255, (UInt32(b[i + 2]) * 255 + a / 2) / a))
                }
                i += 4
            }
        }
    }

    /// The picture's pixels at `width` x `height`, premultiplied.
    static func pixels(_ image: CGImage, width: Int, height: Int) -> [UInt8] {
        flatten([(image, 1)], width: width, height: height)
    }

    /// A PNG of a picture.
    static func png(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1,
                                                          nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// A picture laid on white, at most `maxSide` pixels on its long edge.
    static func thumbnail(_ image: CGImage, maxSide: Int) -> CGImage? {
        let k = min(1, Double(maxSide) / Double(max(image.width, image.height, 1)))
        let w = max(1, Int(Double(image.width) * k)), h = max(1, Int(Double(image.height) * k))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// A JPEG of a picture laid on white.
    static func jpeg(_ image: CGImage, maxSide: Int) -> Data? {
        guard let flat = thumbnail(image, maxSide: maxSide) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1,
                                                          nil) else { return nil }
        CGImageDestinationAddImage(dest, flat, [kCGImageDestinationLossyCompressionQuality as String: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// A picture read from a file (PNG or any format ImageIO reads).
    /// Decoded now, so a file written over later can't change it.
    static func read(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, decodeNow)
    }

    static func read(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, decodeNow)
    }

    private static var decodeNow: CFDictionary {
        [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
    }
}

// MARK: - PSD files

/// A Photoshop file as Splat takes it in: rows of layers, top first.
struct PSDPicture {
    struct Row {
        var name: String
        var hidden: Bool
        var opacity: Float
        /// Nil for a layer.
        var folder: Folder?
        /// A layer's pixels: straight RGBA at its place in the picture
        /// (nil when it is empty).
        var pixels: Pixels?
    }

    struct Folder {
        var expanded: Bool
        var rows: [Row]
    }

    struct Pixels {
        var left: Int
        var top: Int
        var width: Int
        var height: Int
        var rgba: [UInt8]
    }

    var width: Int
    var height: Int
    var rows: [Row]
    /// Some layer used a blend mode other than Normal (shown as Normal).
    var hadBlendModes: Bool
}

enum PSDFile {
    enum Failure: Error {
        case unreadable(String)
        case tooLarge
    }

    /// Reads a .psd or .psb. A file without layers comes in as one layer
    /// of its merged picture.
    static func read(_ data: Data) throws -> PSDPicture {
        var doc = PSDDocument()
        var error = [CChar](repeating: 0, count: 256)
        let ok: Int32 = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return psd_read(base, raw.count, &doc, &error, error.count)
        }
        guard ok != 0 else { throw Failure.unreadable(String(cString: error)) }
        defer { psd_free(&doc) }
        let width = Int(doc.width), height = Int(doc.height)
        guard width > 0, height > 0, width <= 30000, height <= 30000 else { throw Failure.tooLarge }

        // File order is bottom first; a folder's end marker comes below
        // its rows and its record above them. Read top first: the record
        // opens a folder, its end marker closes it.
        var stack: [(name: String, hidden: Bool, opacity: Float, expanded: Bool, rows: [PSDPicture.Row])] = []
        var top: [PSDPicture.Row] = []
        var blends = false
        func add(_ row: PSDPicture.Row) {
            if stack.isEmpty { top.append(row) } else { stack[stack.count - 1].rows.append(row) }
        }
        func close() {
            let f = stack.removeLast()
            add(PSDPicture.Row(name: f.name, hidden: f.hidden, opacity: f.opacity,
                               folder: PSDPicture.Folder(expanded: f.expanded, rows: f.rows), pixels: nil))
        }
        let count = Int(doc.layerCount)
        for i in stride(from: count - 1, through: 0, by: -1) {
            let l = doc.layers[i]
            let name = l.name.map { String(cString: $0) } ?? ""
            let opacity = Float(l.opacity) / 255
            switch Int(l.kind) {
            case Int(PSD_LAYER_FOLDER_OPEN), Int(PSD_LAYER_FOLDER_CLOSED):
                stack.append((name, l.hidden != 0, opacity, Int(l.kind) == Int(PSD_LAYER_FOLDER_OPEN), []))
            case Int(PSD_LAYER_FOLDER_END):
                if !stack.isEmpty { close() }
            default:
                if l.blend != 0x6E6F_726D { blends = true }
                var pixels: PSDPicture.Pixels?
                if let rgba = l.rgba, l.width > 0, l.height > 0 {
                    let n = Int(l.width) * Int(l.height) * 4
                    pixels = PSDPicture.Pixels(left: Int(l.left), top: Int(l.top), width: Int(l.width),
                                               height: Int(l.height), rgba: Array(UnsafeBufferPointer(start: rgba, count: n)))
                }
                add(PSDPicture.Row(name: name, hidden: l.hidden != 0, opacity: opacity, folder: nil, pixels: pixels))
            }
        }
        while !stack.isEmpty { close() }
        if top.isEmpty, let composite = doc.composite {
            let n = width * height * 4
            let px = PSDPicture.Pixels(left: 0, top: 0, width: width, height: height,
                                       rgba: Array(UnsafeBufferPointer(start: composite, count: n)))
            top = [PSDPicture.Row(name: "Background", hidden: false, opacity: 1, folder: nil, pixels: px)]
        }
        guard !top.isEmpty else { throw Failure.unreadable("The file holds no picture that can be read.") }
        return PSDPicture(width: width, height: height, rows: top, hadBlendModes: blends)
    }

    /// A layer's pixels as a picture as large as the whole, at its place
    /// (what is outside the whole is cut off). Nil when nothing is left.
    static func canvasPicture(_ p: PSDPicture.Pixels, width: Int, height: Int) -> CGImage? {
        let x0 = max(p.left, 0), y0 = max(p.top, 0)
        let x1 = min(p.left + p.width, width), y1 = min(p.top + p.height, height)
        guard x1 > x0, y1 > y0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in y0..<y1 {
            let src = ((y - p.top) * p.width + (x0 - p.left)) * 4
            let dst = (y * width + x0) * 4
            let n = (x1 - x0) * 4
            bytes.replaceSubrange(dst..<(dst + n), with: p.rgba[src..<(src + n)])
        }
        return LayerPictures.image(straight: bytes, width: width, height: height)
    }

    /// The part of a layer inside the whole, as its own picture, and its
    /// place: (picture, left, top). Nil when nothing is inside.
    static func croppedPicture(_ p: PSDPicture.Pixels, width: Int, height: Int) -> (CGImage, Int, Int)? {
        let x0 = max(p.left, 0), y0 = max(p.top, 0)
        let x1 = min(p.left + p.width, width), y1 = min(p.top + p.height, height)
        guard x1 > x0, y1 > y0 else { return nil }
        let w = x1 - x0, h = y1 - y0
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        var any = false
        for y in 0..<h {
            let src = ((y + y0 - p.top) * p.width + (x0 - p.left)) * 4
            bytes.replaceSubrange((y * w * 4)..<((y + 1) * w * 4), with: p.rgba[src..<(src + w * 4)])
        }
        for i in stride(from: 3, to: bytes.count, by: 4) where bytes[i] != 0 { any = true; break }
        guard any, let image = LayerPictures.image(straight: bytes, width: w, height: h) else { return nil }
        return (image, x0, y0)
    }

    /// A row of a layered scrap as written: a layer's picture (any size,
    /// stretched over the whole; nil: empty) or a folder's rows.
    struct OutRow {
        var name: String
        var hidden: Bool
        var opacity: Float
        var expanded: Bool
        var picture: CGImage?
        /// Nil for a layer.
        var rows: [OutRow]?
    }

    /// Writes an 8-bit RGB .psd, `width` x `height`: the rows (top first)
    /// as layers and folders, and `composite` (premultiplied RGBA, the
    /// visible layers flattened) as its merged picture.
    static func write(width: Int, height: Int, rows: [OutRow], composite: [UInt8]) -> Data? {
        guard width > 0, height > 0, composite.count >= width * height * 4 else { return nil }
        // File order: bottom first; a folder's end marker, its rows, its record.
        var layers: [PSDLayer] = []
        func cString(_ s: String) -> UnsafeMutablePointer<CChar>? { strdup(s) }
        func emit(_ rows: [OutRow]) {
            for r in rows.reversed() {
                var l = PSDLayer()
                l.name = cString(r.name)
                l.opacity = UInt8(max(0, min(255, (r.opacity * 255).rounded())))
                l.hidden = r.hidden ? 1 : 0
                l.blend = 0x6E6F_726D
                if let children = r.rows {
                    var end = PSDLayer()
                    end.name = cString("</Layer group>")
                    end.kind = UInt8(PSD_LAYER_FOLDER_END)
                    end.opacity = 255
                    end.blend = 0x6E6F_726D
                    layers.append(end)
                    emit(children)
                    l.kind = UInt8(r.expanded ? PSD_LAYER_FOLDER_OPEN : PSD_LAYER_FOLDER_CLOSED)
                    l.blend = 0x7061_7373   // 'pass': a folder passes its layers through
                } else {
                    l.kind = UInt8(PSD_LAYER_PIXELS)
                    if let image = r.picture {
                        var px = LayerPictures.pixels(image, width: width, height: height)
                        LayerPictures.unpremultiply(&px)
                        // Only the part that holds anything.
                        if let box = opaqueBox(px, width: width, height: height) {
                            // malloc'd, as psd_free frees it; copied row by row.
                            let m = malloc(box.w * box.h * 4)!.assumingMemoryBound(to: UInt8.self)
                            px.withUnsafeBufferPointer { src in
                                for y in 0..<box.h {
                                    let from = ((box.y + y) * width + box.x) * 4
                                    (m + y * box.w * 4).update(from: src.baseAddress! + from, count: box.w * 4)
                                }
                            }
                            l.rgba = m
                            l.left = Int32(box.x)
                            l.top = Int32(box.y)
                            l.width = Int32(box.w)
                            l.height = Int32(box.h)
                        }
                    }
                }
                layers.append(l)
            }
        }
        emit(rows)
        var doc = PSDDocument()
        doc.width = Int32(width)
        doc.height = Int32(height)
        doc.layerCount = Int32(layers.count)
        let list = malloc(max(layers.count, 1) * MemoryLayout<PSDLayer>.stride)!.assumingMemoryBound(to: PSDLayer.self)
        for (i, l) in layers.enumerated() { (list + i).initialize(to: l) }
        doc.layers = list
        var straight = composite
        LayerPictures.unpremultiply(&straight)
        let merged = malloc(width * height * 4)!.assumingMemoryBound(to: UInt8.self)
        straight.withUnsafeBufferPointer { merged.update(from: $0.baseAddress!, count: width * height * 4) }
        doc.composite = merged
        defer { psd_free(&doc) }
        var length = 0
        guard let bytes = psd_write(&doc, &length) else { return nil }
        defer { psd_free_bytes(bytes) }
        return Data(bytes: bytes, count: length)
    }

    /// The smallest box holding every pixel that isn't clear.
    private static func opaqueBox(_ px: [UInt8], width: Int, height: Int) -> (x: Int, y: Int, w: Int, h: Int)? {
        var x0 = width, y0 = height, x1 = -1, y1 = -1
        px.withUnsafeBufferPointer { b in
            for y in 0..<height {
                var row = y * width * 4 + 3
                for x in 0..<width {
                    if b[row] != 0 {
                        if x < x0 { x0 = x }
                        if x > x1 { x1 = x }
                        if y < y0 { y0 = y }
                        y1 = y
                    }
                    row += 4
                }
            }
        }
        guard x1 >= x0, y1 >= y0 else { return nil }
        return (x0, y0, x1 - x0 + 1, y1 - y0 + 1)
    }
}

// MARK: - Export formats

/// What Export writes: JPEG with the paper, a transparent PNG of the
/// marks, or a Photoshop file (the transparent picture as a layer; a
/// layered scrap's layers and folders as they are).
enum ExportFormat {
    case jpeg
    case png
    case psd

    var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .png: return "png"
        case .psd: return "psd"
        }
    }
}
