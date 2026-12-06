// LayersPanel.swift
//
// The layers of a layered scrap (a scrap made from a Photoshop file), in a
// dropdown from the top bar where a notebook's pages sit: top first, as
// Photoshop lists them, folders indented. Tap a layer to open it, a
// folder to open or close it, the eye to show or hide a row. New Layer
// and New Folder go above the open layer. Hold a row (or its … button)
// for Rename, Move Up, Move Down, Move Into a folder, Move Out of its
// folder and Delete; drag a row to put it elsewhere, or onto a folder to
// put it inside.

import UIKit

/// What the panel asks the canvas to do.
enum LayerAction {
    case open(UUID)
    case newLayer
    case newFolder
    case rename(UUID, String)
    case toggleHidden(UUID)
    case toggleExpanded(UUID)
    case shift(UUID, up: Bool)
    case moveOut(UUID)
    case moveInto(UUID, folder: UUID)
    case move(UUID, to: LayerSlot)
    case delete(UUID)
}

final class LayersPanelViewController: UIViewController, UITableViewDataSource, UITableViewDelegate,
    UITableViewDragDelegate, UITableViewDropDelegate {

    /// The scrap's layers as they are now, and the open layer.
    private let stack: () -> LayerStack?
    private let current: () -> UUID?
    /// A small picture of a layer (its marks), handed back on the main queue.
    var thumbnail: ((UUID, @escaping (UIImage?) -> Void) -> Void)?
    var onAction: ((LayerAction) -> Void)?

    private let table = UITableView(frame: .zero, style: .plain)
    private var rows: [(node: LayerNode, depth: Int)] = []
    private var thumbs: [UUID: UIImage] = [:]
    private var asked: Set<UUID> = []
    private static let rowHeight: CGFloat = 48

    init(stack: @escaping () -> LayerStack?, current: @escaping () -> UUID?) {
        self.stack = stack
        self.current = current
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = BarView.fill

        func headerButton(_ title: String, _ symbol: String, _ action: LayerAction) -> UIButton {
            var c = UIButton.Configuration.gray()
            c.title = title
            c.image = UIImage(systemName: symbol)
            c.imagePadding = 6
            c.baseForegroundColor = .white
            c.baseBackgroundColor = UIColor(white: 0.35, alpha: 1)
            c.buttonSize = .small
            let b = UIButton(configuration: c)
            b.addAction(UIAction { [weak self] _ in self?.onAction?(action) }, for: .touchUpInside)
            return b
        }
        let header = UIStackView(arrangedSubviews: [
            headerButton("New Layer", "plus.square", .newLayer),
            headerButton("New Folder", "folder.badge.plus", .newFolder),
        ])
        header.axis = .horizontal
        header.spacing = 8
        header.distribution = .fillEqually
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        table.translatesAutoresizingMaskIntoConstraints = false
        table.backgroundColor = .clear
        table.rowHeight = Self.rowHeight
        table.separatorInset = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 0)
        table.separatorColor = UIColor(white: 0.4, alpha: 1)
        table.register(LayerCell.self, forCellReuseIdentifier: LayerCell.id)
        table.dataSource = self
        table.delegate = self
        table.dragDelegate = self
        table.dropDelegate = self
        table.dragInteractionEnabled = true
        view.addSubview(table)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            table.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        reload()
    }

    /// Lists the rows again (after any change), and fits the dropdown to them.
    func reload() {
        rows = stack()?.listed ?? []
        guard isViewLoaded else { return }
        table.reloadData()
        let shown = CGFloat(min(max(rows.count, 1), 9))
        preferredContentSize = CGSize(width: 340, height: 10 + 34 + 8 + shown * Self.rowHeight + 6)
    }

    /// A layer's picture changed: its thumbnail is asked for again.
    func forgetThumbnails() {
        thumbs.removeAll()
        asked.removeAll()
        if isViewLoaded { table.reloadData() }
    }

    // MARK: Rows

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: LayerCell.id, for: indexPath) as! LayerCell
        let (node, depth) = rows[indexPath.row]
        let s = stack()
        let isCurrent = node.id == current()
        // A row inside a hidden folder is hidden too: its eye shows dimmed.
        let shownByFolders = s.map { st in !st.folders(holding: node.id).contains { $0.hidden } } ?? true
        cell.show(node: node, depth: depth, current: isCurrent, dimmedEye: !shownByFolders,
                  thumbnail: node.isFolder ? nil : thumbs[node.id])
        cell.onEye = { [weak self] in self?.onAction?(.toggleHidden(node.id)) }
        cell.menuButton.menu = UIMenu(children: menuItems(for: node))
        if !node.isFolder && thumbs[node.id] == nil && !asked.contains(node.id) {
            asked.insert(node.id)
            thumbnail?(node.id) { [weak self] image in
                guard let self = self, let image = image else { return }
                self.thumbs[node.id] = image
                if let i = self.rows.firstIndex(where: { $0.node.id == node.id }) {
                    self.table.reloadRows(at: [IndexPath(row: i, section: 0)], with: .none)
                }
            }
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let node = rows[indexPath.row].node
        onAction?(node.isFolder ? .toggleExpanded(node.id) : .open(node.id))
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                   point: CGPoint) -> UIContextMenuConfiguration? {
        let node = rows[indexPath.row].node
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: self?.menuItems(for: node) ?? [])
        }
    }

    private func menuItems(for node: LayerNode) -> [UIMenuElement] {
        guard let s = stack(), let slot = s.slot(of: node.id) else { return [] }
        let siblings = s.rows(in: slot.folder).count
        func act(_ a: LayerAction) -> UIActionHandler { { [weak self] _ in self?.onAction?(a) } }
        var items: [UIMenuElement] = [
            UIAction(title: "Rename", image: UIImage(systemName: "pencil"), handler: { [weak self] _ in
                self?.askRename(node)
            }),
        ]
        var moves: [UIMenuElement] = []
        if slot.index > 0 {
            moves.append(UIAction(title: "Move Up", image: UIImage(systemName: "arrow.up"), handler: act(.shift(node.id, up: true))))
        }
        if slot.index < siblings - 1 {
            moves.append(UIAction(title: "Move Down", image: UIImage(systemName: "arrow.down"),
                                  handler: act(.shift(node.id, up: false))))
        }
        // Any folder that isn't this row, inside it, or the folder it is already in.
        let targets = s.folderList.filter { f in
            f.node.id != slot.folder && !s.isInside(f.node.id, node.id)
        }
        if !targets.isEmpty {
            moves.append(UIMenu(title: "Move Into", image: UIImage(systemName: "folder"), children: targets.map { f -> UIMenuElement in
                let indent = String(repeating: "   ", count: f.depth)
                return UIAction(title: indent + (f.node.name.isEmpty ? "Folder" : f.node.name),
                                image: UIImage(systemName: "folder"), handler: act(.moveInto(node.id, folder: f.node.id)))
            }))
        }
        if slot.folder != nil {
            moves.append(UIAction(title: "Move Out of Folder", image: UIImage(systemName: "arrow.up.left"),
                                  handler: act(.moveOut(node.id))))
        }
        if !moves.isEmpty { items.append(UIMenu(title: "", options: .displayInline, children: moves)) }
        // The scrap keeps one layer at least.
        let layersLeft = s.layerIDs.filter { id in !(node.id == id || (node.isFolder && s.isInside(id, node.id))) }
        let delete = UIAction(title: node.isFolder ? "Delete Folder" : "Delete Layer", image: UIImage(systemName: "trash"),
                              attributes: layersLeft.isEmpty ? [.destructive, .disabled] : .destructive) { [weak self] _ in
            self?.confirmDelete(node)
        }
        if node.isFolder && !node.children.isEmpty { delete.subtitle = "And everything in it." }
        items.append(UIMenu(title: "", options: .displayInline, children: [delete]))
        return items
    }

    private func askRename(_ node: LayerNode) {
        let alert = UIAlertController(title: node.isFolder ? "Rename Folder" : "Rename Layer", message: nil,
                                      preferredStyle: .alert)
        alert.addTextField { f in
            f.text = node.name
            f.clearButtonMode = .whileEditing
            f.autocapitalizationType = .sentences
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Rename", style: .default) { [weak self, weak alert] _ in
            let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty, name != node.name else { return }
            self?.onAction?(.rename(node.id, name))
        })
        present(alert, animated: true)
    }

    private func confirmDelete(_ node: LayerNode) {
        // An empty layer or folder goes without asking.
        let empty = node.isFolder ? node.children.isEmpty : false
        if empty { onAction?(.delete(node.id)); return }
        let name = node.name.isEmpty ? (node.isFolder ? "this folder" : "this layer") : "“\(node.name)”"
        let alert = UIAlertController(title: "Delete \(name)?",
                                      message: node.isFolder ? "Its layers are removed with it." : "Its strokes are removed.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            self?.onAction?(.delete(node.id))
        })
        present(alert, animated: true)
    }

    // MARK: Dragging rows

    func tableView(_ tableView: UITableView, itemsForBeginning session: UIDragSession,
                   at indexPath: IndexPath) -> [UIDragItem] {
        let node = rows[indexPath.row].node
        let item = UIDragItem(itemProvider: NSItemProvider(object: node.id.uuidString as NSString))
        item.localObject = node.id
        return [item]
    }

    func tableView(_ tableView: UITableView, canHandle session: UIDropSession) -> Bool {
        session.localDragSession != nil
    }

    func tableView(_ tableView: UITableView, dropSessionDidUpdate session: UIDropSession,
                   withDestinationIndexPath destinationIndexPath: IndexPath?) -> UITableViewDropProposal {
        guard session.localDragSession != nil else { return UITableViewDropProposal(operation: .forbidden) }
        // Over a folder: into it, or beside it, by where the finger is.
        if let d = destinationIndexPath, d.row < rows.count, rows[d.row].node.isFolder {
            return UITableViewDropProposal(operation: .move, intent: .automatic)
        }
        return UITableViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
    }

    func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool { true }

    /// A drag between rows, which the table lays out itself: `to` is the
    /// row's place in the list once it has moved.
    func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard sourceIndexPath.row < rows.count else { return }
        let id = rows[sourceIndexPath.row].node.id
        let to = destinationIndexPath.row
        // After the table has finished its own move.
        DispatchQueue.main.async { [weak self] in self?.place(id, at: to) }
    }

    func tableView(_ tableView: UITableView, performDropWith coordinator: UITableViewDropCoordinator) {
        guard let item = coordinator.items.first, let id = item.dragItem.localObject as? UUID else { return }
        if coordinator.proposal.intent == .insertIntoDestinationIndexPath, let d = coordinator.destinationIndexPath,
           d.row < rows.count, rows[d.row].node.isFolder {
            let folder = rows[d.row].node.id
            if folder != id { onAction?(.moveInto(id, folder: folder)) }
            return
        }
        place(id, at: coordinator.destinationIndexPath?.row ?? rows.count)
    }

    /// Puts a row where the list shows it once moved: in front of the row
    /// that follows it there, in that row's folder; at the end, after the
    /// last row shown (in its folder, which is open).
    private func place(_ id: UUID, at final: Int) {
        guard let s = stack() else { return }
        let others = rows.map(\.node.id).filter { $0 != id }
        var slot = LayerSlot(folder: nil, index: s.rows.count)
        if final < others.count, let at = s.slot(of: others[final]) {
            slot = at
        } else if final >= others.count, let last = others.last, let at = s.slot(of: last), at.folder != nil {
            slot = LayerSlot(folder: at.folder, index: at.index + 1)
        }
        onAction?(.move(id, to: slot))
    }
}

/// A row: indent, eye, thumbnail or folder, name, and a … with the row's menu.
private final class LayerCell: UITableViewCell {
    static let id = "layer"
    let eye = UIButton(type: .system)
    let picture = UIImageView()
    let name = UILabel()
    let menuButton = UIButton(type: .system)
    var onEye: (() -> Void)?
    private var indent: NSLayoutConstraint!

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        let selected = UIView()
        selected.backgroundColor = UIColor(white: 1, alpha: 0.12)
        selectedBackgroundView = selected

        eye.tintColor = .white
        eye.addAction(UIAction { [weak self] _ in self?.onEye?() }, for: .touchUpInside)
        picture.contentMode = .scaleAspectFit
        picture.backgroundColor = UIColor(white: 0.92, alpha: 1)
        picture.layer.cornerRadius = 3
        picture.clipsToBounds = true
        picture.tintColor = UIColor(white: 0.85, alpha: 1)
        name.font = .systemFont(ofSize: 15)
        name.textColor = .white
        name.lineBreakMode = .byTruncatingTail
        menuButton.setImage(UIImage(systemName: "ellipsis.circle"), for: .normal)
        menuButton.tintColor = UIColor(white: 0.8, alpha: 1)
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.accessibilityLabel = "Layer actions"

        for v in [eye, picture, name, menuButton] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(v)
        }
        indent = eye.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8)
        NSLayoutConstraint.activate([
            indent,
            eye.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            eye.widthAnchor.constraint(equalToConstant: 32),
            eye.heightAnchor.constraint(equalToConstant: 32),
            picture.leadingAnchor.constraint(equalTo: eye.trailingAnchor, constant: 6),
            picture.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            picture.widthAnchor.constraint(equalToConstant: 36),
            picture.heightAnchor.constraint(equalToConstant: 36),
            name.leadingAnchor.constraint(equalTo: picture.trailingAnchor, constant: 10),
            name.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: menuButton.leadingAnchor, constant: -6),
            menuButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            menuButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            menuButton.widthAnchor.constraint(equalToConstant: 36),
            menuButton.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(node: LayerNode, depth: Int, current: Bool, dimmedEye: Bool, thumbnail: UIImage?) {
        indent.constant = 8 + CGFloat(depth) * 20
        eye.setImage(UIImage(systemName: node.hidden ? "eye.slash" : "eye"), for: .normal)
        eye.alpha = dimmedEye ? 0.4 : 1
        eye.accessibilityLabel = node.hidden ? "Show" : "Hide"
        if node.isFolder {
            picture.backgroundColor = .clear
            picture.contentMode = .center
            picture.image = UIImage(systemName: node.expanded ? "folder" : "folder.fill",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 18))
            picture.layer.borderWidth = 0
        } else {
            picture.backgroundColor = UIColor(white: 0.92, alpha: 1)
            picture.contentMode = .scaleAspectFit
            picture.image = thumbnail
            picture.layer.borderWidth = current ? 2 : 0
            picture.layer.borderColor = UIColor.systemYellow.cgColor
        }
        let label = node.name.isEmpty ? (node.isFolder ? "Folder" : "Layer") : node.name
        name.text = node.isFolder ? (node.expanded ? "▾ " : "▸ ") + label : label
        name.font = .systemFont(ofSize: 15, weight: current ? .semibold : .regular)
        contentView.backgroundColor = current ? UIColor(white: 1, alpha: 0.1) : .clear
        contentView.alpha = node.hidden || dimmedEye ? 0.6 : 1
        accessibilityLabel = (node.isFolder ? "Folder " : "Layer ") + label + (current ? ", open" : "")
    }
}
