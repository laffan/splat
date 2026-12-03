// DocumentBrowser.swift
//
// Notebooks and scraps laid out on a desk: what the app opens to, and what
// Drawings returns to. Notebooks lie closed at the top, each drawn as a
// leather notebook the shape of its folded page (NotebookCover, from three
// pictures in Assets.xcassets/Notebook); the scraps lie in a loose pile
// under them, newest on top. Tap one to open it (a notebook at the page
// last open); hold a scrap for Export, Rename and Delete, a notebook for
// Decorate (paint its cover in oils, CoverDecoratorViewController), Rename
// and Delete. New starts a notebook or a scrap.

import MetalKit
import UIKit

final class DocumentBrowserViewController: UIViewController, UIContextMenuInteractionDelegate {

    private let library: DocumentLibrary
    private let currentID: () -> UUID?
    /// Opens a scrap.
    var onOpen: ((UUID) -> Void)?
    var onOpenNotebook: ((UUID) -> Void)?
    /// New: true for a notebook, false for a scrap.
    var onNew: ((Bool) -> Void)?
    var onRename: ((UUID, String) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onDeleteNotebook: ((UUID) -> Void)?
    /// Decorate a notebook's cover.
    var onDecorate: ((UUID) -> Void)?
    /// Export a drawing: JPEG with the paper, or a transparent PNG. The
    /// view is where the share sheet points.
    var onExport: ((UUID, Bool, UIView) -> Void)?

    private let scroll = UIScrollView()
    private let desk = UIView()
    private var notebookViews: [DeskItemView] = []
    private var scrapViews: [DeskItemView] = []
    private var laidOutWidth: CGFloat = 0
    private let emptyLabel = UILabel()
    private let busyLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    /// Covers drawn so far, by notebook, shape, size and decoration.
    private let covers = NSCache<NSString, UIImage>()

    /// The desk: a dark, warm brown.
    static let background = UIColor(red: 0.2, green: 0.155, blue: 0.12, alpha: 1)
    /// A closed notebook's long edge, and a scrap's, in points.
    static let notebookLongEdge: CGFloat = 500
    static let scrapLongEdge: CGFloat = 300

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    init(library: DocumentLibrary, currentID: @escaping () -> UUID?) {
        self.library = library
        self.currentID = currentID
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = Self.background

        let title = UILabel()
        title.text = "Drawings"
        title.font = .systemFont(ofSize: 30, weight: .bold)
        title.textColor = .white

        var newConfig = UIButton.Configuration.filled()
        newConfig.title = "New"
        newConfig.image = UIImage(systemName: "plus")
        newConfig.imagePadding = 6
        newConfig.cornerStyle = .capsule
        newConfig.baseBackgroundColor = UIColor(white: 1, alpha: 0.18)
        newConfig.baseForegroundColor = .white
        let newButton = UIButton(configuration: newConfig)
        newButton.menu = UIMenu(children: [
            UIAction(title: "New Notebook", subtitle: "Pages of one size",
                     image: UIImage(systemName: "book.closed")) { [weak self] _ in self?.onNew?(true) },
            UIAction(title: "New Scrap", subtitle: "One drawing, any size",
                     image: UIImage(systemName: "doc")) { [weak self] _ in self?.onNew?(false) },
        ])
        newButton.showsMenuAsPrimaryAction = true
        newButton.accessibilityLabel = "New notebook or scrap"

        busyLabel.font = .systemFont(ofSize: 15)
        busyLabel.textColor = UIColor(white: 0.75, alpha: 1)
        spinner.color = UIColor(white: 0.75, alpha: 1)
        spinner.hidesWhenStopped = true
        let busy = UIStackView(arrangedSubviews: [spinner, busyLabel])
        busy.spacing = 8
        busy.alignment = .center

        let header = UIStackView(arrangedSubviews: [title, UIView(), busy, newButton])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = 16
        header.translatesAutoresizingMaskIntoConstraints = false

        scroll.alwaysBounceVertical = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(desk)
        view.addSubview(scroll)
        view.addSubview(header)

        emptyLabel.text = "Nothing here yet. New starts a notebook or a scrap."
        emptyLabel.textColor = UIColor(white: 0.7, alpha: 1)
        emptyLabel.font = .systemFont(ofSize: 17)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)

        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: g.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 24),
            header.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -24),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        refresh()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if scroll.bounds.width != laidOutWidth { layoutDesk() }
    }

    func refresh() {
        guard isViewLoaded else { return }
        for v in notebookViews + scrapViews { v.removeFromSuperview() }
        let current = currentID()
        notebookViews = []
        scrapViews = []
        for item in library.items {
            switch item {
            case .notebook(let n):
                let v = DeskItemView(item: item)
                let pages = n.pages.count == 1 ? "1 page" : "\(n.pages.count) pages"
                v.showNotebook(name: n.name, detail: "\(pages) · \(Self.sizeText(n)) · \(Self.dateFormat.string(from: n.modified))",
                               current: current.map { n.pages.contains($0) } ?? false)
                notebookViews.append(v)
            case .scrap(let e):
                let v = DeskItemView(item: item)
                v.showScrap(name: e.name, detail: "\(e.width) × \(e.height) · \(Self.dateFormat.string(from: e.modified))",
                            image: library.thumbnail(e.id), aspect: CGFloat(e.width) / CGFloat(max(e.height, 1)),
                            current: e.id == current)
                scrapViews.append(v)
            }
        }
        // Older scraps first, so the newer ones lie on top of them.
        for v in notebookViews + scrapViews.reversed() {
            v.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(itemTapped(_:))))
            v.addInteraction(UIContextMenuInteraction(delegate: self))
            desk.addSubview(v)
        }
        emptyLabel.isHidden = !library.items.isEmpty
        layoutDesk()
    }

    /// A notebook's page size: inches at its dpi when it was made to a
    /// print size, otherwise pixels.
    private static func sizeText(_ n: DocumentLibrary.Notebook) -> String {
        if let dpi = n.dpi, dpi > 0 {
            func inches(_ px: Float) -> String {
                let v = px / dpi
                return v == v.rounded() ? "\(Int(v))" : String(format: "%.2f", Double(v))
                    .replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
            }
            return "\(inches(n.width / 2)) × \(inches(n.height)) in at \(Int(dpi)) dpi"
        }
        let c = n.canvasSize
        return "\(c.width) × \(c.height)"
    }

    /// A line beside New while a drawing is being prepared (nil hides it).
    func setBusy(_ text: String?) {
        guard isViewLoaded else { return }
        busyLabel.text = text
        if text == nil { spinner.stopAnimating() } else { spinner.startAnimating() }
    }

    // MARK: The desk

    /// Notebooks in centred rows at the top; under them the scraps, in
    /// overlapping rows, each turned a little.
    private func layoutDesk() {
        let width = scroll.bounds.width
        guard width > 0 else { return }
        laidOutWidth = width
        let margin: CGFloat = 32, gap: CGFloat = 40
        let usable = width - 2 * margin
        var y: CGFloat = 24
        let scale = view.window?.screen.scale ?? traitCollection.displayScale

        // Notebooks.
        let longEdge = min(Self.notebookLongEdge, usable)
        var row: [(DeskItemView, CGSize)] = []
        func placeRow() {
            guard !row.isEmpty else { return }
            let total = row.reduce(0) { $0 + $1.1.width } + gap * CGFloat(row.count - 1)
            var x = (width - total) / 2
            let height = row.map { $0.1.height }.max() ?? 0
            for (v, size) in row {
                v.frame = CGRect(x: x, y: y + height - size.height, width: size.width, height: size.height)
                x += size.width + gap
            }
            y += height + gap
            row = []
        }
        var rowWidth: CGFloat = 0
        for v in notebookViews {
            guard case .notebook(let n) = v.item else { continue }
            let cover = coverImage(n, longEdge: longEdge, scale: scale)
            let size = v.setCover(cover)
            if !row.isEmpty && rowWidth + gap + size.width > usable { placeRow(); rowWidth = 0 }
            rowWidth += (row.isEmpty ? 0 : gap) + size.width
            row.append((v, size))
        }
        placeRow()

        // Scraps: rows from the left, each card over the right of the one
        // before it, the rows overlapping too; the newest first.
        if !notebookViews.isEmpty && !scrapViews.isEmpty { y += 8 }
        var pile: [[(DeskItemView, CGSize)]] = [[]]
        var x: CGFloat = 0
        for v in scrapViews {
            let size = v.cardSize(longEdge: Self.scrapLongEdge)
            if !pile[pile.count - 1].isEmpty && x + size.width > usable {
                pile.append([])
                x = 0
            }
            pile[pile.count - 1].append((v, size))
            x += size.width * 0.74
        }
        for cards in pile where !cards.isEmpty {
            let span = cards.dropLast().reduce(0) { $0 + $1.1.width * 0.74 } + (cards.last?.1.width ?? 0)
            var cx = (width - span) / 2
            let height = cards.map { $0.1.height }.max() ?? 0
            for (v, size) in cards {
                let j = v.jitter
                v.transform = .identity
                v.bounds = CGRect(origin: .zero, size: size)
                v.center = CGPoint(x: cx + size.width / 2 + j.x, y: y + height / 2 + j.y)
                v.transform = CGAffineTransform(rotationAngle: j.angle)
                cx += size.width * 0.74
            }
            y += height * 0.78
        }
        if !scrapViews.isEmpty { y += Self.scrapLongEdge * 0.22 + 24 }
        desk.frame = CGRect(x: 0, y: 0, width: width, height: y + 24)
        scroll.contentSize = desk.frame.size
    }

    /// A notebook's cover, drawn to the shape of its folded page, with
    /// its decoration if it has one.
    private func coverImage(_ n: DocumentLibrary.Notebook, longEdge: CGFloat, scale: CGFloat) -> UIImage? {
        let aspect = n.foldedAspect
        let key = "\(n.id)-\(n.cover?.timeIntervalSince1970 ?? 0)-\(aspect)-\(longEdge)-\(scale)" as NSString
        if let image = covers.object(forKey: key) { return image }
        let image = NotebookCover.image(aspect: aspect, longEdge: longEdge, decoration: library.coverImage(n.id),
                                        scale: scale)
        if let image = image { covers.setObject(image, forKey: key) }
        return image
    }

    @objc private func itemTapped(_ g: UITapGestureRecognizer) {
        guard let v = g.view as? DeskItemView else { return }
        switch v.item {
        case .notebook(let n): onOpenNotebook?(n.id)
        case .scrap(let e): onOpen?(e.id)
        }
    }

    // MARK: Menus

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let v = interaction.view as? DeskItemView else { return nil }
        switch v.item {
        case .notebook(let n):
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                UIMenu(children: [
                    UIAction(title: "Decorate", image: UIImage(systemName: "paintbrush.pointed")) { _ in
                        self?.onDecorate?(n.id)
                    },
                    UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in self?.askRenameNotebook(n) },
                    UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                        self?.confirmDeleteNotebook(n)
                    },
                ])
            }
        case .scrap(let e):
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self, weak v] _ in
                let source: () -> UIView = { v ?? self?.view ?? UIView() }
                let export = UIMenu(title: "Export", image: UIImage(systemName: "square.and.arrow.up"), children: [
                    UIAction(title: "JPEG with paper") { _ in self?.onExport?(e.id, false, source()) },
                    UIAction(title: "PNG, transparent") { _ in self?.onExport?(e.id, true, source()) },
                ])
                return UIMenu(children: [
                    export,
                    UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in self?.askRename(e) },
                    UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                        self?.confirmDelete(e)
                    },
                ])
            }
        }
    }

    private func confirmDelete(_ e: DocumentLibrary.Entry) {
        let alert = UIAlertController(title: "Delete \(e.name)?", message: "The drawing and its strokes are removed.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            self?.onDelete?(e.id)
            self?.refresh()
        })
        present(alert, animated: true)
    }

    private func confirmDeleteNotebook(_ n: DocumentLibrary.Notebook) {
        let pages = n.pages.count == 1 ? "its page" : "all \(n.pages.count) of its pages"
        let alert = UIAlertController(title: "Delete \(n.name)?", message: "The notebook and \(pages) are removed.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            self?.onDeleteNotebook?(n.id)
            self?.refresh()
        })
        present(alert, animated: true)
    }

    private func askRenameNotebook(_ n: DocumentLibrary.Notebook) {
        let alert = UIAlertController(title: "Rename", message: nil, preferredStyle: .alert)
        alert.addTextField { f in f.text = n.name; f.clearButtonMode = .whileEditing }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Rename", style: .default) { [weak self, weak alert] _ in
            let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !name.isEmpty else { return }
            self?.library.renameNotebook(n.id, to: name)
            self?.refresh()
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
            self?.refresh()
        })
        present(alert, animated: true)
    }
}

/// One thing on the desk. A notebook is its cover with its name and
/// details under it; a scrap is its picture on a card of paper with a
/// wide bottom margin that holds its name, like an instant photo.
private final class DeskItemView: UIView {
    let item: DocumentLibrary.Item
    private let imageView = UIImageView()
    private let nameLabel = UILabel()
    private let detailLabel = UILabel()
    private var aspect: CGFloat = 1
    private var current = false

    /// A scrap card's margins: the sides and top, and the bottom.
    private static let border: CGFloat = 10
    private static let caption: CGFloat = 50
    /// Room under a notebook for its name and details.
    private static let labels: CGFloat = 48

    init(item: DocumentLibrary.Item) {
        self.item = item
        super.init(frame: .zero)
        addSubview(imageView)
        addSubview(nameLabel)
        addSubview(detailLabel)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func showNotebook(name: String, detail: String, current: Bool) {
        self.current = current
        nameLabel.text = name
        nameLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        nameLabel.textColor = .white
        nameLabel.textAlignment = .center
        detailLabel.text = detail
        detailLabel.font = .systemFont(ofSize: 13)
        detailLabel.textColor = UIColor(white: 1, alpha: 0.6)
        detailLabel.textAlignment = .center
        imageView.contentMode = .scaleToFill
        // The open notebook's cover glows a little.
        imageView.layer.shadowColor = current ? UIColor(red: 1, green: 0.93, blue: 0.75, alpha: 1).cgColor
            : UIColor.black.cgColor
        imageView.layer.shadowOpacity = current ? 0.55 : 0.6
        imageView.layer.shadowRadius = current ? 18 : 14
        imageView.layer.shadowOffset = current ? .zero : CGSize(width: 0, height: 10)
        accessibilityLabel = "Notebook " + name
        accessibilityValue = current ? "Open" : nil
    }

    /// Lays a notebook out around its cover; returns its whole size.
    func setCover(_ image: UIImage?) -> CGSize {
        imageView.image = image
        let size = image?.size ?? CGSize(width: 300, height: 400)
        imageView.frame = CGRect(origin: .zero, size: size)
        nameLabel.frame = CGRect(x: 0, y: size.height + 8, width: size.width, height: 22)
        detailLabel.frame = CGRect(x: 0, y: size.height + 30, width: size.width, height: 18)
        return CGSize(width: size.width, height: size.height + Self.labels)
    }

    func showScrap(name: String, detail: String, image: UIImage?, aspect: CGFloat, current: Bool) {
        self.aspect = aspect > 0 ? aspect : 1
        self.current = current
        backgroundColor = UIColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.45
        layer.shadowRadius = 6
        layer.shadowOffset = CGSize(width: 0, height: 4)
        layer.borderWidth = current ? 3 : 0
        layer.borderColor = UIColor(red: 1, green: 0.8, blue: 0.35, alpha: 1).cgColor
        imageView.image = image ?? UIImage(systemName: "scribble")
        imageView.contentMode = image == nil ? .center : .scaleAspectFill
        imageView.tintColor = UIColor(white: 0.6, alpha: 1)
        imageView.backgroundColor = UIColor(white: 0.93, alpha: 1)
        imageView.clipsToBounds = true
        nameLabel.text = name
        nameLabel.font = UIFont(name: "Noteworthy-Bold", size: 17) ?? .systemFont(ofSize: 16, weight: .semibold)
        nameLabel.textColor = UIColor(white: 0.18, alpha: 1)
        // At the right: the newer card beside it lies over its left.
        nameLabel.textAlignment = .right
        detailLabel.text = detail
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = UIColor(white: 0.45, alpha: 1)
        detailLabel.textAlignment = .right
        accessibilityLabel = "Scrap " + name
        accessibilityValue = current ? "Open" : nil
    }

    /// A scrap card's size: its long edge `longEdge`, the picture inside
    /// keeping the scrap's shape.
    func cardSize(longEdge: CGFloat) -> CGSize {
        let b = Self.border, c = Self.caption
        var picture: CGSize
        if aspect >= 1 {
            let w = longEdge - 2 * b
            picture = CGSize(width: w, height: w / aspect)
            if picture.height + b + c > longEdge { picture = CGSize(width: (longEdge - b - c) * aspect, height: longEdge - b - c) }
        } else {
            let h = longEdge - b - c
            picture = CGSize(width: h * aspect, height: h)
        }
        // A very thin scrap still gets room for its name.
        picture.width = max(picture.width, 120)
        imageView.frame = CGRect(x: b, y: b, width: picture.width, height: picture.height)
        nameLabel.frame = CGRect(x: b + 2, y: b + picture.height + 6, width: picture.width - 4, height: 24)
        detailLabel.frame = CGRect(x: b + 2, y: b + picture.height + 29, width: picture.width - 4, height: 14)
        return CGSize(width: picture.width + 2 * b, height: picture.height + b + c)
    }

    /// How far this scrap lies off its place in the pile, and its turn:
    /// the same every time for the same scrap.
    var jitter: (x: CGFloat, y: CGFloat, angle: CGFloat) {
        guard case .scrap(let e) = item else { return (0, 0, 0) }
        let u = e.id.uuid
        func unit(_ b: UInt8) -> CGFloat { CGFloat(b) / 255 * 2 - 1 }
        return (unit(u.0) * 10, unit(u.1) * 8, unit(u.2) * 3.5 * .pi / 180)
    }

}

/// Where the parts of one notebook picture are, in its pixels (generated
/// by art/prepare_notebooks.py): the cover with its page edge (`body`,
/// whose shape is the folded page's), the leather a decoration is painted
/// on (`face`), the radius of the rounded corners, and the nine-slice caps
/// that hold the spine, ribbon, band and corners, which never stretch.
struct NotebookArt {
    let name: String
    let size: CGSize
    let body: CGRect
    let face: CGRect
    let cornerRadius: CGFloat
    let caps: UIEdgeInsets
}

/// A closed notebook drawn to the shape of its folded page: the picture
/// nearest that shape, nine-sliced so its plain leather stretches and the
/// rest keeps its proportions; then, for a decorated one, its paint on the
/// face and the elastic band drawn again over the paint.
enum NotebookCover {
    // BEGIN GENERATED notebook art (art/prepare_notebooks.py)
    static let art: [NotebookArt] = [
        NotebookArt(name: "notebook-square", size: CGSize(width: 935, height: 1114),
                    body: CGRect(x: 2, y: 10, width: 931, height: 1010),
                    face: CGRect(x: 51, y: 10, width: 882, height: 978),
                    cornerRadius: 67,
                    caps: UIEdgeInsets(top: 87, left: 116, bottom: 171, right: 205)),
        NotebookArt(name: "notebook-landscape", size: CGSize(width: 1184, height: 957),
                    body: CGRect(x: 2, y: 12, width: 1180, height: 842),
                    face: CGRect(x: 31, y: 12, width: 1138, height: 818),
                    cornerRadius: 59,
                    caps: UIEdgeInsets(top: 81, left: 159, bottom: 172, right: 202)),
        NotebookArt(name: "notebook-portrait", size: CGSize(width: 785, height: 1260),
                    body: CGRect(x: 2, y: 10, width: 781, height: 1153),
                    face: CGRect(x: 38, y: 10, width: 722, height: 1138),
                    cornerRadius: 67,
                    caps: UIEdgeInsets(top: 87, left: 116, bottom: 174, right: 182)),
    ]
    // END GENERATED notebook art

    /// One picture fitted to one shape and size (points).
    struct Layout {
        let art: NotebookArt
        /// Points per picture pixel, and the extra the middle stretches by.
        let k: CGFloat
        let extra: CGSize

        var size: CGSize { CGSize(width: art.size.width * k + extra.width, height: art.size.height * k + extra.height) }

        func x(_ v: CGFloat) -> CGFloat {
            let c = art.caps, w = art.size.width
            if v <= c.left { return v * k }
            if v >= w - c.right { return v * k + extra.width }
            return v * k + (v - c.left) / (w - c.left - c.right) * extra.width
        }

        func y(_ v: CGFloat) -> CGFloat {
            let c = art.caps, h = art.size.height
            if v <= c.top { return v * k }
            if v >= h - c.bottom { return v * k + extra.height }
            return v * k + (v - c.top) / (h - c.top - c.bottom) * extra.height
        }

        func map(_ r: CGRect) -> CGRect {
            CGRect(x: x(r.minX), y: y(r.minY), width: x(r.maxX) - x(r.minX), height: y(r.maxY) - y(r.minY))
        }

        var body: CGRect { map(art.body) }
        var face: CGRect { map(art.face) }

        /// The face's outline: square at the spine, rounded at the right
        /// as the cover is, and cut off along the bottom by the page edge.
        var faceOutline: UIBezierPath {
            let f = face, b = body
            let r = min(art.cornerRadius * k, f.width / 2, f.height / 2)
            let path = UIBezierPath()
            path.move(to: CGPoint(x: f.minX, y: f.minY))
            path.addLine(to: CGPoint(x: f.maxX - r, y: f.minY))
            path.addArc(withCenter: CGPoint(x: f.maxX - r, y: f.minY + r), radius: r,
                        startAngle: -.pi / 2, endAngle: 0, clockwise: true)
            // The bottom corner's circle is the cover's, under the page edge.
            let centre = CGPoint(x: f.maxX - r, y: max(b.maxY - r, f.minY + r))
            let dy = f.maxY - centre.y
            if dy > 0 && dy < r {
                path.addLine(to: CGPoint(x: f.maxX, y: centre.y))
                path.addArc(withCenter: centre, radius: r, startAngle: 0, endAngle: asin(dy / r), clockwise: true)
            } else {
                path.addLine(to: CGPoint(x: f.maxX, y: f.maxY))
            }
            path.addLine(to: CGPoint(x: f.minX, y: f.maxY))
            path.close()
            return path
        }
    }

    private static func bodyAspect(_ a: NotebookArt) -> CGFloat { a.body.width / a.body.height }

    /// The picture whose cover is nearest `aspect` (width over height).
    static func picture(for aspect: CGFloat) -> NotebookArt {
        art.min { abs(log(bodyAspect($0) / aspect)) < abs(log(bodyAspect($1) / aspect)) }!
    }

    /// The cover `aspect` wide for its height, its long edge `longEdge`.
    static func layout(aspect: CGFloat, longEdge: CGFloat) -> Layout {
        let aspect = min(max(aspect, 0.1), 10)
        let a = picture(for: aspect)
        let bw = aspect >= 1 ? longEdge : longEdge * aspect
        let bh = aspect >= 1 ? longEdge / aspect : longEdge
        // The picture is scaled to fit the shape, then its middle stretched
        // the rest of the way: it is never squeezed.
        let k = min(bw / a.body.width, bh / a.body.height)
        return Layout(art: a, k: k, extra: CGSize(width: bw - a.body.width * k, height: bh - a.body.height * k))
    }

    /// Draws the nine pieces of `image` (a picture the size of the art)
    /// into the current context, their edges on whole pixels so no seam
    /// shows between them.
    static func drawSlices(_ image: CGImage, _ l: Layout, scale: CGFloat) {
        let a = l.art, c = a.caps, w = a.size.width, h = a.size.height
        func px(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
        let xs: [(CGFloat, CGFloat)] = [(0, c.left), (c.left, w - c.right), (w - c.right, w)]
        let ys: [(CGFloat, CGFloat)] = [(0, c.top), (c.top, h - c.bottom), (h - c.bottom, h)]
        for (x0, x1) in xs {
            for (y0, y1) in ys {
                guard x1 > x0, y1 > y0,
                      let piece = image.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)) else { continue }
                let dx0 = px(l.x(x0)), dx1 = px(l.x(x1)), dy0 = px(l.y(y0)), dy1 = px(l.y(y1))
                UIImage(cgImage: piece).draw(in: CGRect(x: dx0, y: dy0, width: dx1 - dx0, height: dy1 - dy0))
            }
        }
    }

    /// The cover as a picture (points at `scale`), with `decoration`, a
    /// picture of the face's paint, laid on its face under the band.
    static func image(aspect: CGFloat, longEdge: CGFloat, decoration: UIImage?, scale: CGFloat) -> UIImage? {
        let l = layout(aspect: aspect, longEdge: longEdge)
        guard let cover = UIImage(named: l.art.name)?.cgImage else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let size = CGSize(width: ceil(l.size.width), height: ceil(l.size.height))
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            drawSlices(cover, l, scale: scale)
            guard let paint = decoration else { return }
            ctx.cgContext.saveGState()
            l.faceOutline.addClip()
            paint.draw(in: l.face)
            ctx.cgContext.restoreGState()
            if let band = UIImage(named: l.art.name + "-band")?.cgImage { drawSlices(band, l, scale: scale) }
        }
    }
}

/// Decorate: a notebook's cover, closed, to paint on in oils, with the oil
/// brush's settings at the left (Size, Paint, Density and the Solvent) and
/// the colour across the top, as on the canvas. The face of the cover is a
/// small canvas of its own over the leather; the band lies over it. Done
/// keeps the paint (a transparent picture, and its strokes so it can be
/// carried on later); Cancel leaves the cover as it was.
final class CoverDecoratorViewController: UIViewController {
    /// The oil brush to start with: radius (px), paint, density, colour.
    struct Oil {
        var radius: Float
        var load: Float
        var density: Float
        var color: UIColor
    }

    var onDone: (() -> Void)?
    /// The brush as it was left, to carry back to the canvas's oil brush.
    var onBrushChanged: ((Oil) -> Void)?

    private let library: DocumentLibrary
    private let notebook: DocumentLibrary.Notebook
    private let device: MTLDevice
    private var oil: Oil
    private var solvent = false
    private var renderer: Renderer?
    private var canvas: CanvasView?
    private let layout: NotebookCover.Layout
    private let coverView = UIImageView()
    private let bandView = UIImageView()
    private let stage = UIView()
    private let faceMask = CAShapeLayer()
    private var startedAt = Date()

    private let sizeScrub = ScrubControl(title: "Size")
    private let paintScrub = ScrubControl(title: "Paint")
    private let densityScrub = ScrubControl(title: "Density")
    private let solventButton = UIButton(type: .system)
    private let colorWell = ColorSwatchButton()
    private let colorStrip = HueLightnessStrip()
    private let saturationScrub = ScrubControl(title: "Sat")

    private static let sizeRange: ClosedRange<Float> = 3...400
    /// The cover's long edge in the decorator's own pixels: the face's
    /// canvas is the face at this size, whatever the screen.
    private static let longEdge: CGFloat = 1000

    init(library: DocumentLibrary, notebook: DocumentLibrary.Notebook, device: MTLDevice, oil: Oil) {
        self.library = library
        self.notebook = notebook
        self.device = device
        self.oil = oil
        layout = NotebookCover.layout(aspect: notebook.foldedAspect, longEdge: Self.longEdge)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = DocumentBrowserViewController.background

        // The top bar: Cancel, the title, the colour, Undo and Done.
        var cancelConfig = UIButton.Configuration.plain()
        cancelConfig.title = "Cancel"
        let cancel = UIButton(configuration: cancelConfig, primaryAction: UIAction { [weak self] _ in
            self?.cancelTapped()
        })
        var doneConfig = UIButton.Configuration.filled()
        doneConfig.title = "Done"
        doneConfig.cornerStyle = .capsule
        let done = UIButton(configuration: doneConfig, primaryAction: UIAction { [weak self] _ in
            self?.doneTapped()
        })
        var undoConfig = UIButton.Configuration.plain()
        undoConfig.image = UIImage(systemName: "arrow.uturn.backward")
        let undo = UIButton(configuration: undoConfig, primaryAction: UIAction { [weak self] _ in
            self?.renderer?.undo()
        })
        undo.accessibilityLabel = "Undo"
        let title = UILabel()
        title.text = "Decorate \(notebook.name)"
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.textColor = .white
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        colorWell.accessibilityLabel = "Colour"
        colorWell.addAction(UIAction { [weak self] _ in self?.wellChanged() }, for: .valueChanged)
        colorStrip.addAction(UIAction { [weak self] _ in self?.stripChanged() }, for: .valueChanged)
        colorStrip.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let stripWidth = colorStrip.widthAnchor.constraint(equalToConstant: 400)
        stripWidth.priority = .defaultHigh
        stripWidth.isActive = true
        colorStrip.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        saturationScrub.format = { String(format: "%.0f%%", $0 * 100) }
        saturationScrub.value = 1
        saturationScrub.addAction(UIAction { [weak self] _ in self?.stripChanged() }, for: .valueChanged)
        saturationScrub.widthAnchor.constraint(equalToConstant: 52).isActive = true
        let colorRow = UIStackView(arrangedSubviews: [colorWell, colorStrip, saturationScrub])
        colorRow.spacing = 6
        colorRow.alignment = .center
        colorRow.backgroundColor = BarView.fill
        colorRow.layer.cornerRadius = 22
        colorRow.layer.cornerCurve = .continuous
        colorRow.isLayoutMarginsRelativeArrangement = true
        colorRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 6)

        let bar = UIStackView(arrangedSubviews: [cancel, title, UIView(), colorRow, undo, done])
        bar.spacing = 12
        bar.alignment = .center
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)

        // The oil brush's settings, down the left.
        let range = Self.sizeRange
        sizeScrub.format = { v in String(format: "%.0f px", Self.radius(forSlider: v, range: range) * 2) }
        sizeScrub.value = Self.slider(forRadius: oil.radius, range: range)
        paintScrub.value = oil.load
        densityScrub.value = oil.density
        for (scrub, action) in [(sizeScrub, #selector(sizeChanged)), (paintScrub, #selector(paintChanged)),
                                (densityScrub, #selector(densityChanged))] {
            scrub.addTarget(self, action: action, for: .valueChanged)
            scrub.widthAnchor.constraint(equalToConstant: 64).isActive = true
            scrub.heightAnchor.constraint(equalToConstant: 48).isActive = true
        }
        solventButton.setImage(UIImage(systemName: "drop.fill"), for: .normal)
        solventButton.accessibilityLabel = "Solvent"
        solventButton.accessibilityHint = "Lifts the paint off instead of laying it on."
        solventButton.addAction(UIAction { [weak self] _ in self?.toggleSolvent() }, for: .touchUpInside)
        solventButton.widthAnchor.constraint(equalToConstant: 64).isActive = true
        solventButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        solventButton.layer.cornerRadius = 10
        let tools = UIStackView(arrangedSubviews: [sizeScrub, paintScrub, densityScrub, solventButton])
        tools.axis = .vertical
        tools.spacing = 8
        tools.alignment = .center
        tools.backgroundColor = BarView.fill
        tools.layer.cornerRadius = 16
        tools.isLayoutMarginsRelativeArrangement = true
        tools.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 6, bottom: 10, trailing: 6)
        tools.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tools)

        let hint = UILabel()
        hint.text = "Paint on the cover with Apple Pencil."
        hint.font = .preferredFont(forTextStyle: .footnote)
        hint.textColor = UIColor(white: 1, alpha: 0.55)
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hint)

        stage.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stage)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: g.topAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -16),
            tools.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12),
            tools.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            stage.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 12),
            stage.leadingAnchor.constraint(equalTo: tools.trailingAnchor, constant: 12),
            stage.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -12),
            stage.bottomAnchor.constraint(equalTo: hint.topAnchor, constant: -8),
            hint.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            hint.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -8),
        ])

        // The cover, the face's canvas over it, the band over that.
        let faceSize = (width: max(Int(layout.face.width.rounded()), 16), height: max(Int(layout.face.height.rounded()), 16))
        coverView.image = NotebookCover.image(aspect: notebook.foldedAspect, longEdge: Self.longEdge,
                                              decoration: nil, scale: 1)
        coverView.layer.shadowColor = UIColor.black.cgColor
        coverView.layer.shadowOpacity = 0.6
        coverView.layer.shadowRadius = 16
        coverView.layer.shadowOffset = CGSize(width: 0, height: 10)
        stage.addSubview(coverView)
        if let r = Renderer(device: device) {
            let c = CanvasView(frame: .zero, device: device)
            c.renderer = r
            c.delegate = r
            c.isOpaque = false
            c.layer.isOpaque = false
            c.backgroundColor = .clear
            c.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            c.layer.mask = faceMask
            // The leather under the paint, as the canvas's paper.
            if let leather = faceLeather(width: faceSize.width, height: faceSize.height) {
                r.setBackdrop(leather, width: faceSize.width, height: faceSize.height)
            }
            if let saved = library.coverStrokes(notebook.id) {
                r.load(saved)
            } else {
                _ = r.newDocument(scale: 1, name: "Cover", size: SIMD2<Float>(Float(faceSize.width), Float(faceSize.height)))
            }
            startedAt = r.latestDocument.modified
            stage.addSubview(c)
            renderer = r
            canvas = c
        }
        bandView.image = bandImage()
        bandView.isUserInteractionEnabled = false
        stage.addSubview(bandView)

        showColor(oil.color)
        updateSolvent()
        pushTool()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let box = stage.bounds.insetBy(dx: 12, dy: 12)
        let size = layout.size
        guard box.width > 0, box.height > 0, size.width > 0 else { return }
        let f = min(box.width / size.width, box.height / size.height)
        let frame = CGRect(x: box.midX - size.width * f / 2, y: box.midY - size.height * f / 2,
                           width: size.width * f, height: size.height * f)
        coverView.frame = frame
        bandView.frame = frame
        let face = layout.face
        let faceFrame = CGRect(x: frame.minX + face.minX * f, y: frame.minY + face.minY * f,
                               width: face.width * f, height: face.height * f)
        canvas?.frame = faceFrame
        faceMask.frame = CGRect(origin: .zero, size: faceFrame.size)
        let outline = layout.faceOutline
        outline.apply(CGAffineTransform(translationX: -face.minX, y: -face.minY))
        outline.apply(CGAffineTransform(scaleX: f, y: f))
        faceMask.path = outline.cgPath
    }

    /// The leather of the face, undecorated, as RGBA (straight alpha):
    /// the canvas's backdrop.
    private func faceLeather(width: Int, height: Int) -> [UInt8]? {
        guard let cover = NotebookCover.image(aspect: notebook.foldedAspect, longEdge: Self.longEdge,
                                              decoration: nil, scale: 1)?.cgImage,
              let face = cover.cropping(to: layout.face.integral),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var px = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = px.withUnsafeMutableBytes { b in
            guard let ctx = CGContext(data: b.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(face, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        // Back to straight alpha (only the rounded corner's edge is partly clear).
        for i in stride(from: 0, to: px.count, by: 4) {
            let a = Int(px[i + 3])
            guard a > 0 && a < 255 else { continue }
            for c in 0..<3 { px[i + c] = UInt8(min(255, Int(px[i + c]) * 255 / a)) }
        }
        return px
    }

    /// The band alone, nine-sliced as the cover is.
    private func bandImage() -> UIImage? {
        let l = layout
        guard let band = UIImage(named: l.art.name + "-band")?.cgImage else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let size = CGSize(width: ceil(l.size.width), height: ceil(l.size.height))
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            NotebookCover.drawSlices(band, l, scale: 1)
        }
    }

    // MARK: Brush

    private func pushTool() {
        renderer?.tool = ToolState(kind: .oil, radius: oil.radius, load: oil.load, water: 0, presence: 0.5,
                                   paintDensity: oil.density, color: Self.linear(oil.color), erase: solvent)
        onBrushChanged?(oil)
    }

    @objc private func sizeChanged() {
        oil.radius = Self.radius(forSlider: sizeScrub.value, range: Self.sizeRange)
        pushTool()
    }

    @objc private func paintChanged() {
        oil.load = paintScrub.value
        pushTool()
    }

    @objc private func densityChanged() {
        oil.density = densityScrub.value
        pushTool()
    }

    private func toggleSolvent() {
        solvent.toggle()
        updateSolvent()
        pushTool()
    }

    private func updateSolvent() {
        solventButton.backgroundColor = solvent ? UIColor.tintColor.withAlphaComponent(0.3) : .clear
        solventButton.accessibilityTraits = solvent ? [.button, .selected] : .button
    }

    private static func slider(forRadius r: Float, range: ClosedRange<Float>) -> Float {
        let lo = range.lowerBound, hi = range.upperBound
        return Float(log(Double(max(r, lo) / lo)) / log(Double(hi / lo)))
    }

    private static func radius(forSlider v: Float, range: ClosedRange<Float>) -> Float {
        let lo = range.lowerBound, hi = range.upperBound
        return lo * Float(pow(Double(hi / lo), Double(v)))
    }

    /// UIColor -> linear sRGB, clamped to the sRGB gamut.
    private static func linear(_ c: UIColor) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        func lin(_ x: CGFloat) -> Float {
            let v = Float(min(max(x, 0), 1))
            return v <= 0.04045 ? v / 12.92 : Float(pow(Double((v + 0.055) / 1.055), 2.4))
        }
        return SIMD3<Float>(lin(r), lin(g), lin(b))
    }

    // MARK: Colour

    private func showColor(_ c: UIColor) {
        colorWell.selectedColor = c
        let hsl = HueLightnessStrip.hsl(of: c)
        if hsl.l > 0.002 && hsl.l < 0.998 {
            if hsl.s > 0.002 { colorStrip.hue = hsl.h }
            saturationScrub.value = Float(hsl.s)
        }
        colorStrip.lightness = hsl.l
        colorStrip.saturation = CGFloat(saturationScrub.value)
    }

    private func wellChanged() {
        guard let c = colorWell.selectedColor else { return }
        oil.color = c
        showColor(c)
        pushTool()
    }

    private func stripChanged() {
        colorStrip.saturation = CGFloat(saturationScrub.value)
        let c = HueLightnessStrip.color(h: colorStrip.hue, s: CGFloat(saturationScrub.value), l: colorStrip.lightness)
        oil.color = c
        colorWell.selectedColor = c
        pushTool()
    }

    // MARK: Done and Cancel

    private func cancelTapped() {
        guard let r = renderer, r.latestDocument.modified > startedAt else { dismiss(animated: true); return }
        let alert = UIAlertController(title: "Discard the new paint?", message: "The cover stays as it was.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Keep Painting", style: .cancel))
        alert.addAction(UIAlertAction(title: "Discard", style: .destructive) { [weak self] _ in
            self?.dismiss(animated: true)
        })
        present(alert, animated: true)
    }

    private func doneTapped() {
        guard let r = renderer, r.latestDocument.modified > startedAt else { dismiss(animated: true); return }
        view.isUserInteractionEnabled = false
        let id = notebook.id, library = library
        r.export(transparent: true) { [weak self] png in
            guard let self = self else { return }
            if let png = png {
                library.saveCover(id, png: png, strokes: r.latestDocument.encoded())
            }
            let done = self.onDone
            self.dismiss(animated: true) { done?() }
        }
    }
}

/// New Notebook or New Scrap: a name, a size, and a preview of the shape
/// (a notebook's with its fold). Screen: a size in pixels, typed or a
/// multiple of the screen's (as Canvas > Scale offers), landscape or
/// portrait. Print: a size in inches at a number of dots per inch, for a
/// notebook its folded page (the canvas is the open spread, twice as wide).
final class NewCanvasViewController: UIViewController {
    static let presets: [Float] = [1, 1.5, 2, 2.5, 3]

    /// The name, the size in reference pixels, the canvas pixels per
    /// reference pixel and the dots per inch: a preset keeps the screen's
    /// size at its scale, a typed size is that many pixels at scale 1, as
    /// is a print size (with its dpi; nil for the others).
    var onCreate: ((String, SIMD2<Float>, Float, Float?) -> Void)?

    private let notebook: Bool
    /// The screen's size in pixels, landscape.
    private let base: SIMD2<Float>
    private let fits: (Int, Int) -> Bool
    private let nameField = UITextField()
    private let widthField = UITextField()
    private let heightField = UITextField()
    private let presetControl = UISegmentedControl(items: NewCanvasViewController.presets.map {
        $0 == $0.rounded() ? "\(Int($0))×" : "\($0)×"
    })
    private let orientationControl = UISegmentedControl(items: ["Landscape", "Portrait"])
    private let preview = CanvasShapePreview()
    private let noteLabel = UILabel()
    private let modeControl = UISegmentedControl(items: ["Screen", "Print"])
    private let screenGroup = UIStackView()
    private let printGroup = UIStackView()
    private let inchWidthField = UITextField()
    private let inchHeightField = UITextField()
    private let dpiField = UITextField()

    init(notebook: Bool, name: String, base: SIMD2<Float>, fits: @escaping (Int, Int) -> Bool) {
        self.notebook = notebook
        self.base = SIMD2<Float>(max(base.x, base.y), min(base.x, base.y))
        self.fits = fits
        super.init(nibName: nil, bundle: nil)
        nameField.text = name
        title = notebook ? "New Notebook" : "New Scrap"
        preferredContentSize = CGSize(width: 560, height: 340)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        }, menu: nil)
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Create", image: nil, primaryAction: UIAction { [weak self] _ in
            self?.create()
        }, menu: nil)
        navigationItem.rightBarButtonItem?.style = .done

        nameField.placeholder = "Name"
        nameField.borderStyle = .roundedRect
        nameField.clearButtonMode = .whileEditing
        for f in [widthField, heightField] {
            f.borderStyle = .roundedRect
            f.keyboardType = .numberPad
            f.textAlignment = .right
            f.font = .monospacedDigitSystemFont(ofSize: 17, weight: .regular)
            f.addAction(UIAction { [weak self] _ in self?.sizeTyped() }, for: .editingChanged)
            f.widthAnchor.constraint(equalToConstant: 90).isActive = true
        }
        widthField.placeholder = "Width"
        heightField.placeholder = "Height"
        let times = UILabel()
        times.text = "×"
        let px = UILabel()
        px.text = "px"
        px.textColor = .secondaryLabel
        let sizeRow = UIStackView(arrangedSubviews: [widthField, times, heightField, px])
        sizeRow.spacing = 8
        sizeRow.alignment = .center

        presetControl.addAction(UIAction { [weak self] _ in self?.presetPicked() }, for: .valueChanged)
        orientationControl.addAction(UIAction { [weak self] _ in self?.orientationPicked() }, for: .valueChanged)
        let presetLabel = UILabel()
        presetLabel.text = "Screen size"
        presetLabel.font = .preferredFont(forTextStyle: .footnote)
        presetLabel.textColor = .secondaryLabel
        noteLabel.font = .preferredFont(forTextStyle: .footnote)
        noteLabel.textColor = .secondaryLabel
        noteLabel.numberOfLines = 3

        for v in [sizeRow, presetLabel, presetControl, orientationControl] { screenGroup.addArrangedSubview(v) }
        screenGroup.axis = .vertical
        screenGroup.spacing = 12
        screenGroup.setCustomSpacing(4, after: presetLabel)

        // Print: inches (a notebook's folded page) and dots per inch.
        for f in [inchWidthField, inchHeightField, dpiField] {
            f.borderStyle = .roundedRect
            f.keyboardType = f === dpiField ? .numberPad : .decimalPad
            f.textAlignment = .right
            f.font = .monospacedDigitSystemFont(ofSize: 17, weight: .regular)
            f.addAction(UIAction { [weak self] _ in self?.refresh() }, for: .editingChanged)
            f.widthAnchor.constraint(equalToConstant: 72).isActive = true
        }
        inchWidthField.placeholder = "Width"
        inchHeightField.placeholder = "Height"
        dpiField.placeholder = "DPI"
        inchWidthField.text = "3"
        inchHeightField.text = "5"
        dpiField.text = "300"
        let inchTimes = UILabel()
        inchTimes.text = "×"
        let inches = UILabel()
        inches.text = "in"
        inches.textColor = .secondaryLabel
        let swap = UIButton(type: .system)
        swap.setImage(UIImage(systemName: "arrow.left.arrow.right"), for: .normal)
        swap.accessibilityLabel = "Swap width and height"
        swap.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            let w = self.inchWidthField.text
            self.inchWidthField.text = self.inchHeightField.text
            self.inchHeightField.text = w
            self.refresh()
        }, for: .touchUpInside)
        let inchRow = UIStackView(arrangedSubviews: [inchWidthField, inchTimes, inchHeightField, inches, swap])
        inchRow.spacing = 8
        inchRow.alignment = .center
        let at = UILabel()
        at.text = "at"
        at.textColor = .secondaryLabel
        let dpi = UILabel()
        dpi.text = "dpi"
        dpi.textColor = .secondaryLabel
        let dpiRow = UIStackView(arrangedSubviews: [at, dpiField, dpi, UIView()])
        dpiRow.spacing = 8
        dpiRow.alignment = .center
        let printLabel = UILabel()
        printLabel.text = notebook ? "Folded page" : "Page"
        printLabel.font = .preferredFont(forTextStyle: .footnote)
        printLabel.textColor = .secondaryLabel
        for v in [printLabel, inchRow, dpiRow] { printGroup.addArrangedSubview(v) }
        printGroup.axis = .vertical
        printGroup.spacing = 12
        printGroup.setCustomSpacing(4, after: printLabel)
        printGroup.isHidden = true

        modeControl.selectedSegmentIndex = 0
        modeControl.addAction(UIAction { [weak self] _ in self?.modePicked() }, for: .valueChanged)

        let form = UIStackView(arrangedSubviews: [nameField, modeControl, screenGroup, printGroup, noteLabel])
        form.axis = .vertical
        form.spacing = 12
        form.alignment = .fill

        preview.notebook = notebook
        let row = UIStackView(arrangedSubviews: [form, preview])
        row.spacing = 24
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(row)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: g.topAnchor, constant: 20),
            row.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 20),
            row.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -20),
            row.bottomAnchor.constraint(lessThanOrEqualTo: g.bottomAnchor, constant: -20),
            preview.widthAnchor.constraint(equalToConstant: 180),
            preview.heightAnchor.constraint(equalToConstant: 180),
        ])

        // A preset the iPad cannot hold is greyed out, as in Canvas > Scale.
        for (i, s) in Self.presets.enumerated() {
            let c = StrokeDocument.canvasSize(size: base, scale: s)
            presetControl.setEnabled(fits(c.width, c.height), forSegmentAt: i)
        }
        orientationControl.selectedSegmentIndex = 0
        presetControl.selectedSegmentIndex = 0
        presetPicked()
    }

    private var portrait: Bool { orientationControl.selectedSegmentIndex == 1 }
    private var printing: Bool { modeControl.selectedSegmentIndex == 1 }

    private static func number(_ field: UITextField) -> Double? {
        guard let t = field.text?.trimmingCharacters(in: .whitespaces), !t.isEmpty else { return nil }
        return Double(t.replacingOccurrences(of: ",", with: "."))
    }

    /// The print size: inches across and down (a notebook's folded page),
    /// the dpi, and the canvas in pixels (a notebook's open spread).
    private var printSize: (inches: (Double, Double), dpi: Int, width: Int, height: Int)? {
        guard let w = Self.number(inchWidthField), let h = Self.number(inchHeightField),
              let d = Self.number(dpiField), w > 0, h > 0, w <= 1000, h <= 1000, d >= 1, d <= 10000 else { return nil }
        let dpi = Int(d.rounded())
        let pw = Int((w * Double(dpi)).rounded()) * (notebook ? 2 : 1)
        let ph = Int((h * Double(dpi)).rounded())
        guard pw >= 16, ph >= 16 else { return nil }
        return ((w, h), dpi, pw, ph)
    }

    private static func inchText(_ v: Double) -> String {
        v == v.rounded() ? "\(Int(v))" : String(format: "%g", v)
    }

    /// The screen's size turned the way the canvas is.
    private var orientedBase: SIMD2<Float> { portrait ? SIMD2<Float>(base.y, base.x) : base }

    private var typedSize: (width: Int, height: Int)? {
        if printing { return printSize.map { ($0.width, $0.height) } }
        guard let w = Int(widthField.text ?? ""), let h = Int(heightField.text ?? ""), w >= 16, h >= 16 else {
            return nil
        }
        return (w, h)
    }

    /// The preset the typed size is, if any.
    private var matchedPreset: Float? {
        guard !printing, let t = typedSize else { return nil }
        return Self.presets.first { s in
            let c = StrokeDocument.canvasSize(size: orientedBase, scale: s)
            return c.width == t.width && c.height == t.height
        }
    }

    private func presetPicked() {
        let i = presetControl.selectedSegmentIndex
        guard i >= 0, i < Self.presets.count else { return }
        let c = StrokeDocument.canvasSize(size: orientedBase, scale: Self.presets[i])
        widthField.text = "\(c.width)"
        heightField.text = "\(c.height)"
        refresh()
    }

    private func modePicked() {
        screenGroup.isHidden = printing
        printGroup.isHidden = !printing
        refresh()
    }

    private func orientationPicked() {
        let w = widthField.text, h = heightField.text
        if let t = typedSize, (t.width < t.height) != portrait {
            widthField.text = h
            heightField.text = w
        }
        refresh()
    }

    private func sizeTyped() {
        // A taller-than-wide size is portrait; a square keeps the choice.
        if let t = typedSize, t.width != t.height {
            orientationControl.selectedSegmentIndex = t.width < t.height ? 1 : 0
        }
        refresh()
    }

    private func refresh() {
        presetControl.selectedSegmentIndex = matchedPreset.flatMap { s in
            Self.presets.firstIndex(of: s)
        } ?? UISegmentedControl.noSegment
        guard let t = typedSize else {
            noteLabel.text = printing ? "Width and height are inches (decimals are fine), at 1 dpi or more."
                : "Width and height are whole numbers of pixels, 16 or more."
            noteLabel.textColor = .secondaryLabel
            navigationItem.rightBarButtonItem?.isEnabled = false
            return
        }
        preview.aspect = CGFloat(t.width) / CGFloat(t.height)
        let ok = fits(t.width, t.height)
        navigationItem.rightBarButtonItem?.isEnabled = ok
        if !ok {
            noteLabel.text = "\(t.width) × \(t.height) does not fit this iPad's memory or GPU limits."
            noteLabel.textColor = .systemRed
        } else if let p = printSize, printing {
            let size = "\(Self.inchText(p.inches.0)) × \(Self.inchText(p.inches.1)) in at \(p.dpi) dpi"
            noteLabel.text = notebook ? "Each folded page is \(size); every page's canvas is the open spread, \(t.width) × \(t.height) px."
                : "\(size): \(t.width) × \(t.height) px."
            noteLabel.textColor = .secondaryLabel
        } else {
            let pages = notebook ? "Every page is \(t.width) × \(t.height) px" : "\(t.width) × \(t.height) px"
            noteLabel.text = pages + (notebook ? ", folding down the middle." : ".")
            noteLabel.textColor = .secondaryLabel
        }
    }

    private func create() {
        guard let t = typedSize, fits(t.width, t.height) else { return }
        let name = nameField.text?.trimmingCharacters(in: .whitespaces) ?? ""
        let size: SIMD2<Float>
        let scale: Float
        var dpi: Float?
        if printing, let p = printSize {
            size = SIMD2<Float>(Float(p.width), Float(p.height))
            scale = 1
            dpi = Float(p.dpi)
        } else if let s = matchedPreset {
            size = orientedBase
            scale = s
        } else {
            size = SIMD2<Float>(Float(t.width), Float(t.height))
            scale = 1
        }
        let done = onCreate
        dismiss(animated: true) { done?(name, size, scale, dpi) }
    }
}

/// The shape of a canvas, fitted into the view: a page of paper, with a
/// notebook's fold down the middle.
final class CanvasShapePreview: UIView {
    var aspect: CGFloat = 4.0 / 3.0 { didSet { setNeedsDisplay() } }
    var notebook = false { didSet { setNeedsDisplay() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ rect: CGRect) {
        let box = bounds.insetBy(dx: 4, dy: 4)
        guard box.width > 0, box.height > 0, aspect > 0 else { return }
        var size = CGSize(width: box.width, height: box.width / aspect)
        if size.height > box.height { size = CGSize(width: box.height * aspect, height: box.height) }
        let page = CGRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2,
                          width: size.width, height: size.height)
        let path = UIBezierPath(roundedRect: page, cornerRadius: 3)
        UIColor(white: 0.96, alpha: 1).setFill()
        path.fill()
        UIColor(white: 0.55, alpha: 1).setStroke()
        path.lineWidth = 1
        path.stroke()
        if notebook {
            let fold = UIBezierPath()
            fold.move(to: CGPoint(x: page.midX, y: page.minY + 1))
            fold.addLine(to: CGPoint(x: page.midX, y: page.maxY - 1))
            UIColor(white: 0.6, alpha: 1).setStroke()
            fold.lineWidth = 1
            fold.stroke()
        }
    }
}
