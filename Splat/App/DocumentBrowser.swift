// DocumentBrowser.swift
//
// Notebooks and scraps laid out on a desk: what the app opens to, and what
// Drawings returns to. Notebooks lie closed at the top, each drawn as a
// leather notebook the shape of its folded page (NotebookCover, from three
// pictures in Assets.xcassets/Notebook); the scraps lie in a loose pile
// under them. The covers and pictures alone show (a pointer or a hovering
// Pencil over one makes it glow). Tap one to open it (a notebook at the
// page last open), with its cover or picture and the progress shown over
// the desk until it is ready. Hold a scrap for View Info, Export, Rename
// and Delete, a notebook for View Info, Pages (its cover turns into a list
// of its pages to open one at), Decorate (paint its cover in oils,
// CoverDecoratorViewController), Rename and Delete; move the finger while
// holding to put the desk in order, as the
// brush presets are: everything jiggles, each with a delete badge, and a
// tap on the desk ends it. New starts a notebook or a scrap.

import MetalKit
import UIKit

final class DocumentBrowserViewController: UIViewController, UIContextMenuInteractionDelegate,
    UIDragInteractionDelegate, UIDropInteractionDelegate, UIGestureRecognizerDelegate {

    private let library: DocumentLibrary
    private let currentID: () -> UUID?
    /// Opens a scrap, or a notebook's page.
    var onOpen: ((UUID) -> Void)?
    var onOpenNotebook: ((UUID) -> Void)?
    /// New: true for a notebook, false for a scrap.
    var onNew: ((Bool) -> Void)?
    var onRename: ((UUID, String) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onDeleteNotebook: ((UUID) -> Void)?
    /// Decorate a notebook's cover.
    var onDecorate: ((UUID) -> Void)?
    /// Export a drawing: JPEG with the paper, a transparent PNG, or a
    /// Photoshop file. The view is where the share sheet points.
    var onExport: ((UUID, ExportFormat, UIView) -> Void)?
    /// Import a Photoshop file as a layered scrap.
    var onImport: (() -> Void)?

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

    /// The notebook whose list of pages is showing in place of its cover.
    private var pagesOpen: UUID?
    /// A page opened from a list of pages: its picture shows while it opens.
    private var openingPage: UUID?

    /// Putting the desk in order: the items jiggle, a hold and a drag moves
    /// one, a tap on the desk ends it.
    private(set) var isArranging = false
    private var dragged: DeskItemView?
    private var refreshAfterDrag = false
    private let deskTap = UITapGestureRecognizer()
    /// Each group's rows from the last layout (their vertical middles and
    /// items), to work out where a dragged item would go.
    private var notebookRows: [(mid: CGFloat, views: [DeskItemView])] = []
    private var scrapRows: [(mid: CGFloat, views: [DeskItemView])] = []

    /// Over the desk while a drawing opens: its cover or picture, the
    /// progress under it.
    private let loadingView = UIView()
    private let loadingImage = UIImageView()
    private let loadingBar = UIProgressView(progressViewStyle: .default)

    /// The desk: nearly black.
    static let background = UIColor(white: 0.085, alpha: 1)
    /// New's +, and its glow while pointed at.
    private static let newGray = UIColor(white: 0.5, alpha: 1)
    private static let newGlow = UIColor(red: 1, green: 0.82, blue: 0.3, alpha: 1)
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

        // New: a large plain +, gray, glowing yellow while pointed at.
        var newConfig = UIButton.Configuration.plain()
        newConfig.image = UIImage(systemName: "plus",
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 40, weight: .bold))
        newConfig.baseForegroundColor = Self.newGray
        newConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        newConfig.background.backgroundColor = .clear
        let newButton = UIButton(configuration: newConfig)
        newButton.layer.shadowColor = Self.newGlow.cgColor
        newButton.layer.shadowOffset = .zero
        newButton.layer.shadowRadius = 10
        newButton.layer.shadowOpacity = 0
        newButton.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(newHovered(_:))))
        newButton.menu = UIMenu(children: [
            UIAction(title: "New Notebook", subtitle: "Pages of one size",
                     image: UIImage(systemName: "book.closed")) { [weak self] _ in
                self?.endArranging()
                self?.onNew?(true)
            },
            UIAction(title: "New Scrap", subtitle: "One drawing, any size",
                     image: UIImage(systemName: "doc")) { [weak self] _ in
                self?.endArranging()
                self?.onNew?(false)
            },
            UIAction(title: "Import Photoshop File", subtitle: "A scrap with its layers",
                     image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in
                self?.endArranging()
                self?.onImport?()
            },
        ])
        newButton.showsMenuAsPrimaryAction = true
        newButton.accessibilityLabel = "New notebook or scrap"

        busyLabel.font = .systemFont(ofSize: 15)
        busyLabel.textColor = UIColor(white: 0.75, alpha: 1)
        spinner.color = UIColor(white: 0.75, alpha: 1)
        spinner.hidesWhenStopped = true
        let top = UIStackView(arrangedSubviews: [spinner, busyLabel, newButton])
        top.spacing = 12
        top.alignment = .center
        top.translatesAutoresizingMaskIntoConstraints = false

        // The desk runs under the New button to the top of the screen, so
        // nothing on it is cut off there.
        scroll.alwaysBounceVertical = true
        scroll.contentInset.top = 72
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(desk)
        scroll.addInteraction(UIDropInteraction(delegate: self))
        deskTap.addTarget(self, action: #selector(deskTapped(_:)))
        deskTap.isEnabled = false
        scroll.addGestureRecognizer(deskTap)
        view.addSubview(scroll)
        view.addSubview(top)

        emptyLabel.text = "Nothing here yet. + starts a notebook or a scrap."
        emptyLabel.textColor = UIColor(white: 0.7, alpha: 1)
        emptyLabel.font = .systemFont(ofSize: 17)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)

        loadingView.backgroundColor = Self.background
        loadingView.isHidden = true
        loadingView.frame = view.bounds
        loadingView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        loadingImage.contentMode = .scaleAspectFit
        loadingImage.layer.shadowColor = UIColor.black.cgColor
        loadingImage.layer.shadowOpacity = 0.6
        loadingImage.layer.shadowRadius = 14
        loadingImage.layer.shadowOffset = CGSize(width: 0, height: 10)
        loadingBar.progressTintColor = UIColor(white: 0.9, alpha: 1)
        loadingBar.trackTintColor = UIColor(white: 1, alpha: 0.15)
        loadingBar.accessibilityLabel = "Opening"
        loadingView.addSubview(loadingImage)
        loadingView.addSubview(loadingBar)
        view.addSubview(loadingView)

        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: g.topAnchor, constant: 12),
            top.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -24),
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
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
        if scroll.bounds.width != laidOutWidth && dragged == nil { layoutDesk() }
        layoutLoading()
    }

    func refresh() {
        guard isViewLoaded else { return }
        // Not under a drag: it carries on, and the desk catches up after.
        if dragged != nil { refreshAfterDrag = true; return }
        for v in notebookViews + scrapViews { v.removeFromSuperview() }
        notebookViews = []
        scrapViews = []
        let current = currentID()
        for item in library.items {
            let v = DeskItemView(item: item)
            switch item {
            case .notebook(let n):
                let pages = n.pages.count == 1 ? "1 page" : "\(n.pages.count) pages"
                v.showNotebook(name: n.name, detail: "\(pages) · \(Self.sizeText(n))")
                v.onPages = { [weak self, weak v] in
                    guard let self = self, let v = v else { return }
                    self.togglePages(v)
                }
                notebookViews.append(v)
            case .scrap(let e):
                v.showScrap(name: e.name, detail: "\(e.width) × \(e.height) · \(Self.dateFormat.string(from: e.modified))",
                            image: library.thumbnail(e.id), aspect: CGFloat(e.width) / CGFloat(max(e.height, 1)))
                scrapViews.append(v)
            }
            let isOpen: Bool
            switch item {
            case .notebook(let n): isOpen = current.map { n.pages.contains($0) } ?? false
            case .scrap(let e): isOpen = e.id == current
            }
            if isOpen { v.accessibilityValue = (v.accessibilityValue ?? "") + ", open" }
            v.onDelete = { [weak self, weak v] in
                guard let self = self, let v = v else { return }
                self.askDelete(v.item)
            }
            v.onHoverChanged = { [weak self, weak v] on in
                guard let self = self, let v = v else { return }
                // A scrap comes up off the pile while it is pointed at.
                if on && !v.isNotebook { self.desk.bringSubviewToFront(v) } else if !on { self.restack() }
            }
            let tap = UITapGestureRecognizer(target: self, action: #selector(itemTapped(_:)))
            tap.delegate = self
            v.addGestureRecognizer(tap)
            v.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(itemHovered(_:))))
            v.addInteraction(UIContextMenuInteraction(delegate: self))
            v.addInteraction(UIDragInteraction(delegate: self))
            desk.addSubview(v)
        }
        restack()
        emptyLabel.isHidden = !library.items.isEmpty
        if library.items.isEmpty { setArranging(false) }
        layoutDesk()
        for v in notebookViews + scrapViews where isArranging { v.setArranging(true) }
        if let id = pagesOpen, let v = notebookViews.first(where: { $0.item.id == id }) {
            showPages(v)
        } else {
            pagesOpen = nil
        }
    }

    /// Older scraps under newer ones, all over the notebooks.
    private func restack() {
        for v in notebookViews + scrapViews.reversed() { desk.bringSubviewToFront(v) }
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

    // MARK: Opening

    /// Covers the desk with the drawing's cover (a notebook's, or a page's
    /// picture when it was picked from the list of pages) or a scrap's
    /// picture, and the progress under it, until `endLoading`.
    func beginLoading(_ id: UUID) {
        guard isViewLoaded else { return }
        endArranging()
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        if let n = library.notebook(ofPage: id), openingPage != id {
            loadingImage.image = coverImage(n, longEdge: Self.notebookLongEdge, scale: scale)
        } else {
            loadingImage.image = library.thumbnail(id)
        }
        openingPage = nil
        loadingBar.setProgress(0, animated: false)
        view.bringSubviewToFront(loadingView)
        loadingView.isHidden = false
        loadingView.alpha = 0
        layoutLoading()
        UIView.animate(withDuration: 0.15) { self.loadingView.alpha = 1 }
    }

    /// How far the drawing has opened, 0...1.
    func setLoadingProgress(_ p: Double) {
        guard isViewLoaded, !loadingView.isHidden else { return }
        loadingBar.setProgress(Float(min(max(p, 0), 1)), animated: false)
    }

    func endLoading() {
        guard isViewLoaded else { return }
        loadingView.isHidden = true
        loadingImage.image = nil
    }

    private func layoutLoading() {
        let b = loadingView.bounds
        guard b.width > 0 else { return }
        let size = loadingImage.image?.size ?? CGSize(width: 300, height: 400)
        let box = CGSize(width: b.width * 0.6, height: b.height * 0.55)
        let f = min(box.width / max(size.width, 1), box.height / max(size.height, 1), 1.4)
        let w = size.width * f, h = size.height * f
        loadingImage.frame = CGRect(x: (b.width - w) / 2, y: b.midY - h / 2 - 24, width: w, height: h)
        let barWidth = min(320, max(w, 200))
        loadingBar.frame = CGRect(x: (b.width - barWidth) / 2, y: loadingImage.frame.maxY + 28, width: barWidth, height: 4)
    }

    // MARK: The desk

    /// Notebooks in centred rows at the top; under them the scraps, in
    /// overlapping rows, each turned a little.
    private func layoutDesk() {
        let width = scroll.bounds.width
        guard width > 0 else { return }
        laidOutWidth = width
        let margin: CGFloat = 32, gap: CGFloat = 44
        let usable = width - 2 * margin
        var y: CGFloat = 24
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        notebookRows = []
        scrapRows = []

        // Notebooks.
        let longEdge = min(Self.notebookLongEdge, usable)
        var row: [(DeskItemView, CGSize)] = []
        func placeRow() {
            guard !row.isEmpty else { return }
            let total = row.reduce(0) { $0 + $1.1.width } + gap * CGFloat(row.count - 1)
            var x = (width - total) / 2
            let height = row.map { $0.1.height }.max() ?? 0
            for (v, size) in row {
                v.place(size: size, center: CGPoint(x: x + size.width / 2, y: y + height - size.height / 2), angle: 0)
                x += size.width + gap
            }
            notebookRows.append((mid: y + height / 2, views: row.map { $0.0 }))
            y += height + gap
            row = []
        }
        var rowWidth: CGFloat = 0
        for v in notebookViews {
            guard case .notebook(let n) = v.item else { continue }
            let cover = coverImage(n, longEdge: longEdge, scale: scale)
            let face = NotebookCover.layout(aspect: n.foldedAspect, longEdge: longEdge).face
            let size = v.setCover(cover, face: face)
            if !row.isEmpty && rowWidth + gap + size.width > usable { placeRow(); rowWidth = 0 }
            rowWidth += (row.isEmpty ? 0 : gap) + size.width
            row.append((v, size))
        }
        placeRow()

        // Scraps: rows from the left, each card over the right of the one
        // before it, the rows overlapping too; the first in order on top.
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
                v.place(size: size, center: CGPoint(x: cx + size.width / 2 + j.x, y: y + height / 2 + j.y), angle: j.angle)
                cx += size.width * 0.74
            }
            scrapRows.append((mid: y + height / 2, views: cards.map { $0.0 }))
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
        guard let v = g.view as? DeskItemView, !isArranging, loadingView.isHidden else { return }
        switch v.item {
        case .notebook(let n): onOpenNotebook?(n.id)
        case .scrap(let e): onOpen?(e.id)
        }
    }

    /// An item's own tap leaves its name tag and list of pages alone.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let v = g.view as? DeskItemView else { return true }
        return !v.ownsTouch(at: touch.location(in: v))
    }

    @objc private func newHovered(_ g: UIHoverGestureRecognizer) {
        guard let b = g.view as? UIButton else { return }
        let on = g.state == .began || g.state == .changed
        b.configuration?.baseForegroundColor = on ? Self.newGlow : Self.newGray
        b.layer.shadowOpacity = on ? 0.9 : 0
    }

    @objc private func itemHovered(_ g: UIHoverGestureRecognizer) {
        guard let v = g.view as? DeskItemView else { return }
        switch g.state {
        case .began, .changed:
            v.setHovering(!isArranging && dragged == nil)
            // Only the item under the pointer shows as pointed at.
            if g.state == .began {
                for other in notebookViews + scrapViews where other !== v { other.dismissTag() }
            }
        default: v.setHovering(false)
        }
    }

    // MARK: Pages

    private func togglePages(_ v: DeskItemView) {
        if pagesOpen == v.item.id {
            pagesOpen = nil
            v.hidePages()
        } else {
            if let id = pagesOpen, let other = notebookViews.first(where: { $0.item.id == id }) { other.hidePages() }
            showPages(v)
        }
    }

    /// Turns a notebook's cover into a list of its pages; a tap on one
    /// opens the notebook there.
    private func showPages(_ v: DeskItemView) {
        guard case .notebook(let n) = v.item else { return }
        pagesOpen = n.id
        v.showPages(n.pages, current: n.openPage, spreadAspect: CGFloat(n.width / max(n.height, 1)),
                    library: library) { [weak self] page in
            guard let self = self, self.loadingView.isHidden, !self.isArranging else { return }
            self.openingPage = page
            self.onOpen?(page)
            // Opened at once (it was open already): nothing to show.
            if self.openingPage == page { self.openingPage = nil }
        }
    }

    private func closePages() {
        if let id = pagesOpen, let v = notebookViews.first(where: { $0.item.id == id }) { v.hidePages() }
        pagesOpen = nil
    }

    // MARK: Putting the desk in order

    private func setArranging(_ on: Bool) {
        guard on != isArranging, !(on && library.items.isEmpty) else { return }
        isArranging = on
        deskTap.isEnabled = on
        if on {
            closePages()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        for v in notebookViews + scrapViews { v.setArranging(on) }
    }

    /// Stops the jiggling (the desk is going away, or something else began).
    func endArranging() {
        setArranging(false)
    }

    /// A tap on the desk itself, not on anything on it, ends putting it in order.
    @objc private func deskTapped(_ g: UITapGestureRecognizer) {
        let hit = (notebookViews + scrapViews).contains { v in
            v.point(inside: g.location(in: v), with: nil)
        }
        if !hit { setArranging(false) }
    }

    func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: UIDragSession) -> [UIDragItem] {
        guard let v = interaction.view as? DeskItemView, dragged == nil, loadingView.isHidden,
              !v.ownsTouch(at: session.location(in: v)) else { return [] }
        let item = UIDragItem(itemProvider: NSItemProvider())
        item.localObject = v
        return [item]
    }

    func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem,
                         session: UIDragSession) -> UITargetedDragPreview? {
        guard let v = item.localObject as? DeskItemView else { return nil }
        return UITargetedDragPreview(view: v, parameters: v.liftParameters())
    }

    func dragInteraction(_ interaction: UIDragInteraction, sessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool {
        true
    }

    func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: UIDragSession) {
        guard let v = session.items.first?.localObject as? DeskItemView else { return }
        dragged = v
        setArranging(true)
        v.setHovering(false)
        v.setDragging(true)
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func dragInteraction(_ interaction: UIDragInteraction, previewForCancelling item: UIDragItem,
                         withDefault defaultPreview: UITargetedDragPreview) -> UITargetedDragPreview? {
        settlePreview(item, defaultPreview)
    }

    func dragInteraction(_ interaction: UIDragInteraction, item: UIDragItem,
                         willAnimateCancelWith animator: UIDragAnimating) {
        let v = item.localObject as? DeskItemView
        animator.addCompletion { _ in v?.setDragging(false) }
    }

    func dragInteraction(_ interaction: UIDragInteraction, session: UIDragSession,
                         didEndWith operation: UIDropOperation) {
        guard let v = dragged else { return }
        dragged = nil
        // The order the drag left (as the presets keep theirs).
        library.setOrder((notebookViews + scrapViews).map(\.item.id))
        // The picture settles first, then the item shows in its place.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak v] in
            v?.setDragging(false)
            guard let self = self, self.refreshAfterDrag else { return }
            self.refreshAfterDrag = false
            self.refresh()
        }
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        session.localDragSession != nil && dragged != nil
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        guard let v = dragged else { return UIDropProposal(operation: .cancel) }
        autoscroll(to: session.location(in: view))
        move(v, to: session.location(in: desk))
        return UIDropProposal(operation: .move)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {}

    func dropInteraction(_ interaction: UIDropInteraction, previewForDropping item: UIDragItem,
                         withDefault defaultPreview: UITargetedDragPreview) -> UITargetedDragPreview? {
        settlePreview(item, defaultPreview)
    }

    func dropInteraction(_ interaction: UIDropInteraction, item: UIDragItem, willAnimateDropWith animator: UIDragAnimating) {
        let v = item.localObject as? DeskItemView
        animator.addCompletion { _ in v?.setDragging(false) }
    }

    /// The dragged picture lands where its item now lies.
    private func settlePreview(_ item: UIDragItem, _ preview: UITargetedDragPreview) -> UITargetedDragPreview? {
        guard let v = item.localObject as? DeskItemView, v.superview === desk else { return nil }
        return preview.retargetedPreview(with: UIDragPreviewTarget(container: desk, center: v.center, transform: v.transform))
    }

    /// Moves a dragged item to the place under the touch among its own
    /// kind (notebooks among notebooks, scraps among scraps); the rest
    /// make room for it.
    private func move(_ v: DeskItemView, to p: CGPoint) {
        let rows = v.isNotebook ? notebookRows : scrapRows
        guard let nearest = rows.indices.min(by: { abs(rows[$0].mid - p.y) < abs(rows[$1].mid - p.y) }) else { return }
        var target = 0
        for i in 0..<nearest { target += rows[i].views.filter { $0 !== v }.count }
        target += rows[nearest].views.filter { $0 !== v && $0.center.x < p.x }.count
        var group = v.isNotebook ? notebookViews : scrapViews
        guard let from = group.firstIndex(of: v), target != from else { return }
        group.remove(at: from)
        group.insert(v, at: min(target, group.count))
        if v.isNotebook { notebookViews = group } else { scrapViews = group }
        UISelectionFeedbackGenerator().selectionChanged()
        UIView.animate(withDuration: 0.25) { self.layoutDesk() }
        restack()
    }

    /// Near the top or bottom of the screen, a drag scrolls the desk.
    private func autoscroll(to p: CGPoint) {
        let edge: CGFloat = 80
        var dy: CGFloat = 0
        if p.y < view.safeAreaInsets.top + edge { dy = -18 } else if p.y > view.bounds.height - edge { dy = 18 }
        guard dy != 0 else { return }
        let inset = scroll.adjustedContentInset
        let lowest = -inset.top, highest = max(lowest, scroll.contentSize.height + inset.bottom - scroll.bounds.height)
        scroll.contentOffset.y = min(max(scroll.contentOffset.y + dy, lowest), highest)
    }

    // MARK: Menus

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let v = interaction.view as? DeskItemView, !isArranging, loadingView.isHidden,
              !v.ownsTouch(at: location) else { return nil }
        switch v.item {
        case .notebook(let n):
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self, weak v] _ in
                guard let v = v else { return nil }
                return UIMenu(children: [
                    UIAction(title: "View Info", image: UIImage(systemName: "info.circle")) { _ in
                        self?.showInfo(for: v.item, from: v)
                    },
                    UIAction(title: "Pages", image: UIImage(systemName: "book.pages")) { _ in
                        guard let self = self else { return }
                        // After the menu has gone, so the list isn't under it.
                        DispatchQueue.main.async { self.togglePages(v) }
                    },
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
                    UIAction(title: "JPEG with paper") { _ in self?.onExport?(e.id, .jpeg, source()) },
                    UIAction(title: "PNG, transparent") { _ in self?.onExport?(e.id, .png, source()) },
                    UIAction(title: "Photoshop (PSD)") { _ in self?.onExport?(e.id, .psd, source()) },
                ])
                return UIMenu(children: [
                    UIAction(title: "View Info", image: UIImage(systemName: "info.circle")) { _ in
                        guard let v = v else { return }
                        self?.showInfo(for: v.item, from: v)
                    },
                    export,
                    UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in self?.askRename(e) },
                    UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                        self?.confirmDelete(e)
                    },
                ])
            }
        }
    }

    /// The item lifts with its shadow (it has room for it all round), on
    /// nothing: the menu's preview isn't cut to a box.
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        guard let v = interaction.view as? DeskItemView, v.window != nil else { return nil }
        return UITargetedPreview(view: v, parameters: v.menuParameters())
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        guard let v = interaction.view as? DeskItemView, v.window != nil else { return nil }
        return UITargetedPreview(view: v, parameters: v.menuParameters())
    }

    // MARK: Info

    /// View Info: what a notebook or scrap is, in a popover beside it.
    private func showInfo(for item: DocumentLibrary.Item, from v: UIView) {
        // The library's copy: the item on the desk may be older.
        let rows = infoRows(item)
        let title: String
        switch item {
        case .notebook(let n): title = library.notebook(n.id)?.name ?? n.name
        case .scrap(let e): title = library.entry(e.id)?.name ?? e.name
        }
        let info = InfoViewController(title: title, rows: rows)
        info.modalPresentationStyle = .popover
        if let pop = info.popoverPresentationController {
            pop.sourceView = v
            pop.sourceRect = v.bounds.insetBy(dx: DeskItemView.pad, dy: DeskItemView.pad)
            pop.permittedArrowDirections = [.left, .right, .up, .down]
        }
        // After the menu has gone.
        DispatchQueue.main.async { [weak self] in self?.present(info, animated: true) }
    }

    private static let infoDate: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .short
        return f
    }()

    private static func bytesText(_ n: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }

    private static func dateText(_ d: Date?) -> String {
        d.map { infoDate.string(from: $0) } ?? "Not recorded"
    }

    /// A drawing's or notebook's details, label and value.
    private func infoRows(_ item: DocumentLibrary.Item) -> [(String, String)] {
        switch item {
        case .notebook(let old):
            let n = library.notebook(old.id) ?? old
            let c = n.canvasSize
            var rows: [(String, String)] = [("Kind", "Notebook")]
            rows.append(("Pages", "\(n.pages.count)"))
            if let dpi = n.dpi, dpi > 0 {
                rows.append(("Page size", Self.sizeText(n)))
            }
            // A spread is two pages side by side.
            rows.append(("Spread", "\(c.width) × \(c.height) px"))
            rows.append(("Page", "\(c.width / 2) × \(c.height) px"))
            rows.append(("File size", Self.bytesText(library.bytesOnDisk(n.id))))
            rows.append(("Created", Self.dateText(n.created)))
            let edited = n.pages.compactMap { library.entry($0)?.modified }.max() ?? n.modified
            rows.append(("Last edited", Self.dateText(max(edited, n.modified))))
            if let cover = n.cover { rows.append(("Cover decorated", Self.dateText(cover))) }
            return rows
        case .scrap(let old):
            let e = library.entry(old.id) ?? old
            var rows: [(String, String)] = [("Kind", "Scrap")]
            rows.append(("Dimensions", "\(e.width) × \(e.height) px"))
            let mp = Double(e.width * e.height) / 1_000_000
            rows.append(("Megapixels", String(format: "%.1f", mp)))
            rows.append(("File size", Self.bytesText(library.bytesOnDisk(e.id))))
            rows.append(("Created", Self.dateText(e.created)))
            rows.append(("Last edited", Self.dateText(e.modified)))
            return rows
        }
    }

    private func askDelete(_ item: DocumentLibrary.Item) {
        switch item {
        case .notebook(let n): confirmDeleteNotebook(n)
        case .scrap(let e): confirmDelete(e)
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

/// One thing on the desk: a notebook's cover, or a scrap's picture on a
/// card of paper. Its view has room all round its `body` for the shadow,
/// so a glow or a lifted preview is never cut off; only the body takes
/// touches. Pointed at, a notebook's cover glows and a scrap's card is
/// edged. (Its name tag no longer shows on hover; View Info has it.)
private final class DeskItemView: UIView {
    let item: DocumentLibrary.Item
    var isNotebook: Bool { if case .notebook = item { return true } else { return false } }
    var onPages: (() -> Void)?
    var onDelete: (() -> Void)?
    /// The name tag came or went.
    var onHoverChanged: ((Bool) -> Void)?

    private let body = UIView()
    private let imageView = UIImageView()
    private let nameTag = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let nameLabel = UILabel()
    private let detailLabel = UILabel()
    private let pagesButton = UIButton(type: .system)
    private var pagesList: UIScrollView?
    private var badge: UIButton?
    private var face: CGRect = .zero
    private var aspect: CGFloat = 1
    private var hovering = false
    private var tagShown = false
    private var hideTimer: Timer?

    /// Room round the body for its shadow or glow.
    static let pad: CGFloat = 40
    /// A scrap card's margin round its picture.
    private static let border: CGFloat = 10
    private static let glow = UIColor(red: 1, green: 0.93, blue: 0.75, alpha: 1)
    private static let edge = UIColor(red: 1, green: 0.8, blue: 0.35, alpha: 1)

    init(item: DocumentLibrary.Item) {
        self.item = item
        super.init(frame: .zero)
        addSubview(body)
        body.addSubview(imageView)
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        nameLabel.textColor = .white
        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = UIColor(white: 1, alpha: 0.7)
        detailLabel.numberOfLines = 2
        nameTag.contentView.addSubview(nameLabel)
        nameTag.contentView.addSubview(detailLabel)
        nameTag.layer.cornerRadius = 10
        nameTag.layer.cornerCurve = .continuous
        nameTag.clipsToBounds = true
        nameTag.alpha = 0
        nameTag.isUserInteractionEnabled = false
        body.addSubview(nameTag)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func showNotebook(name: String, detail: String) {
        nameLabel.text = name
        detailLabel.text = detail
        imageView.contentMode = .scaleToFill
        setGlow(false)
        var config = UIButton.Configuration.plain()
        config.title = "Pages"
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 8)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a
            a.font = .systemFont(ofSize: 14, weight: .semibold)
            return a
        }
        pagesButton.configuration = config
        pagesButton.contentHorizontalAlignment = .leading
        pagesButton.addAction(UIAction { [weak self] _ in self?.onPages?() }, for: .touchUpInside)
        nameTag.contentView.addSubview(pagesButton)
        nameTag.isUserInteractionEnabled = true
        accessibilityLabel = "Notebook " + name
        accessibilityValue = detail
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Pages") { [weak self] _ in
            self?.onPages?()
            return true
        }]
    }

    func showScrap(name: String, detail: String, image: UIImage?, aspect: CGFloat) {
        self.aspect = aspect > 0 ? aspect : 1
        nameLabel.text = name
        detailLabel.text = detail
        body.backgroundColor = UIColor(red: 0.98, green: 0.97, blue: 0.94, alpha: 1)
        body.layer.shadowColor = UIColor.black.cgColor
        body.layer.shadowOpacity = 0.55
        body.layer.shadowRadius = 6
        body.layer.shadowOffset = CGSize(width: 0, height: 4)
        body.layer.borderColor = Self.edge.cgColor
        imageView.image = image ?? UIImage(systemName: "scribble")
        imageView.contentMode = image == nil ? .center : .scaleAspectFill
        imageView.tintColor = UIColor(white: 0.6, alpha: 1)
        imageView.backgroundColor = UIColor(white: 0.93, alpha: 1)
        imageView.clipsToBounds = true
        accessibilityLabel = "Scrap " + name
        accessibilityValue = detail
    }

    /// Fits a notebook to its cover (its face, the leather a list of
    /// pages lies on, in the cover's points); returns the body's size.
    func setCover(_ image: UIImage?, face: CGRect) -> CGSize {
        imageView.image = image
        self.face = face
        let size = image?.size ?? CGSize(width: 300, height: 400)
        imageView.frame = CGRect(origin: .zero, size: size)
        return size
    }

    /// A scrap card's size: its long edge `longEdge`, the picture inside
    /// keeping the scrap's shape, an even margin round it.
    func cardSize(longEdge: CGFloat) -> CGSize {
        let b = Self.border
        let inner = longEdge - 2 * b
        var picture = aspect >= 1 ? CGSize(width: inner, height: inner / aspect) : CGSize(width: inner * aspect, height: inner)
        // A very thin scrap still gets room for its tag.
        picture.width = max(picture.width, 120)
        picture.height = max(picture.height, 64)
        imageView.frame = CGRect(x: b, y: b, width: picture.width, height: picture.height)
        face = imageView.frame
        return CGSize(width: picture.width + 2 * b, height: picture.height + 2 * b)
    }

    /// Puts the body, `size`, with its centre at `center` (the desk's
    /// points), turned by `angle`.
    func place(size: CGSize, center: CGPoint, angle: CGFloat) {
        transform = .identity
        bounds = CGRect(origin: .zero, size: CGSize(width: size.width + 2 * Self.pad, height: size.height + 2 * Self.pad))
        self.center = center
        body.frame = CGRect(x: Self.pad, y: Self.pad, width: size.width, height: size.height)
        transform = CGAffineTransform(rotationAngle: angle)
        layoutTag()
        layoutPages()
    }

    private func layoutTag() {
        let inset: CGFloat = isNotebook ? 14 : 8
        let width = max(face.width - 2 * inset, 60)
        let textWidth = width - 24
        nameLabel.frame = CGRect(x: 12, y: 8, width: textWidth, height: 20)
        let detailHeight = ceil(detailLabel.sizeThatFits(CGSize(width: textWidth, height: 40)).height)
        detailLabel.frame = CGRect(x: 12, y: 28, width: textWidth, height: min(detailHeight, 32))
        var height = detailLabel.frame.maxY + 8
        if isNotebook {
            pagesButton.frame = CGRect(x: 12, y: height - 4, width: textWidth, height: 30)
            height = pagesButton.frame.maxY + 2
        }
        nameTag.frame = CGRect(x: face.minX + inset, y: face.maxY - inset - height, width: width, height: height)
    }

    // MARK: Pointing

    /// Pointed at: the glow (or a scrap's edge) follows the pointer
    /// exactly. No tag shows (View Info in the item's menu has its
    /// details).
    func setHovering(_ on: Bool) {
        guard on != hovering else { return }
        hovering = on
        hideTimer?.invalidate()
        setHighlight(on)
        onHoverChanged?(on)
    }

    /// The pointer has moved on to another item.
    func dismissTag() {
        guard !hovering else { return }
        setHighlight(false)
    }

    private func showTag(_ on: Bool) {
        guard on != tagShown else { return }
        tagShown = on
        UIView.animate(withDuration: 0.15) { self.nameTag.alpha = on ? 1 : 0 }
        onHoverChanged?(on)
    }

    private var highlighted = false

    private func setHighlight(_ on: Bool) {
        guard on != highlighted else { return }
        highlighted = on
        if isNotebook {
            setGlow(on)
        } else {
            body.layer.borderWidth = on ? 3 : 0
        }
    }

    private func setGlow(_ on: Bool) {
        let l = imageView.layer
        l.shadowColor = on ? Self.glow.cgColor : UIColor.black.cgColor
        l.shadowOpacity = on ? 0.6 : 0.6
        l.shadowRadius = on ? 20 : 14
        l.shadowOffset = on ? .zero : CGSize(width: 0, height: 10)
    }

    /// A touch on the tag or the list of pages is theirs, not the item's.
    func ownsTouch(at p: CGPoint) -> Bool {
        if tagShown, nameTag.isUserInteractionEnabled, nameTag.frame.contains(convert(p, to: body)) { return true }
        if let list = pagesList, list.frame.contains(convert(p, to: body)) { return true }
        return false
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if let b = badge, !b.isHidden, b.frame.insetBy(dx: -8, dy: -8).contains(point) { return true }
        return body.frame.contains(point)
    }

    // MARK: Previews

    /// The context menu's preview: the whole view (body and shadow) on nothing.
    func menuParameters() -> UIPreviewParameters {
        let p = UIPreviewParameters()
        p.backgroundColor = .clear
        p.visiblePath = UIBezierPath(rect: bounds)
        return p
    }

    /// A drag's picture: the body alone.
    func liftParameters() -> UIDragPreviewParameters {
        let p = UIDragPreviewParameters()
        p.backgroundColor = .clear
        p.visiblePath = UIBezierPath(rect: body.frame)
        return p
    }

    // MARK: Pages

    /// Lays a list of the notebook's pages over its face, each a picture
    /// of the spread; `pick` gets the page tapped.
    func showPages(_ pages: [UUID], current: UUID?, spreadAspect: CGFloat, library: DocumentLibrary,
                   pick: @escaping (UUID) -> Void) {
        pagesList?.removeFromSuperview()
        let list = UIScrollView()
        list.backgroundColor = UIColor(white: 0, alpha: 0.6)
        list.layer.cornerRadius = 12
        list.layer.cornerCurve = .continuous
        list.alwaysBounceVertical = true
        list.indicatorStyle = .white
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        list.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: list.contentLayoutGuide.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: list.contentLayoutGuide.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: list.frameLayoutGuide.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: list.frameLayoutGuide.trailingAnchor, constant: -12),
        ])
        let aspect = max(spreadAspect, 0.2)
        for (i, page) in pages.enumerated() {
            let button = UIButton(type: .custom)
            button.backgroundColor = UIColor(white: 0.93, alpha: 1)
            button.imageView?.contentMode = .scaleAspectFill
            button.contentHorizontalAlignment = .fill
            button.contentVerticalAlignment = .fill
            button.clipsToBounds = true
            button.layer.cornerRadius = 4
            if page == current {
                button.layer.borderWidth = 3
                button.layer.borderColor = Self.edge.cgColor
            }
            button.accessibilityLabel = "Page \(i + 1)"
            button.addAction(UIAction { _ in pick(page) }, for: .touchUpInside)
            button.heightAnchor.constraint(equalTo: button.widthAnchor, multiplier: 1 / aspect).isActive = true
            let number = UILabel()
            number.text = "\(i + 1)"
            number.font = .systemFont(ofSize: 12, weight: .medium)
            number.textColor = UIColor(white: 1, alpha: 0.75)
            let cell = UIStackView(arrangedSubviews: [button, number])
            cell.axis = .vertical
            cell.spacing = 4
            cell.alignment = .fill
            stack.addArrangedSubview(cell)
            DispatchQueue.global(qos: .userInitiated).async { [weak button] in
                let image = library.thumbnail(page)?.preparingForDisplay()
                DispatchQueue.main.async { button?.setImage(image, for: .normal) }
            }
        }
        body.insertSubview(list, belowSubview: nameTag)
        pagesList = list
        // VoiceOver reaches the pages one by one while the list is open.
        isAccessibilityElement = false
        var config = pagesButton.configuration
        config?.title = "Cover"
        pagesButton.configuration = config
        layoutPages()
        showTag(true)
        list.alpha = 0
        UIView.animate(withDuration: 0.2) { list.alpha = 1 }
        // Scrolled to the page it opens at.
        if let current = current, let i = pages.firstIndex(of: current) {
            list.layoutIfNeeded()
            let cell = stack.arrangedSubviews[i]
            let y = min(max(cell.frame.minY - 12, 0), max(list.contentSize.height - list.bounds.height, 0))
            list.contentOffset.y = y
        }
    }

    func hidePages() {
        guard let list = pagesList else { return }
        pagesList = nil
        isAccessibilityElement = true
        var config = pagesButton.configuration
        config?.title = "Pages"
        pagesButton.configuration = config
        UIView.animate(withDuration: 0.2, animations: { list.alpha = 0 }) { _ in list.removeFromSuperview() }
        // The tag (name and the Cover link) shows only with the list.
        showTag(false)
    }

    private func layoutPages() {
        guard let list = pagesList else { return }
        let inset: CGFloat = 14
        list.frame = CGRect(x: face.minX + inset, y: face.minY + inset, width: face.width - 2 * inset,
                            height: max(nameTag.frame.minY - 8 - face.minY - inset, 60))
    }

    // MARK: Putting in order

    /// Jiggles, with a delete badge at the upper left; or stops.
    func setArranging(_ on: Bool) {
        if on {
            hideTimer?.invalidate()
            hovering = false
            setHighlight(false)
            showTag(false)
            if badge == nil {
                var config = UIButton.Configuration.filled()
                config.image = UIImage(systemName: "xmark",
                                       withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold))
                config.baseBackgroundColor = UIColor(white: 0.36, alpha: 1)
                config.baseForegroundColor = .white
                config.cornerStyle = .capsule
                config.contentInsets = .zero
                let b = UIButton(configuration: config)
                b.accessibilityLabel = "Delete"
                b.addAction(UIAction { [weak self] _ in self?.onDelete?() }, for: .touchUpInside)
                b.frame = CGRect(x: body.frame.minX - 9, y: body.frame.minY - 9, width: 26, height: 26)
                addSubview(b)
                badge = b
                b.transform = CGAffineTransform(scaleX: 0.2, y: 0.2)
                UIView.animate(withDuration: 0.2) { b.transform = .identity }
            }
            wobble()
        } else {
            layer.removeAnimation(forKey: "jiggle")
            if let b = badge {
                badge = nil
                UIView.animate(withDuration: 0.15, animations: {
                    b.alpha = 0
                    b.transform = CGAffineTransform(scaleX: 0.2, y: 0.2)
                }, completion: { _ in b.removeFromSuperview() })
            }
        }
    }

    /// A small rocking on top of the item's own turn, out of step from
    /// item to item; less for a large one.
    private func wobble() {
        let angle = min(0.03, 4 / max(body.bounds.width, 1))
        let a = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        a.values = [-angle, angle, -angle]
        a.isAdditive = true
        a.duration = 0.28 + Double.random(in: 0...0.05)
        a.timeOffset = Double.random(in: 0..<a.duration)
        a.repeatCount = .infinity
        layer.add(a, forKey: "jiggle")
    }

    /// Hidden while its picture is carried, leaving the gap it will drop into.
    func setDragging(_ on: Bool) {
        alpha = on ? 0 : 1
        if on {
            layer.removeAnimation(forKey: "jiggle")
        } else if badge != nil {
            wobble()
        }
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
/// canvas of its own over the leather, as many pixels across as half a
/// page of the notebook (the closed cover is the size of one folded page),
/// so a brush is the size on it it is on a page; the band lies over it.
/// A double tap on the Pencil turns to the Solvent and back, as on the
/// canvas. Clear wipes the paint; Export shares the paint alone (a
/// transparent PNG). Done keeps the paint (a transparent picture, and its
/// strokes so it can be carried on later); Cancel leaves the cover as it was.
final class CoverDecoratorViewController: UIViewController, UIPencilInteractionDelegate {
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
    /// Canvas pixels per point of the cover laid out at `longEdge`.
    private let canvasScale: Float
    private var lastPencilTap: TimeInterval = 0
    private let exportButton = UIButton(type: .system)

    private let sizeScrub = ScrubControl(title: "Size")
    private let paintScrub = ScrubControl(title: "Paint")
    private let densityScrub = ScrubControl(title: "Density")
    private let solventButton = UIButton(type: .system)
    private let colorWell = ColorSwatchButton()
    private let colorStrip = HueLightnessStrip()
    private let saturationScrub = ScrubControl(title: "Sat")

    private static let sizeRange: ClosedRange<Float> = 3...400
    /// The cover laid out with this long edge is the face's document's
    /// size (its reference pixels); the canvas is `canvasScale` times that.
    private static let longEdge: CGFloat = 1000

    /// `fits` says whether a canvas of so many pixels fits beside the open
    /// drawing; the face's canvas is made smaller until it does.
    init(library: DocumentLibrary, notebook: DocumentLibrary.Notebook, device: MTLDevice, oil: Oil,
         fits: (Int, Int) -> Bool) {
        self.library = library
        self.notebook = notebook
        self.device = device
        self.oil = oil
        let l = NotebookCover.layout(aspect: notebook.foldedAspect, longEdge: Self.longEdge)
        layout = l
        // The cover is one folded page: its long edge, in a page's canvas
        // pixels, is half the spread's width or its height.
        let halfPage = max(notebook.width / 2, notebook.height) * notebook.scale
        var scale = max(halfPage / Float(Self.longEdge), 0.05)
        let face = Self.faceSize(l)
        while scale > 0.1 {
            let c = StrokeDocument.canvasSize(size: face, scale: scale)
            if fits(c.width, c.height) { break }
            scale *= 0.8
        }
        canvasScale = scale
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
        title.text = notebook.name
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

        // Clear and Export, under the cover.
        var clearConfig = UIButton.Configuration.gray()
        clearConfig.title = "Clear"
        clearConfig.image = UIImage(systemName: "trash")
        clearConfig.imagePadding = 6
        clearConfig.cornerStyle = .capsule
        let clear = UIButton(configuration: clearConfig, primaryAction: UIAction { [weak self] _ in
            self?.clearTapped()
        })
        var exportConfig = UIButton.Configuration.gray()
        exportConfig.title = "Export"
        exportConfig.image = UIImage(systemName: "square.and.arrow.up")
        exportConfig.imagePadding = 6
        exportConfig.cornerStyle = .capsule
        exportButton.configuration = exportConfig
        exportButton.addAction(UIAction { [weak self] _ in self?.exportTapped() }, for: .touchUpInside)
        let hint = UIStackView(arrangedSubviews: [clear, exportButton])
        hint.spacing = 16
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
        let faceSize = Self.faceSize(layout)
        let pixels = StrokeDocument.canvasSize(size: faceSize, scale: canvasScale)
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
            // A double tap on the Pencil turns to the Solvent and back.
            let pencilTap = UIPencilInteraction()
            pencilTap.delegate = self
            c.addInteraction(pencilTap)
            // The leather under the paint, as the canvas's paper.
            if let leather = faceLeather(width: pixels.width, height: pixels.height) {
                r.setBackdrop(leather, width: pixels.width, height: pixels.height)
            }
            if let saved = library.coverStrokes(notebook.id), saved.size == faceSize {
                // Painted at another resolution: redrawn at this one.
                if abs(saved.scale - canvasScale) > 0.0001 { saved.setScale(canvasScale) }
                r.load(saved)
            } else {
                _ = r.newDocument(scale: canvasScale, name: "Cover", size: faceSize)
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

    /// The face's size in the document's reference pixels.
    private static func faceSize(_ l: NotebookCover.Layout) -> SIMD2<Float> {
        SIMD2<Float>(Float(max(l.face.width.rounded(), 16)), Float(max(l.face.height.rounded(), 16)))
    }

    /// The leather of the face, undecorated, as RGBA (straight alpha):
    /// the canvas's backdrop, drawn at the canvas's resolution.
    private func faceLeather(width: Int, height: Int) -> [UInt8]? {
        let s = CGFloat(canvasScale)
        guard let cover = NotebookCover.image(aspect: notebook.foldedAspect, longEdge: Self.longEdge,
                                              decoration: nil, scale: s)?.cgImage,
              let face = cover.cropping(to: CGRect(x: layout.face.minX * s, y: layout.face.minY * s,
                                                   width: layout.face.width * s, height: layout.face.height * s).integral),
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

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        pencilDoubleTapped()
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        pencilDoubleTapped()
    }

    /// As on the canvas: one tap is reported twice on some systems, and
    /// the system setting can say to ignore it.
    private func pencilDoubleTapped() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPencilTap > 0.2, UIPencilInteraction.preferredTapAction != .ignore else { return }
        lastPencilTap = now
        toggleSolvent()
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

    // MARK: Clear and Export

    private func clearTapped() {
        guard let r = renderer, !r.latestDocument.isEmpty else { return }
        let alert = UIAlertController(title: "Clear the cover?", message: "All the paint on it is wiped off. This can't be undone.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Clear", style: .destructive) { [weak self] _ in
            self?.renderer?.clear()
        })
        present(alert, animated: true)
    }

    /// The paint alone, as a transparent PNG the size of the face's canvas.
    private func exportTapped() {
        guard let r = renderer, !r.latestDocument.isEmpty else { return }
        exportButton.isEnabled = false
        let name = notebook.name
        r.export(transparent: true) { [weak self] png in
            guard let self = self else { return }
            self.exportButton.isEnabled = true
            guard let png = png else { return }
            let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe) cover.png")
            guard (try? png.write(to: file, options: .atomic)) != nil else { return }
            let share = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            share.popoverPresentationController?.sourceView = self.exportButton
            share.popoverPresentationController?.sourceRect = self.exportButton.bounds
            self.present(share, animated: true)
        }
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

/// View Info: a notebook's or scrap's details, a label and a value a row,
/// in a popover.
final class InfoViewController: UIViewController {
    private let heading: String
    private let rows: [(String, String)]

    init(title: String, rows: [(String, String)]) {
        heading = title
        self.rows = rows
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let titleLabel = UILabel()
        titleLabel.text = heading
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.numberOfLines = 2
        let grid = UIStackView()
        grid.axis = .vertical
        grid.spacing = 8
        for (label, value) in rows {
            let l = UILabel()
            l.text = label
            l.font = .systemFont(ofSize: 14)
            l.textColor = .secondaryLabel
            l.setContentHuggingPriority(.required, for: .horizontal)
            l.setContentCompressionResistancePriority(.required, for: .horizontal)
            l.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
            let v = UILabel()
            v.text = value
            v.font = .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
            v.textAlignment = .right
            v.numberOfLines = 2
            let row = UIStackView(arrangedSubviews: [l, v])
            row.axis = .horizontal
            row.spacing = 16
            row.alignment = .firstBaseline
            grid.addArrangedSubview(row)
        }
        let stack = UIStackView(arrangedSubviews: [titleLabel, grid])
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalToConstant: 320),
        ])
        let fit = stack.systemLayoutSizeFitting(CGSize(width: 320, height: UIView.layoutFittingCompressedSize.height),
                                                withHorizontalFittingPriority: .required,
                                                verticalFittingPriority: .fittingSizeLevel)
        preferredContentSize = CGSize(width: 360, height: fit.height + 36)
    }
}
