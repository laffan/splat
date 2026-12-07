// DocumentLibrary.swift
//
// Saved drawings (DocumentBrowser.swift shows them), as notebooks and
// scraps. A notebook is a list of pages of one size; a scrap is a single
// drawing of any size. Every drawing (a page or a scrap) is four files in
// Application Support/Drawings, named by its id:
//   <id>.splat  the recorded strokes (StrokeDocument.encoded)
//   <id>.json   name, canvas size and last edit, so the list opens
//               without reading the strokes
//   <id>.jpg    a thumbnail of the canvas
//   <id>.canvas the canvas as it was left (CanvasSnapshot, LZFSE), so the
//               drawing opens without being redrawn
// and each notebook one more, <id>.notebook (JSON: name, page size and its
// pages in order), and two more once its cover is decorated:
//   <id>.cover.png   the paint on the cover alone (transparent PNG)
//   <id>.cover       its strokes, so Decorate can carry on with them.
// A layered scrap (made from a Photoshop file, see LayeredScrap.swift) is
// an empty drawing the desk shows, <id>.layers (JSON: its rows of layers
// and folders), and a drawing for each layer, hidden from the desk like a
// notebook's pages, each with its picture, <layer id>.layer.png.
// A drawing in no notebook is a scrap, so drawings saved
// before notebooks existed are scraps. order.json keeps the order the
// desk was put in by hand (ids, front first); anything new comes first.
// Writes go through one background queue, in order, atomically; saved
// canvases through a second one, so compressing them never holds up the
// strokes.

import Compression
import UIKit

final class DocumentLibrary {

    struct Entry: Codable {
        var id: UUID
        var name: String
        var width: Int
        var height: Int
        var modified: Date
        /// When the drawing was first saved (nil for drawings saved before
        /// this was kept).
        var created: Date? = nil
    }

    /// A notebook: pages of one size, in order.
    struct Notebook: Codable {
        var id: UUID
        var name: String
        /// Page size in reference pixels, and canvas pixels per reference
        /// pixel (StrokeDocument.size and .scale of every new page).
        var width: Float
        var height: Float
        var scale: Float
        var pages: [UUID]
        /// The page last open, which the notebook opens to.
        var currentPage: UUID?
        var modified: Date
        /// Dots per inch, for a notebook made to a print size (New >
        /// Print): its folded page is width / 2 / dpi by height / dpi
        /// inches. Nil for one made to the screen's size.
        var dpi: Float? = nil
        /// When the cover was last decorated (nil: never).
        var cover: Date? = nil
        /// When the notebook was made (nil for notebooks made before this
        /// was kept).
        var created: Date? = nil

        var size: SIMD2<Float> { SIMD2<Float>(width, height) }
        /// The closed notebook's shape: one folded page, width over height.
        var foldedAspect: CGFloat { height > 0 ? CGFloat(width / 2 / height) : 0.75 }
        var canvasSize: (width: Int, height: Int) { StrokeDocument.canvasSize(size: size, scale: scale) }
        /// The page it opens to.
        var openPage: UUID? { currentPage.flatMap { pages.contains($0) ? $0 : nil } ?? pages.first }
    }

    /// What the main page lists: notebooks and scraps, in the order they
    /// were put in, anything not yet put in order first, newest first.
    enum Item {
        case notebook(Notebook)
        case scrap(Entry)

        var id: UUID {
            switch self {
            case .notebook(let n): return n.id
            case .scrap(let e): return e.id
            }
        }

        var modified: Date {
            switch self {
            case .notebook(let n): return n.modified
            case .scrap(let e): return e.modified
            }
        }
    }

    private(set) var notebooks: [Notebook] = []
    /// Layered scraps' layers (see LayeredScrap.swift).
    private(set) var stacks: [LayerStack] = []
    /// Notebooks and scraps, in the desk's order (see Item).
    private(set) var items: [Item] = []
    /// The order the desk was put in by hand, front first.
    private var order: [UUID] = []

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
        if let data = try? Data(contentsOf: orderURL), let ids = try? JSONDecoder().decode([UUID].self, from: data) {
            order = ids
        }
        reload()
    }

    private var orderURL: URL { folder.appendingPathComponent("order.json") }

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
        let present = Set(entries.map(\.id))
        notebooks = files.filter { $0.pathExtension == "notebook" }.compactMap { f in
            guard let data = try? Data(contentsOf: f), var n = try? decoder.decode(Notebook.self, from: data) else {
                return nil
            }
            n.pages = n.pages.filter { present.contains($0) }
            return n
        }
        stacks = files.filter { $0.pathExtension == "layers" }.compactMap { f in
            guard let data = try? Data(contentsOf: f), let s = try? decoder.decode(LayerStack.self, from: data),
                  present.contains(s.id) else { return nil }
            return s
        }
        rebuildItems()
    }

    private func rebuildItems() {
        // A notebook's pages and a layered scrap's layers are not on the desk.
        let paged = Set(notebooks.flatMap(\.pages) + stacks.flatMap(\.layerIDs))
        items = notebooks.map { Item.notebook($0) } + entries.filter { !paged.contains($0.id) }.map { Item.scrap($0) }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        items.sort { a, b in
            switch (rank[a.id], rank[b.id]) {
            case let (x?, y?): return x < y
            case (nil, _?): return true
            case (_?, nil): return false
            case (nil, nil): return a.modified > b.modified
            }
        }
    }

    /// Puts the desk in this order (ids front first; notebooks and scraps
    /// are kept apart on the desk, so their order among each other only
    /// matters within each).
    func setOrder(_ ids: [UUID]) {
        let known = Set(items.map(\.id))
        order = ids.filter { known.contains($0) }
        rebuildItems()
        let data = try? JSONEncoder().encode(order), target = orderURL
        queue.async { try? data?.write(to: target, options: .atomic) }
    }

    func notebook(_ id: UUID) -> Notebook? { notebooks.first { $0.id == id } }

    /// The notebook a drawing is a page of (nil for a scrap).
    func notebook(ofPage id: UUID) -> Notebook? { notebooks.first { $0.pages.contains(id) } }

    func entry(_ id: UUID) -> Entry? { entries.first { $0.id == id } }

    private func writeNotebook(_ n: Notebook) {
        if let i = notebooks.firstIndex(where: { $0.id == n.id }) { notebooks[i] = n } else { notebooks.append(n) }
        rebuildItems()
        let target = url(n.id, "notebook")
        queue.async {
            if let data = try? JSONEncoder().encode(n) { try? data.write(to: target, options: .atomic) }
        }
    }

    /// A new notebook with no pages yet (the first is added at once).
    func createNotebook(name: String, size: SIMD2<Float>, scale: Float, dpi: Float? = nil) -> Notebook {
        let n = Notebook(id: UUID(), name: name, width: size.x, height: size.y, scale: scale, pages: [],
                         currentPage: nil, modified: Date(), dpi: dpi, created: Date())
        writeNotebook(n)
        return n
    }

    /// Adds a drawing as the notebook's last page (save the drawing too).
    func addPage(_ page: UUID, to notebookID: UUID) {
        guard var n = notebook(notebookID), !n.pages.contains(page) else { return }
        n.pages.append(page)
        n.currentPage = page
        n.modified = Date()
        writeNotebook(n)
    }

    /// Remembers the page a notebook was last open at.
    func setCurrentPage(_ page: UUID) {
        guard var n = notebook(ofPage: page), n.currentPage != page else { return }
        n.currentPage = page
        writeNotebook(n)
    }

    /// Deletes one page of a notebook.
    func deletePage(_ page: UUID) {
        if var n = notebook(ofPage: page) {
            n.pages.removeAll { $0 == page }
            if n.currentPage == page { n.currentPage = nil }
            writeNotebook(n)
        }
        delete(page)
    }

    /// A copy of a page, as the page after it (strokes, saved canvas and
    /// thumbnail; save the page first if it is open). `done` (main queue)
    /// gets the copy's id, or nil if the page could not be read.
    func duplicatePage(_ page: UUID, then done: @escaping (UUID?) -> Void) {
        let source = url(page, "splat")
        queue.async {
            // A canvas being written for the page lands first.
            self.canvasQueue.sync {}
            let doc = (try? Data(contentsOf: source)).flatMap { try? StrokeDocument.decode($0) }
            DispatchQueue.main.async {
                guard let doc = doc, var n = self.notebook(ofPage: page),
                      let i = n.pages.firstIndex(of: page) else { done(nil); return }
                let copy = UUID()
                doc.id = copy
                doc.name = "Page \(n.pages.count + 1)"
                // Its saved canvas still matches it (same strokes, same date).
                let canvasFrom = self.url(page, "canvas"), canvasTo = self.url(copy, "canvas")
                let thumbFrom = self.url(page, "jpg"), thumbTo = self.url(copy, "jpg")
                self.canvasQueue.async { try? FileManager.default.copyItem(at: canvasFrom, to: canvasTo) }
                self.queue.async { try? FileManager.default.copyItem(at: thumbFrom, to: thumbTo) }
                n.pages.insert(copy, at: i + 1)
                n.modified = Date()
                self.writeNotebook(n)
                self.save(doc)
                self.queue.async { DispatchQueue.main.async { done(copy) } }
            }
        }
    }

    /// Takes every stroke off a page that is not open (an open page is
    /// cleared by its renderer). Its saved canvas and thumbnail go.
    /// `done` (main queue) learns whether it was cleared.
    func clearPage(_ page: UUID, then done: @escaping (Bool) -> Void) {
        let source = url(page, "splat")
        queue.async {
            self.canvasQueue.sync {}
            let doc = (try? Data(contentsOf: source)).flatMap { try? StrokeDocument.decode($0) }
            DispatchQueue.main.async {
                guard let doc = doc else { done(false); return }
                if let name = self.entries.first(where: { $0.id == page })?.name { doc.name = name }
                doc.clear()
                let canvas = self.url(page, "canvas"), thumb = self.url(page, "jpg")
                self.canvasQueue.async { try? FileManager.default.removeItem(at: canvas) }
                self.queue.async { try? FileManager.default.removeItem(at: thumb) }
                self.save(doc)
                self.queue.async { DispatchQueue.main.async { done(true) } }
            }
        }
    }

    // MARK: Layered scraps

    func stack(_ id: UUID) -> LayerStack? { stacks.first { $0.id == id } }

    /// The layered scrap a drawing is a layer of (nil for any other drawing).
    func stack(ofLayer id: UUID) -> LayerStack? { stacks.first { $0.layerIDs.contains(id) } }

    /// Keeps a layered scrap's rows (main thread; written in the background).
    func writeStack(_ s: LayerStack) {
        if let i = stacks.firstIndex(where: { $0.id == s.id }) { stacks[i] = s } else { stacks.append(s) }
        rebuildItems()
        let target = url(s.id, "layers")
        queue.async {
            if let data = try? JSONEncoder().encode(s) { try? data.write(to: target, options: .atomic) }
        }
    }

    private func layerPictureURL(_ id: UUID) -> URL { url(id, "layer.png") }

    /// A layer's picture: its marks alone, as a transparent export (nil
    /// when it has none yet: an empty layer). Reads the file.
    func layerPicture(_ id: UUID) -> CGImage? {
        LayerPictures.read(layerPictureURL(id))
    }

    /// Reads layers' pictures once the writes queued so far are done, and
    /// hands them (by layer; a layer with none is left out) to `work`, on
    /// a background queue.
    func readLayerPictures(_ ids: [UUID], then work: @escaping ([UUID: CGImage]) -> Void) {
        let files = ids.map { ($0, layerPictureURL($0)) }
        queue.async {
            var out: [UUID: CGImage] = [:]
            for (id, file) in files {
                if let image = LayerPictures.read(file) { out[id] = image }
            }
            DispatchQueue.global(qos: .userInitiated).async { work(out) }
        }
    }

    /// A small picture of a layer's marks on white (the layers list), on
    /// the main queue; nil when it has none yet.
    func layerThumbnail(_ id: UUID, maxSide: Int, then done: @escaping (UIImage?) -> Void) {
        readLayerPictures([id]) { pictures in
            let thumb = pictures[id].flatMap { LayerPictures.thumbnail($0, maxSide: maxSide) }
            DispatchQueue.main.async { done(thumb.map { UIImage(cgImage: $0) }) }
        }
    }

    /// Keeps a layer's picture (a PNG of its transparent export) as of the
    /// drawing's version `of` (its modified date). `done` runs on the main
    /// queue once it is written.
    func saveLayerPicture(_ id: UUID, png: Data, of version: Date, then done: (() -> Void)? = nil) {
        guard var s = stack(ofLayer: id) else { return }
        s.pictureOf[id] = version
        writeStack(s)
        let target = layerPictureURL(id)
        queue.async {
            try? png.write(to: target, options: .atomic)
            if let done = done { DispatchQueue.main.async(execute: done) }
        }
    }

    /// Whether a layer's picture is older than its drawing.
    func layerPictureIsStale(_ id: UUID) -> Bool {
        guard let s = stack(ofLayer: id), let e = entry(id) else { return false }
        guard let at = s.pictureOf[id] else { return true }
        return e.modified > at
    }

    /// Saves a thumbnail already encoded as JPEG.
    func saveThumbnail(_ id: UUID, jpeg: Data, then done: (() -> Void)? = nil) {
        let target = url(id, "jpg")
        queue.async {
            try? jpeg.write(to: target, options: .atomic)
            if let done = done { DispatchQueue.main.async(execute: done) }
        }
    }

    /// A new, empty layer of a layered scrap, its drawing saved: `doc`
    /// (made by the renderer, of the scrap's size) goes in `slot`.
    func addLayer(_ doc: StrokeDocument, to stackID: UUID, at slot: LayerSlot) {
        guard var s = stack(stackID) else { return }
        s.insert(LayerNode(id: doc.id, name: doc.name, isFolder: false), at: slot)
        s.current = doc.id
        s.modified = Date()
        save(doc)
        writeStack(s)
    }

    /// Takes a row out of a layered scrap: a layer's drawing and picture,
    /// or a folder with all it holds. The scrap keeps at least one layer
    /// (the caller checks).
    func deleteRow(_ id: UUID, of stackID: UUID) {
        guard var s = stack(stackID), let n = s.remove(id) else { return }
        var gone: [UUID] = []
        func walk(_ r: LayerNode) {
            if r.isFolder { r.children.forEach(walk) } else { gone.append(r.id) }
        }
        walk(n)
        for g in gone { s.pictureOf[g] = nil }
        if let c = s.current, gone.contains(c) { s.current = nil }
        s.modified = Date()
        writeStack(s)
        for g in gone { deleteLayerFiles(g) }
    }

    private func deleteLayerFiles(_ id: UUID) {
        delete(id)
        let picture = layerPictureURL(id)
        queue.async { try? FileManager.default.removeItem(at: picture) }
    }

    /// Renames a row; a layer's drawing takes the name too.
    func renameRow(_ id: UUID, of stackID: UUID, to name: String) {
        guard var s = stack(stackID) else { return }
        s.update(id) { $0.name = name }
        writeStack(s)
        if entry(id) != nil { rename(id, to: name) }
    }

    /// Makes a layered scrap of a Photoshop file's picture, `name`, at
    /// `scale` canvas pixels per picture pixel on paper `surface`: each
    /// layer a drawing of the layer's pixels placed as an image (so its
    /// marks can be painted over and moved like a pasted picture's), with
    /// its picture as it came. Main thread; the pictures are made and
    /// written in the background. `progress` (0...1) and `completion` (the
    /// scrap's id, nil if it could not be made) run on the main queue.
    func importPicture(_ picture: PSDPicture, name: String, scale: Float, surface: Int,
                       progress: @escaping (Double) -> Void, completion: @escaping (UUID?) -> Void) {
        let width = picture.width, height = picture.height
        let size = SIMD2<Float>(Float(width), Float(height))
        let folder = self.folder
        // How many layers, for the progress.
        func count(_ rows: [PSDPicture.Row]) -> Int {
            rows.reduce(0) { $0 + ($1.folder.map { count($0.rows) } ?? 1) }
        }
        let total = max(count(picture.rows), 1)
        DispatchQueue.global(qos: .userInitiated).async {
            var docs: [StrokeDocument] = []
            var done = 0
            // Each layer: its picture written, its drawing made (not saved).
            func make(_ rows: [PSDPicture.Row]) -> [LayerNode] {
                rows.map { row in
                    if let f = row.folder {
                        return LayerNode(id: UUID(), name: row.name, isFolder: true, hidden: row.hidden,
                                         opacity: row.opacity, expanded: f.expanded, children: make(f.rows))
                    }
                    let doc = StrokeDocument(name: row.name.isEmpty ? "Layer" : row.name, size: size, scale: scale,
                                             surface: surface)
                    if let px = row.pixels {
                        autoreleasepool {
                            if let whole = PSDFile.canvasPicture(px, width: width, height: height),
                               let png = LayerPictures.png(whole) {
                                try? png.write(to: folder.appendingPathComponent("\(doc.id.uuidString).layer.png"),
                                               options: .atomic)
                            }
                            if let crop = PSDFile.croppedPicture(px, width: width, height: height),
                               let png = LayerPictures.png(crop.0) {
                                let (part, x, y) = crop
                                let placed = PlacedImage(data: [UInt8](png), width: part.width, height: part.height)
                                let center = SIMD2<Float>(Float(x) + Float(part.width) / 2,
                                                          Float(y) + Float(part.height) / 2)
                                doc.recordImage(placed, at: Placement(center: center, scale: 1, rotation: 0), time: 0)
                            }
                        }
                    }
                    docs.append(doc)
                    done += 1
                    let share = Double(done) / Double(total)
                    DispatchQueue.main.async { progress(share * 0.9) }
                    return LayerNode(id: doc.id, name: doc.name, isFolder: false, hidden: row.hidden,
                                     opacity: row.opacity)
                }
            }
            let rows = make(picture.rows)
            // The desk's thumbnail: every layer shown, flattened on white.
            var shown: [(image: CGImage, opacity: Float)] = []
            var probe = LayerStack(id: UUID(), width: width, height: height, rows: rows, current: nil,
                                   modified: Date())
            for l in probe.paintOrder where l.shown {
                if let image = LayerPictures.read(folder.appendingPathComponent("\(l.id.uuidString).layer.png")) {
                    shown.append((image, l.opacity))
                }
            }
            let k = min(1, 512 / Double(max(width, height)))
            let tw = max(1, Int(Double(width) * k)), th = max(1, Int(Double(height) * k))
            let thumb = LayerPictures.image(premultiplied: LayerPictures.flatten(shown, width: tw, height: th),
                                            width: tw, height: th).flatMap { LayerPictures.jpeg($0, maxSide: 512) }
            DispatchQueue.main.async {
                guard !docs.isEmpty else { completion(nil); return }
                let scrap = StrokeDocument(name: name, size: size, scale: scale, surface: surface)
                probe = LayerStack(id: scrap.id, width: width, height: height, rows: rows, current: nil,
                                   modified: Date())
                for d in docs {
                    self.save(d)
                    probe.pictureOf[d.id] = d.modified
                }
                // The top layer that holds anything opens first.
                let filled = probe.layerIDs.first { id in docs.first { $0.id == id }?.isEmpty == false }
                probe.current = filled ?? probe.layerIDs.first
                self.writeStack(probe)
                self.save(scrap)
                if let thumb = thumb { self.saveThumbnail(scrap.id, jpeg: thumb) }
                progress(1)
                completion(scrap.id)
            }
        }
    }

    /// Remembers the layer a layered scrap was last open at.
    func setCurrentLayer(_ id: UUID) {
        guard var s = stack(ofLayer: id), s.current != id else { return }
        s.current = id
        writeStack(s)
    }

    /// Deletes a notebook and all its pages.
    func deleteNotebook(_ id: UUID) {
        guard let n = notebook(id) else { return }
        for page in n.pages { delete(page) }
        notebooks.removeAll { $0.id == id }
        rebuildItems()
        let targets = ["notebook", "cover.png", "cover"].map { url(id, $0) }
        queue.async { for t in targets { try? FileManager.default.removeItem(at: t) } }
    }

    /// The paint on a notebook's cover (nil if it was never decorated).
    func coverImage(_ id: UUID) -> UIImage? {
        guard notebook(id)?.cover != nil else { return nil }
        return UIImage(contentsOfFile: url(id, "cover.png").path)
    }

    /// The strokes on a notebook's cover, to carry on decorating.
    func coverStrokes(_ id: UUID) -> StrokeDocument? {
        guard notebook(id)?.cover != nil, let data = try? Data(contentsOf: url(id, "cover")) else { return nil }
        return try? StrokeDocument.decode(data)
    }

    /// Saves a decorated cover: its paint (a transparent PNG) and strokes.
    func saveCover(_ id: UUID, png: Data, strokes: Data) {
        guard var n = notebook(id) else { return }
        let image = url(id, "cover.png"), doc = url(id, "cover")
        // The picture lands before the notebook says it has one.
        try? png.write(to: image, options: .atomic)
        queue.async { try? strokes.write(to: doc, options: .atomic) }
        n.cover = Date()
        writeNotebook(n)
    }

    func renameNotebook(_ id: UUID, to name: String) {
        guard var n = notebook(id) else { return }
        n.name = name
        writeNotebook(n)
    }

    func contains(_ id: UUID) -> Bool { entries.contains { $0.id == id } }

    /// Bytes of the drawing's strokes on disk.
    func fileSize(_ id: UUID) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url(id, "splat").path)
        return (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// Bytes on disk of everything kept for a drawing (its strokes,
    /// details, thumbnail and saved canvas), or for a notebook (its pages
    /// and its cover too).
    func bytesOnDisk(_ id: UUID) -> Int {
        func size(_ u: URL) -> Int {
            let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
            return (attrs?[.size] as? NSNumber)?.intValue ?? 0
        }
        if let n = notebook(id) {
            return ["notebook", "cover.png", "cover"].reduce(0) { $0 + size(url(id, $1)) }
                + n.pages.reduce(0) { $0 + bytesOnDisk($1) }
        }
        let own = ["splat", "json", "jpg", "canvas"].reduce(0) { $0 + size(url(id, $1)) }
        if let s = stack(id) {
            return own + size(url(id, "layers"))
                + s.layerIDs.reduce(0) { $0 + bytesOnDisk($1) + size(layerPictureURL($1)) }
        }
        return own
    }

    /// When a drawing's files were last written (its strokes), or nil.
    func strokesWritten(_ id: UUID) -> Date? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url(id, "splat").path)
        return attrs?[.modificationDate] as? Date
    }

    func thumbnail(_ id: UUID) -> UIImage? {
        UIImage(contentsOfFile: url(id, "jpg").path)
    }

    /// Saves the document's strokes and details. Call on the main thread:
    /// the strokes are encoded now, written in the background.
    func save(_ doc: StrokeDocument) {
        let size = doc.canvasSize
        // A drawing already listed keeps the date it was first saved (none
        // for one saved before that was kept); a new one starts now.
        let created: Date? = entries.first(where: { $0.id == doc.id }).map { $0.created } ?? Date()
        let entry = Entry(id: doc.id, name: doc.name, width: size.width, height: size.height, modified: doc.modified,
                          created: created)
        let data = doc.encoded()
        if let i = entries.firstIndex(where: { $0.id == doc.id }) { entries.remove(at: i) }
        entries.insert(entry, at: 0)
        entries.sort { $0.modified > $1.modified }
        if var n = notebook(ofPage: doc.id), doc.modified > n.modified {
            n.modified = doc.modified
            writeNotebook(n)
        } else if var s = stack(ofLayer: doc.id) {
            // A layer's change is its scrap's.
            if doc.modified > s.modified {
                s.modified = doc.modified
                writeStack(s)
            }
            if let i = entries.firstIndex(where: { $0.id == s.id }), doc.modified > entries[i].modified {
                entries[i].modified = doc.modified
                let scrap = entries[i], target = url(s.id, "json")
                entries.sort { $0.modified > $1.modified }
                rebuildItems()
                queue.async {
                    if let info = try? JSONEncoder().encode(scrap) { try? info.write(to: target, options: .atomic) }
                }
            }
        } else {
            rebuildItems()
        }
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
    /// The canvas is compressed as it is written, a few megabytes at a
    /// time, so a large one is never held twice.
    func saveCanvas(_ id: UUID, _ snapshot: CanvasSnapshot) {
        let target = url(id, "canvas")
        canvasQueue.async {
            let files = FileManager.default
            let partial = target.deletingPathExtension().appendingPathExtension("canvas-partial")
            files.createFile(atPath: partial.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: partial) else { return }
            var written = false
            do {
                let filter = try OutputFilter(.compress, using: .lzfse, bufferCapacity: 1 << 20) { chunk in
                    if let chunk = chunk { try handle.write(contentsOf: chunk) }
                }
                try filter.write(snapshot.header())
                let payload = snapshot.payload
                let piece = 8 << 20
                var at = payload.startIndex
                while at < payload.endIndex {
                    let next = min(at + piece, payload.endIndex)
                    try filter.write(payload[at..<next])
                    at = next
                }
                try filter.finalize()
                written = true
            } catch {}
            try? handle.close()
            guard written else { try? files.removeItem(at: partial); return }
            if files.fileExists(atPath: target.path) {
                if (try? files.replaceItemAt(target, withItemAt: partial)) == nil { try? files.removeItem(at: partial) }
            } else if (try? files.moveItem(at: partial, to: target)) == nil {
                try? files.removeItem(at: partial)
            }
        }
    }

    /// Runs `done` on the main queue once the canvases queued so far are written.
    func afterCanvasWrites(_ done: @escaping () -> Void) {
        canvasQueue.async { DispatchQueue.main.async(execute: done) }
    }

    /// The saved canvas, if there is one and it can be read (background).
    private func readCanvas(_ id: UUID) -> CanvasSnapshot? {
        guard let packed = try? Data(contentsOf: url(id, "canvas"), options: .mappedIfSafe) else { return nil }
        // Decompressed as a stream (as it is written); NSData's one-shot
        // form is kept for canvases it wrote.
        if let raw = Self.decompress(packed), let snap = CanvasSnapshot.decode(raw) { return snap }
        guard let raw = try? (packed as NSData).decompressed(using: .lzfse) else { return nil }
        return CanvasSnapshot.decode(raw as Data)
    }

    private static func decompress(_ packed: Data) -> Data? {
        var at = packed.startIndex
        guard let filter = try? InputFilter(.decompress, using: .lzfse, bufferCapacity: 1 << 20, readingFrom: { length in
            let end = min(at + length, packed.endIndex)
            defer { at = end }
            return end > at ? packed[at..<end] : nil
        }) else { return nil }
        var out = Data()
        do {
            while let page = try filter.readData(ofLength: 8 << 20) { out.append(page) }
        } catch { return nil }
        return out.isEmpty ? nil : out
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
        rebuildItems()
        let infoURL = url(id, "json")
        queue.async {
            if let info = try? JSONEncoder().encode(entry) { try? info.write(to: infoURL, options: .atomic) }
        }
    }

    func delete(_ id: UUID) {
        if let s = stack(id) {
            stacks.removeAll { $0.id == id }
            let file = url(id, "layers")
            queue.async { try? FileManager.default.removeItem(at: file) }
            for l in s.layerIDs { deleteLayerFiles(l) }
        }
        entries.removeAll { $0.id == id }
        rebuildItems()
        let urls = ["splat", "json", "jpg"].map { url(id, $0) }
        let canvas = url(id, "canvas")
        queue.async { for u in urls { try? FileManager.default.removeItem(at: u) } }
        canvasQueue.async { try? FileManager.default.removeItem(at: canvas) }
    }

    /// "Scrap N" (or another word), one more than the highest N in use
    /// among scraps and notebooks.
    func nextName(_ word: String = "Scrap") -> String {
        let prefix = word + " "
        let names = entries.map(\.name) + notebooks.map(\.name)
        let used = names.compactMap { name -> Int? in
            guard name.hasPrefix(prefix) else { return nil }
            return Int(name.dropFirst(prefix.count))
        }
        return "\(prefix)\((used.max() ?? 0) + 1)"
    }

    /// Waits for every queued write (when the app is about to be suspended).
    func flush() {
        queue.sync {}
        canvasQueue.sync {}
    }
}
