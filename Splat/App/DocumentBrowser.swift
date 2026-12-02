// DocumentBrowser.swift
//
// Notebooks and scraps as a grid of thumbnails: what the app opens to, and
// what Drawings returns to. Tap one to open it (a notebook at the page last
// open); hold a scrap for Export, Rename and Delete, a notebook for Rename
// and Delete. New starts a notebook or a scrap.

import UIKit

final class DocumentBrowserViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {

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
    /// Export a drawing: JPEG with the paper, or a transparent PNG. The
    /// view is where the share sheet points.
    var onExport: ((UUID, Bool, UIView) -> Void)?

    private var collection: UICollectionView!
    private let emptyLabel = UILabel()
    private let busyLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)

    static let background = UIColor(white: 0.11, alpha: 1)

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
        newConfig.baseBackgroundColor = UIColor(white: 0.3, alpha: 1)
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
        view.addSubview(header)

        collection = UICollectionView(frame: .zero, collectionViewLayout: Self.layout())
        collection.backgroundColor = .clear
        collection.dataSource = self
        collection.delegate = self
        collection.register(DrawingCell.self, forCellWithReuseIdentifier: DrawingCell.id)
        collection.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collection)

        emptyLabel.text = "Nothing here yet. New starts a notebook or a scrap."
        emptyLabel.textColor = UIColor(white: 0.6, alpha: 1)
        emptyLabel.font = .systemFont(ofSize: 17)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)

        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: g.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 24),
            header.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -24),
            collection.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            collection.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        refresh()
    }

    /// As many columns of about 240 pt as fit, at least two.
    private static func layout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { _, env in
            let width = env.container.effectiveContentSize.width
            let columns = max(2, Int((width - 48) / 240))
            let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1 / CGFloat(columns)), heightDimension: .fractionalHeight(1)))
            item.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
            let cellWidth = (width - 28) / CGFloat(columns)
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                                   heightDimension: .absolute(cellWidth * 0.75 + 66)),
                repeatingSubitem: item, count: columns)
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 24, trailing: 14)
            return section
        }
    }

    func refresh() {
        guard isViewLoaded else { return }
        collection.reloadData()
        emptyLabel.isHidden = !library.items.isEmpty
    }

    /// A line beside New while a drawing is being prepared (nil hides it).
    func setBusy(_ text: String?) {
        guard isViewLoaded else { return }
        busyLabel.text = text
        if text == nil { spinner.stopAnimating() } else { spinner.startAnimating() }
    }

    // MARK: Grid

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        library.items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: DrawingCell.id, for: indexPath) as! DrawingCell
        let current = currentID()
        switch library.items[indexPath.item] {
        case .notebook(let n):
            let c = n.canvasSize
            let pages = n.pages.count == 1 ? "1 page" : "\(n.pages.count) pages"
            cell.show(name: n.name,
                      detail: "\(pages) · \(c.width) × \(c.height) · \(Self.dateFormat.string(from: n.modified))",
                      image: n.openPage.flatMap { library.thumbnail($0) },
                      current: current.map { n.pages.contains($0) } ?? false, notebook: true)
        case .scrap(let e):
            cell.show(name: e.name,
                      detail: "\(e.width) × \(e.height) · \(Self.dateFormat.string(from: e.modified))",
                      image: library.thumbnail(e.id), current: e.id == current, notebook: false)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard indexPath.item < library.items.count else { return }
        switch library.items[indexPath.item] {
        case .notebook(let n): onOpenNotebook?(n.id)
        case .scrap(let e): onOpen?(e.id)
        }
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, indexPaths.count == 1,
              indexPath.item < library.items.count else { return nil }
        let e: DocumentLibrary.Entry
        switch library.items[indexPath.item] {
        case .notebook(let n):
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                UIMenu(children: [
                    UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in self?.askRenameNotebook(n) },
                    UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                        self?.confirmDeleteNotebook(n)
                    },
                ])
            }
        case .scrap(let scrap):
            e = scrap
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            let source: () -> UIView = {
                (self?.collection.cellForItem(at: indexPath) as UIView?) ?? self?.view ?? UIView()
            }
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

/// One notebook or scrap: its thumbnail on a card (a notebook's with a
/// spine down the left and a book mark), its name and size under it.
private final class DrawingCell: UICollectionViewCell {
    static let id = "drawing"

    private let card = UIView()
    private let imageView = UIImageView()
    private let nameLabel = UILabel()
    private let detailLabel = UILabel()
    private let spine = UIView()
    private let badge = UIImageView(image: UIImage(systemName: "book.closed.fill"))

    override init(frame: CGRect) {
        super.init(frame: frame)
        card.backgroundColor = UIColor(white: 0.2, alpha: 1)
        card.layer.cornerRadius = 10
        card.clipsToBounds = true
        imageView.contentMode = .scaleAspectFit
        imageView.tintColor = UIColor(white: 0.45, alpha: 1)
        nameLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        nameLabel.textColor = .white
        detailLabel.font = .systemFont(ofSize: 13)
        detailLabel.textColor = UIColor(white: 0.65, alpha: 1)
        spine.backgroundColor = UIColor(white: 0.32, alpha: 1)
        badge.tintColor = UIColor(white: 0.8, alpha: 1)
        badge.contentMode = .scaleAspectFit
        for v in [card, imageView, nameLabel, detailLabel, spine, badge] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        contentView.addSubview(card)
        card.addSubview(imageView)
        card.addSubview(spine)
        card.addSubview(badge)
        contentView.addSubview(nameLabel)
        contentView.addSubview(detailLabel)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor),
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            card.heightAnchor.constraint(equalTo: card.widthAnchor, multiplier: 0.75),
            imageView.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
            imageView.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6),
            imageView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            spine.topAnchor.constraint(equalTo: card.topAnchor),
            spine.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            spine.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            spine.widthAnchor.constraint(equalToConstant: 6),
            badge.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            badge.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
            badge.widthAnchor.constraint(equalToConstant: 18),
            badge.heightAnchor.constraint(equalToConstant: 18),
            imageView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            nameLabel.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 8),
            nameLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 2),
            nameLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -2),
            detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(name: String, detail: String, image: UIImage?, current: Bool, notebook: Bool) {
        nameLabel.text = name
        detailLabel.text = (notebook ? "Notebook · " : "Scrap · ") + detail
        spine.isHidden = !notebook
        badge.isHidden = !notebook
        imageView.image = image ?? UIImage(systemName: "scribble")
        imageView.contentMode = image == nil ? .center : .scaleAspectFit
        card.layer.borderWidth = current ? 2 : 0
        card.layer.borderColor = UIColor(white: 0.85, alpha: 1).cgColor
        accessibilityLabel = (notebook ? "Notebook " : "Scrap ") + name
    }

    override var isHighlighted: Bool {
        didSet { card.alpha = isHighlighted ? 0.7 : 1 }
    }
}

/// New Notebook or New Scrap: a name, a size in pixels (typed, or a
/// multiple of the screen's, as Canvas > Scale offers), landscape or
/// portrait, and a preview of the shape (a notebook's with its fold).
final class NewCanvasViewController: UIViewController {
    static let presets: [Float] = [1, 1.5, 2, 2.5, 3]

    /// The name, the size in reference pixels and the canvas pixels per
    /// reference pixel: a preset keeps the screen's size at its scale,
    /// a typed size is that many pixels at scale 1.
    var onCreate: ((String, SIMD2<Float>, Float) -> Void)?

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

    init(notebook: Bool, name: String, base: SIMD2<Float>, fits: @escaping (Int, Int) -> Bool) {
        self.notebook = notebook
        self.base = SIMD2<Float>(max(base.x, base.y), min(base.x, base.y))
        self.fits = fits
        super.init(nibName: nil, bundle: nil)
        nameField.text = name
        title = notebook ? "New Notebook" : "New Scrap"
        preferredContentSize = CGSize(width: 560, height: 300)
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
        noteLabel.numberOfLines = 2

        let form = UIStackView(arrangedSubviews: [nameField, sizeRow, presetLabel, presetControl, orientationControl, noteLabel])
        form.axis = .vertical
        form.spacing = 12
        form.setCustomSpacing(4, after: presetLabel)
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

    /// The screen's size turned the way the canvas is.
    private var orientedBase: SIMD2<Float> { portrait ? SIMD2<Float>(base.y, base.x) : base }

    private var typedSize: (width: Int, height: Int)? {
        guard let w = Int(widthField.text ?? ""), let h = Int(heightField.text ?? ""), w >= 16, h >= 16 else {
            return nil
        }
        return (w, h)
    }

    /// The preset the typed size is, if any.
    private var matchedPreset: Float? {
        guard let t = typedSize else { return nil }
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
            noteLabel.text = "Width and height are whole numbers of pixels, 16 or more."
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
        if let s = matchedPreset {
            size = orientedBase
            scale = s
        } else {
            size = SIMD2<Float>(Float(t.width), Float(t.height))
            scale = 1
        }
        let done = onCreate
        dismiss(animated: true) { done?(name, size, scale) }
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
