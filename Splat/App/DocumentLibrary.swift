// DocumentLibrary.swift
//
// Saved drawings and the Documents list. Each drawing is three files in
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

/// The Documents list, shown as a popover: a row per drawing with its
/// thumbnail, and under its name the canvas size, file size and last edit.
/// Tap one to open it; swipe to delete one that is not open; hold one to
/// rename it. + starts a new drawing.
final class DocumentListViewController: UITableViewController {

    private let library: DocumentLibrary
    private let currentID: () -> UUID?
    var onOpen: ((UUID) -> Void)?
    var onNew: (() -> Void)?
    var onRename: ((UUID, String) -> Void)?

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    private static let sizeFormat: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    init(library: DocumentLibrary, currentID: @escaping () -> UUID?) {
        self.library = library
        self.currentID = currentID
        super.init(style: .plain)
        title = "Documents"
        preferredContentSize = CGSize(width: 420, height: 560)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "doc")
        tableView.rowHeight = 92
        let add = UIBarButtonItem(systemItem: .add, primaryAction: UIAction { [weak self] _ in self?.onNew?() })
        add.accessibilityLabel = "New document"
        navigationItem.rightBarButtonItem = add
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tableView.reloadData()
    }

    func refresh() {
        if isViewLoaded { tableView.reloadData() }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        library.entries.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "doc", for: indexPath)
        let e = library.entries[indexPath.row]
        var content = UIListContentConfiguration.subtitleCell()
        content.text = e.name
        content.textProperties.font = .preferredFont(forTextStyle: .headline)
        let size = Self.sizeFormat.string(fromByteCount: Int64(library.fileSize(e.id)))
        content.secondaryText = "\(e.width) × \(e.height) px · \(size)\nEdited \(Self.dateFormat.string(from: e.modified))"
        content.secondaryTextProperties.numberOfLines = 2
        content.secondaryTextProperties.color = .secondaryLabel
        content.image = library.thumbnail(e.id) ?? UIImage(systemName: "photo")
        content.imageProperties.maximumSize = CGSize(width: 96, height: 72)
        content.imageProperties.reservedLayoutSize = CGSize(width: 96, height: 72)
        content.imageProperties.cornerRadius = 4
        content.imageToTextPadding = 12
        cell.contentConfiguration = content
        cell.accessoryType = e.id == currentID() ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let id = library.entries[indexPath.row].id
        if id != currentID() { onOpen?(id) }
    }

    override func tableView(_ tableView: UITableView,
                            trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let e = library.entries[indexPath.row]
        guard e.id != currentID() else { return nil }
        let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
            self?.confirmDelete(e, done: done)
        }
        return UISwipeActionsConfiguration(actions: [delete])
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
        let e = library.entries[indexPath.row]
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            var items: [UIMenuElement] = [
                UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in self?.askRename(e) },
            ]
            if e.id != self?.currentID() {
                items.append(UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    self?.confirmDelete(e, done: { _ in })
                })
            }
            return UIMenu(children: items)
        }
    }

    private func confirmDelete(_ e: DocumentLibrary.Entry, done: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: "Delete \(e.name)?", message: "The drawing and its strokes are removed.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done(false) })
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            self?.library.delete(e.id)
            self?.tableView.reloadData()
            done(true)
        })
        present(alert, animated: true)
    }

    private func askRename(_ e: DocumentLibrary.Entry) {
        let alert = UIAlertController(title: "Rename", message: nil, preferredStyle: .alert)
        alert.addTextField { f in f.text = e.name; f.clearButtonMode = .whileEditing }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Rename", style: .default) { [weak self, weak alert] _ in
            let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !name.isEmpty else { return }
            self?.library.rename(e.id, to: name)
            self?.onRename?(e.id, name)
            self?.tableView.reloadData()
        })
        present(alert, animated: true)
    }
}
