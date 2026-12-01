// DocumentLibrary.swift
//
// Saved drawings (DocumentBrowser.swift shows them). Each drawing is four files in
// Application Support/Drawings, named by its id:
//   <id>.splat  the recorded strokes (StrokeDocument.encoded)
//   <id>.json   name, canvas size and last edit, so the list opens
//               without reading the strokes
//   <id>.jpg    a thumbnail of the canvas
//   <id>.canvas the canvas as it was left (CanvasSnapshot, LZFSE), so the
//               drawing opens without being redrawn
// Writes go through one background queue, in order, atomically; saved
// canvases through a second one, so compressing them never holds up the
// strokes.

import UIKit

final class DocumentLibrary {

    struct Entry: Codable {
        var id: UUID
        var name: String
        var width: Int
        var height: Int
        var modified: Date
    }

    private let folder: URL
    private let queue = DispatchQueue(label: "splat.documents", qos: .utility)
    private let canvasQueue = DispatchQueue(label: "splat.documents.canvas", qos: .utility)
    private(set) var entries: [Entry] = []

    init() {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        folder = base.appendingPathComponent("Drawings", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        reload()
    }

    private func url(_ id: UUID, _ ext: String) -> URL {
        folder.appendingPathComponent("\(id.uuidString).\(ext)")
    }

    /// Reads the list from disk, most recently edited first.
    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        entries = files.filter { $0.pathExtension == "json" }.compactMap { f in
            guard let data = try? Data(contentsOf: f), let e = try? decoder.decode(Entry.self, from: data),
                  FileManager.default.fileExists(atPath: url(e.id, "splat").path) else { return nil }
            return e
        }
        entries.sort { $0.modified > $1.modified }
    }

    func contains(_ id: UUID) -> Bool { entries.contains { $0.id == id } }

    /// Bytes of the drawing's strokes on disk.
    func fileSize(_ id: UUID) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url(id, "splat").path)
        return (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    func thumbnail(_ id: UUID) -> UIImage? {
        UIImage(contentsOfFile: url(id, "jpg").path)
    }

    /// Saves the document's strokes and details. Call on the main thread:
    /// the strokes are encoded now, written in the background.
    func save(_ doc: StrokeDocument) {
        let size = doc.canvasSize
        let entry = Entry(id: doc.id, name: doc.name, width: size.width, height: size.height, modified: doc.modified)
        let data = doc.encoded()
        if let i = entries.firstIndex(where: { $0.id == doc.id }) { entries.remove(at: i) }
        entries.insert(entry, at: 0)
        entries.sort { $0.modified > $1.modified }
        let strokesURL = url(doc.id, "splat"), infoURL = url(doc.id, "json")
        queue.async {
            try? data.write(to: strokesURL, options: .atomic)
            if let info = try? JSONEncoder().encode(entry) { try? info.write(to: infoURL, options: .atomic) }
        }
    }

    /// Saves a thumbnail from BGRA bytes (Renderer.thumbnail).
    func saveThumbnail(_ id: UUID, bgra: Data, width: Int, height: Int, then done: (() -> Void)? = nil) {
        let target = url(id, "jpg")
        queue.async {
            guard let image = Self.image(bgra: bgra, width: width, height: height),
                  let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.8) else { return }
            try? jpeg.write(to: target, options: .atomic)
            if let done = done { DispatchQueue.main.async(execute: done) }
        }
    }

    private static func image(bgra: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, bgra.count >= width * height * 4,
              let provider = CGDataProvider(data: bgra as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }

    /// Saves the canvas as it stands (Renderer.snapshot) beside its strokes.
    func saveCanvas(_ id: UUID, _ snapshot: CanvasSnapshot) {
        let target = url(id, "canvas")
        canvasQueue.async {
            let raw = snapshot.encoded() as NSData
            guard let packed = try? raw.compressed(using: .lzfse) else { return }
            try? (packed as Data).write(to: target, options: .atomic)
        }
    }

    /// Runs `done` on the main queue once the canvases queued so far are written.
    func afterCanvasWrites(_ done: @escaping () -> Void) {
        canvasQueue.async { DispatchQueue.main.async(execute: done) }
    }

    /// The saved canvas, if there is one and it can be read (background).
    private func readCanvas(_ id: UUID) -> CanvasSnapshot? {
        guard let packed = try? Data(contentsOf: url(id, "canvas"), options: .mappedIfSafe),
              let raw = try? (packed as NSData).decompressed(using: .lzfse) else { return nil }
        return CanvasSnapshot.decode(raw as Data)
    }

    /// Reads a drawing's strokes, and its saved canvas, in the background.
    /// `progress` gets the share read (0...1) on the main queue;
    /// `completion` the document, or nil if it could not be read, and the
    /// canvas if one was saved (Renderer.open checks it is of these strokes).
    func open(_ id: UUID, progress: @escaping (Double) -> Void,
              completion: @escaping (StrokeDocument?, CanvasSnapshot?) -> Void) {
        let source = url(id, "splat")
        let name = entries.first { $0.id == id }?.name
        queue.async {
            // A canvas being written for this drawing lands first.
            self.canvasQueue.sync {}
            var data = Data()
            if let handle = try? FileHandle(forReadingFrom: source) {
                let attrs = try? FileManager.default.attributesOfItem(atPath: source.path)
                let total = max((attrs?[.size] as? NSNumber)?.intValue ?? 1, 1)
                let chunk = 1 << 20
                while let part = try? handle.read(upToCount: chunk), !part.isEmpty {
                    data.append(part)
                    let share = Double(data.count) / Double(total)
                    DispatchQueue.main.async { progress(min(share, 1)) }
                }
                try? handle.close()
            }
            let doc = try? StrokeDocument.decode(data)
            if let doc = doc, let name = name { doc.name = name }
            let canvas = doc == nil ? nil : self.readCanvas(id)
            DispatchQueue.main.async { completion(doc, canvas) }
        }
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].name = name
        let entry = entries[i]
        let infoURL = url(id, "json")
        queue.async {
            if let info = try? JSONEncoder().encode(entry) { try? info.write(to: infoURL, options: .atomic) }
        }
    }

    func delete(_ id: UUID) {
        entries.removeAll { $0.id == id }
        let urls = ["splat", "json", "jpg"].map { url(id, $0) }
        let canvas = url(id, "canvas")
        queue.async { for u in urls { try? FileManager.default.removeItem(at: u) } }
        canvasQueue.async { try? FileManager.default.removeItem(at: canvas) }
    }

    /// "Document N", one more than the highest N in use.
    func nextName() -> String {
        let used = entries.compactMap { e -> Int? in
            guard e.name.hasPrefix("Document ") else { return nil }
            return Int(e.name.dropFirst("Document ".count))
        }
        return "Document \((used.max() ?? 0) + 1)"
    }

    /// Waits for every queued write (when the app is about to be suspended).
    func flush() {
        queue.sync {}
        canvasQueue.sync {}
    }
}
