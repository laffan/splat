// Stampbox.swift
//
// The stamp tool. StampStore keeps the stamps (shared by every drawing in
// the app). Stampbox is the window where they are made: the stamps down
// the left (tap one to use it; hold one to edit, duplicate or delete it),
// and on the right a 400-point square to draw a stamp's face in, with a
// pen that is black (the raised rubber) or white (cut away), a round or
// square brush and five tips.
// StampOverlay is the stamp over the canvas while the tool is selected,
// in the guides' blue: drag it, turn it (two fingers, or its knob), and
// tap it to print it in the current colour (see Renderer.printStamp and
// splat::stampPrint for the print itself).

import UIKit

// MARK: - The stamps

final class StampStore {
    static let shared = StampStore()
    /// Posted when stamps are added, changed, removed or chosen.
    static let didChange = Notification.Name("StampStoreDidChange")
    /// A face's pixels across (and down): the 400-point drawing square at
    /// two pixels a point.
    static let faceSide = 800
    /// A stamp prints this many reference pixels across (an inch and a
    /// half at 264 to the inch).
    static let printSide: Float = 400

    private(set) var ids: [String] = []
    private let folder: URL
    private var thumbnails: [String: UIImage] = [:]
    private var faces: [String: PlacedImage] = [:]
    private static let selectedKey = "stampSelected"
    private static let inkKey = "stampInk"

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        folder = base.appendingPathComponent("Stamps", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL), let saved = try? JSONDecoder().decode([String].self, from: data) {
            ids = saved.filter { FileManager.default.fileExists(atPath: url($0).path) }
        }
    }

    private var indexURL: URL { folder.appendingPathComponent("index.json") }
    private func url(_ id: String) -> URL { folder.appendingPathComponent(id + ".png") }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(ids) { try? data.write(to: indexURL, options: .atomic) }
    }

    private func changed() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// The stamp in use: the one last chosen, or the first.
    var selected: String? {
        get {
            let id = UserDefaults.standard.string(forKey: Self.selectedKey)
            return id.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.selectedKey)
            changed()
        }
    }

    /// How much ink the pad gives the rubber, 0...1.
    var ink: Float {
        get { UserDefaults.standard.object(forKey: Self.inkKey) as? Float ?? 0.7 }
        set { UserDefaults.standard.set(newValue, forKey: Self.inkKey) }
    }

    /// The face as drawn (dark rubber on white).
    func image(_ id: String) -> UIImage? {
        guard let data = try? Data(contentsOf: url(id)) else { return nil }
        return UIImage(data: data, scale: 2)
    }

    /// The face as a print records it.
    func face(_ id: String) -> PlacedImage? {
        if let f = faces[id] { return f }
        guard let data = try? Data(contentsOf: url(id)), let image = UIImage(data: data)?.cgImage else { return nil }
        let f = PlacedImage(data: [UInt8](data), width: image.width, height: image.height)
        faces[id] = f
        return f
    }

    /// A small picture of the face, for lists and the sidebar.
    func thumbnail(_ id: String) -> UIImage? {
        if let t = thumbnails[id] { return t }
        guard let image = image(id) else { return nil }
        let side: CGFloat = 96
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = true
        let t = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            UIColor.white.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: side, height: side))
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        thumbnails[id] = t
        return t
    }

    /// A new stamp from a drawn face; its id.
    @discardableResult
    func add(_ face: CGImage, after other: String? = nil) -> String? {
        let id = UUID().uuidString
        guard write(face, to: id) else { return nil }
        if let o = other, let i = ids.firstIndex(of: o) { ids.insert(id, at: i + 1) } else { ids.append(id) }
        saveIndex()
        changed()
        return id
    }

    func update(_ id: String, face: CGImage) {
        guard ids.contains(id), write(face, to: id) else { return }
        changed()
    }

    @discardableResult
    func duplicate(_ id: String) -> String? {
        guard let image = image(id)?.cgImage else { return nil }
        return add(image, after: id)
    }

    func delete(_ id: String) {
        ids.removeAll { $0 == id }
        try? FileManager.default.removeItem(at: url(id))
        thumbnails[id] = nil
        faces[id] = nil
        saveIndex()
        changed()
    }

    private func write(_ face: CGImage, to id: String) -> Bool {
        guard let data = UIImage(cgImage: face).pngData() else { return false }
        do { try data.write(to: url(id), options: .atomic) } catch { return false }
        thumbnails[id] = nil
        faces[id] = nil
        return true
    }

    /// A face's rubber alone: black where it is raised (as dark as the
    /// face is), transparent where it is cut away. For a PNG or Photoshop
    /// export.
    static func rubber(_ face: CGImage) -> CGImage? {
        let w = face.width, h = face.height
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                                space: CGColorSpaceCreateDeviceGray(),
                                                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(face, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let gray = data.bindMemory(to: UInt8.self, capacity: w * h)
        // Premultiplied black: the colour is zero, the cover is the ink.
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) { rgba[i * 4 + 3] = 255 - gray[i] }
        return LayerPictures.image(premultiplied: rgba, width: w, height: h)
    }
}

/// The Stampbox's pen colour: one switch, black (the raised rubber) or
/// white (cutting it away). A capsule, black on the left and white on the
/// right, with a ring round the side in use; a tap flips it.
final class PenToggle: UIControl {
    var white = false {
        didSet {
            guard white != oldValue else { return }
            setNeedsDisplay()
            accessibilityValue = white ? "White, cuts the rubber away" : "Black, raised rubber"
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isAccessibilityElement = true
        accessibilityLabel = "Pen colour"
        accessibilityValue = "Black, raised rubber"
        accessibilityTraits = [.button]
        accessibilityHint = "Switches between the black and the white pen."
        addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.white.toggle()
            UISelectionFeedbackGenerator().selectionChanged()
            self.sendActions(for: .valueChanged)
        }, for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: CGSize { CGSize(width: 64, height: 32) }

    override func draw(_ rect: CGRect) {
        let box = bounds.insetBy(dx: 2, dy: 2)
        let r = box.height / 2
        let capsule = UIBezierPath(roundedRect: box, cornerRadius: r)
        UIColor.white.setFill()
        capsule.fill()
        UIGraphicsGetCurrentContext()?.saveGState()
        capsule.addClip()
        UIColor.black.setFill()
        UIRectFill(CGRect(x: box.minX, y: box.minY, width: box.width / 2, height: box.height))
        UIGraphicsGetCurrentContext()?.restoreGState()
        UIColor(white: 0.6, alpha: 1).setStroke()
        capsule.lineWidth = 1
        capsule.stroke()
        // The knob: a disc of the side in use, ringed in the tint.
        let d = box.height - 6
        let x = white ? box.maxX - 3 - d : box.minX + 3
        let knob = UIBezierPath(ovalIn: CGRect(x: x, y: box.minY + 3, width: d, height: d))
        (white ? UIColor.white : UIColor.black).setFill()
        knob.fill()
        UIColor.tintColor.setStroke()
        knob.lineWidth = 2.5
        knob.stroke()
    }
}

// MARK: - The Stampbox

/// Made and chosen stamps. `onUse` gets the stamp chosen (tapped in the
/// list, or made with Use) as the window closes.
final class StampboxViewController: UIViewController {
    var onUse: ((String) -> Void)?

    private let store = StampStore.shared
    private let card = UIView()
    private let listStack = UIStackView()
    private let emptyLabel = UILabel()
    private let pad = StampPad()
    private let useButton = UIButton(type: .system)
    /// The pen's colour: black (the rubber) or white (cut away), one switch.
    private let penToggle = PenToggle()
    /// The brush's shape: round or square.
    private var brushButtons: [UIButton] = []
    private var tipButtons: [UIButton] = []
    private var shapeButtons: [UIButton] = []
    /// The stamp being edited (nil: a new one).
    private var editingID: String?
    private static let tips: [CGFloat] = [3, 6, 11, 20, 36]
    private static let tipKey = "stampboxTip"
    private static let squareKey = "stampboxSquareBrush"

    init() {
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0, alpha: 0.4)
        overrideUserInterfaceStyle = .dark

        card.backgroundColor = UIColor(white: 0.13, alpha: 1)
        card.layer.cornerRadius = 18
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        // The stamps, down the left.
        listStack.axis = .vertical
        listStack.spacing = 10
        listStack.alignment = .center
        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        listStack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(listStack)
        emptyLabel.text = "Draw a stamp, then press Use."
        emptyLabel.font = .preferredFont(forTextStyle: .footnote)
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.numberOfLines = 0
        emptyLabel.textAlignment = .center
        let left = UIStackView(arrangedSubviews: [emptyLabel, scroll])
        left.axis = .vertical
        left.spacing = 10
        left.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(left)
        let rule = UIView()
        rule.backgroundColor = UIColor(white: 1, alpha: 0.1)
        rule.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(rule)

        // The editor: the pen's colour (one switch, black or white) at the
        // left, the brush's shape (round or square) in the middle and the
        // tips at the right over the square; Close and Use under it.
        penToggle.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.choosePen(white: self.penToggle.white)
        }, for: .valueChanged)
        for square in [false, true] {
            var config = UIButton.Configuration.plain()
            config.image = UIImage(systemName: square ? "square.fill" : "circle.fill")
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            config.contentInsets = .zero
            config.baseForegroundColor = UIColor(white: 0.92, alpha: 1)
            let b = UIButton(configuration: config)
            b.configurationUpdateHandler = { button in
                var c = button.configuration
                c?.background.backgroundColor = button.isSelected ? UIColor.tintColor.withAlphaComponent(0.45) : .clear
                c?.background.cornerRadius = 7
                button.configuration = c
            }
            b.accessibilityLabel = square ? "Square brush" : "Round brush"
            b.tag = square ? 1 : 0
            b.addAction(UIAction { [weak self] _ in self?.chooseBrush(square: square) }, for: .touchUpInside)
            brushButtons.append(b)
        }
        for (i, tip) in Self.tips.enumerated() {
            let b = UIButton(type: .custom)
            b.setImage(Self.tipImage(tip, on: false), for: .normal)
            b.setImage(Self.tipImage(tip, on: true), for: .selected)
            b.accessibilityLabel = "Tip \(i + 1) of \(Self.tips.count)"
            b.addAction(UIAction { [weak self] _ in self?.chooseTip(i) }, for: .touchUpInside)
            tipButtons.append(b)
        }
        for shape in StampPad.Shape.allCases {
            // A symbol, on a tinted square when chosen.
            var config = UIButton.Configuration.plain()
            config.image = UIImage(systemName: shape.symbol)
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
            config.contentInsets = .zero
            config.baseForegroundColor = UIColor(white: 0.92, alpha: 1)
            let b = UIButton(configuration: config)
            b.configurationUpdateHandler = { button in
                var c = button.configuration
                c?.background.backgroundColor = button.isSelected ? UIColor.tintColor.withAlphaComponent(0.45) : .clear
                c?.background.cornerRadius = 7
                button.configuration = c
            }
            b.accessibilityLabel = shape.name
            b.tag = shape.rawValue
            b.addAction(UIAction { [weak self] _ in self?.chooseShape(shape) }, for: .touchUpInside)
            shapeButtons.append(b)
        }
        let undo = Self.iconButton("arrow.uturn.backward", label: "Undo")
        undo.addAction(UIAction { [weak self] _ in self?.pad.undo() }, for: .touchUpInside)
        let clear = Self.iconButton("trash", label: "Clear")
        clear.addAction(UIAction { [weak self] _ in self?.pad.clear() }, for: .touchUpInside)
        // The brushes sit in the middle of the row whatever the pen's and
        // the tips' widths: the spacers either side of them are equal.
        let brushes = UIStackView(arrangedSubviews: brushButtons)
        brushes.axis = .horizontal
        brushes.spacing = 4
        let tips = UIStackView(arrangedSubviews: tipButtons)
        tips.axis = .horizontal
        tips.spacing = 4
        tips.alignment = .center
        let penSide = UIView(), tipSide = UIView()
        for (side, content, leading) in [(penSide, penToggle as UIView, true), (tipSide, tips as UIView, false)] {
            content.translatesAutoresizingMaskIntoConstraints = false
            side.addSubview(content)
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: side.topAnchor),
                content.bottomAnchor.constraint(equalTo: side.bottomAnchor),
                leading ? content.leadingAnchor.constraint(equalTo: side.leadingAnchor)
                        : content.trailingAnchor.constraint(equalTo: side.trailingAnchor),
                leading ? content.trailingAnchor.constraint(lessThanOrEqualTo: side.trailingAnchor)
                        : content.leadingAnchor.constraint(greaterThanOrEqualTo: side.leadingAnchor),
            ])
        }
        let tools = UIStackView(arrangedSubviews: [penSide, brushes, tipSide])
        tools.axis = .horizontal
        tools.spacing = 8
        tools.alignment = .center
        penSide.widthAnchor.constraint(equalTo: tipSide.widthAnchor).isActive = true
        let shapes = UIStackView(arrangedSubviews: shapeButtons + [UIView(), undo, clear])
        shapes.axis = .horizontal
        shapes.spacing = 4
        shapes.alignment = .center

        pad.translatesAutoresizingMaskIntoConstraints = false
        pad.layer.borderColor = UIColor(white: 1, alpha: 0.35).cgColor
        pad.layer.borderWidth = 1

        var closeConfig = UIButton.Configuration.gray()
        closeConfig.title = "Close"
        closeConfig.cornerStyle = .capsule
        let close = UIButton(configuration: closeConfig)
        close.accessibilityHint = "Closes without saving the stamp"
        close.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        var useConfig = UIButton.Configuration.filled()
        useConfig.title = "Use"
        useConfig.cornerStyle = .capsule
        useButton.configuration = useConfig
        useButton.accessibilityHint = "Saves the stamp, selects it and closes"
        useButton.addAction(UIAction { [weak self] _ in self?.useTapped() }, for: .touchUpInside)
        let buttons = UIStackView(arrangedSubviews: [close, useButton])
        buttons.axis = .horizontal
        buttons.spacing = 12
        buttons.distribution = .fillEqually

        let right = UIStackView(arrangedSubviews: [tools, shapes, pad, buttons])
        right.axis = .vertical
        right.spacing = 12
        right.alignment = .fill
        right.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(right)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            left.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            left.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
            left.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            left.widthAnchor.constraint(equalToConstant: 120),
            listStack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            listStack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            listStack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            rule.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            rule.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            rule.widthAnchor.constraint(equalToConstant: 1),
            rule.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 16),
            right.leadingAnchor.constraint(equalTo: rule.trailingAnchor, constant: 20),
            right.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            right.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            right.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
            pad.widthAnchor.constraint(equalToConstant: StampPad.side),
            pad.heightAnchor.constraint(equalToConstant: StampPad.side),
            buttons.heightAnchor.constraint(equalToConstant: 44),
        ])
        for b in brushButtons + tipButtons + shapeButtons {
            b.widthAnchor.constraint(equalToConstant: 36).isActive = true
            b.heightAnchor.constraint(equalToConstant: 36).isActive = true
        }

        let tip = UserDefaults.standard.object(forKey: Self.tipKey) as? Int ?? 1
        chooseTip(min(max(tip, 0), Self.tips.count - 1))
        choosePen(white: false)
        chooseBrush(square: UserDefaults.standard.bool(forKey: Self.squareKey))
        chooseShape(.free)
        startNew()
        rebuildList()
        NotificationCenter.default.addObserver(self, selector: #selector(storeChanged),
                                               name: StampStore.didChange, object: nil)
        // A two-finger tap undoes, as on the canvas.
        let undoTap = UITapGestureRecognizer(target: self, action: #selector(undoTapped))
        undoTap.numberOfTouchesRequired = 2
        view.addGestureRecognizer(undoTap)
    }

    @objc private func storeChanged() { rebuildList() }

    @objc private func undoTapped() { pad.undo() }

    private func startNew() {
        editingID = nil
        pad.clear(keepingUndo: false)
        rebuildList()
    }

    private func edit(_ id: String) {
        guard let image = store.image(id)?.cgImage else { return }
        editingID = id
        pad.load(image)
        rebuildList()
    }

    /// Use: keeps the stamp (a new one, or the one being edited), chooses
    /// it and closes. A blank square keeps nothing.
    private func useTapped() {
        guard let face = pad.face() else { return }
        guard !pad.isBlank else {
            if let id = editingID { finish(with: id) }
            return
        }
        var id = editingID
        if let e = editingID {
            store.update(e, face: face)
        } else {
            id = store.add(face)
        }
        if let id = id { finish(with: id) }
    }

    /// Export: the stamp's face as a JPEG (dark rubber on white), a PNG
    /// (the rubber on transparency) or a Photoshop file (the same, one
    /// layer), at its full size, offered to share.
    private func export(_ id: String, format: ExportFormat, from source: UIView) {
        guard let face = store.image(id)?.cgImage else { return }
        let data: Data?
        switch format {
        case .jpeg:
            data = LayerPictures.jpeg(face, maxSide: max(face.width, face.height))
        case .png:
            data = StampStore.rubber(face).flatMap { LayerPictures.png($0) }
        case .psd:
            data = StampStore.rubber(face).flatMap { rubber -> Data? in
                let w = rubber.width, h = rubber.height
                let row = PSDFile.OutRow(name: "Stamp", hidden: false, opacity: 1, expanded: true, picture: rubber,
                                         rows: nil)
                return PSDFile.write(width: w, height: h, rows: [row],
                                     composite: LayerPictures.pixels(rubber, width: w, height: h))
            }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Stamp.\(format.fileExtension)")
        guard let d = data, (try? d.write(to: url)) != nil else {
            let alert = UIAlertController(title: "Export failed", message: "The stamp could not be written.",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = source
        share.popoverPresentationController?.sourceRect = source.bounds
        present(share, animated: true)
    }

    private func finish(with id: String) {
        store.selected = id
        let use = onUse
        dismiss(animated: true) { use?(id) }
    }

    private func rebuildList() {
        for v in listStack.arrangedSubviews { v.removeFromSuperview() }
        emptyLabel.isHidden = !store.ids.isEmpty
        for id in store.ids {
            let b = UIButton(type: .custom)
            b.setImage(store.thumbnail(id), for: .normal)
            b.imageView?.contentMode = .scaleAspectFit
            b.layer.cornerRadius = 8
            b.layer.cornerCurve = .continuous
            b.clipsToBounds = true
            let on = id == editingID || (editingID == nil && id == store.selected)
            b.layer.borderWidth = on ? 3 : 1
            b.layer.borderColor = (on ? UIColor.tintColor : UIColor(white: 1, alpha: 0.25)).cgColor
            b.accessibilityLabel = "Stamp"
            b.accessibilityHint = "Tap to use it. Hold to edit, duplicate, export or delete it."
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 96).isActive = true
            b.heightAnchor.constraint(equalToConstant: 96).isActive = true
            // Tap: use it. Hold: its menu.
            b.addAction(UIAction { [weak self] _ in self?.finish(with: id) }, for: .touchUpInside)
            b.menu = UIMenu(children: [
                UIAction(title: "Edit", image: UIImage(systemName: "pencil")) { [weak self] _ in self?.edit(id) },
                UIAction(title: "Duplicate", image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                    self?.store.duplicate(id)
                },
                UIMenu(title: "Export", image: UIImage(systemName: "square.and.arrow.up"), children: [
                    UIAction(title: "JPEG") { [weak self, weak b] _ in self?.export(id, format: .jpeg, from: b ?? UIView()) },
                    UIAction(title: "PNG, transparent") { [weak self, weak b] _ in
                        self?.export(id, format: .png, from: b ?? UIView())
                    },
                    UIAction(title: "Photoshop (PSD)") { [weak self, weak b] _ in
                        self?.export(id, format: .psd, from: b ?? UIView())
                    },
                ]),
                UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                    guard let self = self else { return }
                    self.store.delete(id)
                    if self.editingID == id { self.startNew() }
                },
            ])
            listStack.addArrangedSubview(b)
        }
    }

    private func choosePen(white: Bool) {
        pad.white = white
        penToggle.white = white
    }

    private func chooseBrush(square: Bool) {
        pad.squareBrush = square
        UserDefaults.standard.set(square, forKey: Self.squareKey)
        for b in brushButtons { b.isSelected = (b.tag == 1) == square }
    }

    private func chooseTip(_ i: Int) {
        pad.tip = Self.tips[i]
        UserDefaults.standard.set(i, forKey: Self.tipKey)
        for (j, b) in tipButtons.enumerated() { b.isSelected = j == i }
    }

    private func chooseShape(_ shape: StampPad.Shape) {
        pad.shape = shape
        for b in shapeButtons { b.isSelected = b.tag == shape.rawValue }
    }

    private static func iconButton(_ symbol: String, label: String) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol)
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
        let b = UIButton(configuration: config)
        b.accessibilityLabel = label
        return b
    }

    /// A tip: a dot as wide as it draws (the widest drawn smaller), ringed
    /// when chosen.
    private static func tipImage(_ tip: CGFloat, on: Bool) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 30, height: 30)).image { _ in
            let d = min(max(tip * 0.55, 3), 20)
            UIColor(white: 0.9, alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(x: 15 - d / 2, y: 15 - d / 2, width: d, height: d)).fill()
            if on {
                let ring = UIBezierPath(roundedRect: CGRect(x: 1.5, y: 1.5, width: 27, height: 27), cornerRadius: 7)
                UIColor.tintColor.setStroke()
                ring.lineWidth = 2
                ring.stroke()
            }
        }.withRenderingMode(.alwaysOriginal)
    }
}

/// The Stampbox's drawing square: a white face, a black pen for the
/// rubber and a white one to cut it away, drawn freehand or as a line,
/// square, circle or triangle (dragged out, at the tip's width). The knife
/// cuts a piece out (drawn round): drag it to move it, its knob to turn
/// it, the bin to remove it; a tap off it puts it down. Drawn at two
/// pixels a point.
final class StampPad: UIView {
    static let side: CGFloat = 400
    var white = false
    var tip: CGFloat = 6
    /// The brush: a square (its sides upright) instead of a round tip,
    /// for freehand and the shapes alike.
    var squareBrush = false
    var shape = Shape.free {
        didSet { if shape != .cut { placeSelection() } }
    }

    enum Shape: Int, CaseIterable {
        case free, line, square, circle, triangle, cut

        var name: String {
            switch self {
            case .free: return "Freehand"
            case .line: return "Line"
            case .square: return "Square"
            case .circle: return "Circle"
            case .triangle: return "Triangle"
            case .cut: return "Cut (draw round a part to move, turn or remove it)"
            }
        }

        var symbol: String {
            switch self {
            case .free: return "scribble"
            case .line: return "line.diagonal"
            case .square: return "square"
            case .circle: return "circle"
            case .triangle: return "triangle"
            case .cut: return "scissors"
            }
        }
    }

    /// The freehand pen's place, eased toward the touch (see smoothed),
    /// and how fast the touch is going (points a second, smoothed).
    private var eased: CGPoint?
    private var easedTime: TimeInterval = 0
    private var lastRaw = CGPoint.zero
    private var speed: CGFloat = 0
    /// How quickly the pen catches up with a slow touch (seconds): a slow
    /// line is where a shaky hand shows. Faster, it catches up sooner, so
    /// it never feels behind.
    private static let easing: TimeInterval = 0.04
    private static let easingSpeed: CGFloat = 350

    /// A shape being dragged out: where it started, and the face before it.
    private var shapeStart: CGPoint?
    private var shapeBase: CGImage?

    /// A piece cut out with the knife, floating: its pixels (white off
    /// the cut), size and place (points), turn, the cut's outline about
    /// its middle, and the face with it taken out.
    private struct Floating {
        var image: CGImage
        var size: CGSize
        var center: CGPoint
        var angle: CGFloat
        var outline: [CGPoint]
        var hole: CGImage
    }
    private var floating: Floating?
    private var lasso: [CGPoint] = []
    private enum Drag {
        case lasso
        case move(start: CGPoint, from: CGPoint)
        case turn(start: CGFloat, from: CGFloat)
    }
    private var drag: Drag?
    private var dragStart = CGPoint.zero
    private var dragMoved = false
    private var poseBefore: (center: CGPoint, angle: CGFloat)?
    private let selectionLayer = CAShapeLayer()
    private let knobLayer = CAShapeLayer()
    private let removeButton = UIButton(type: .system)
    private static let knobGap: CGFloat = 26

    private let context: CGContext
    private var undoStack: [CGImage] = []
    private var last: [CGPoint] = []
    private var touch: UITouch?
    private let scale = CGFloat(StampStore.faceSide) / StampPad.side

    override init(frame: CGRect) {
        let n = StampStore.faceSide
        context = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        super.init(frame: frame)
        backgroundColor = .white
        // A second finger reaches the Stampbox's two-finger tap (Undo);
        // the drawing takes only the first.
        isMultipleTouchEnabled = true
        layer.magnificationFilter = .linear
        // Top down, in points.
        context.translateBy(x: 0, y: CGFloat(n))
        context.scaleBy(x: scale, y: -scale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.interpolationQuality = .high
        for l in [selectionLayer, knobLayer] {
            l.strokeColor = UIColor.systemBlue.cgColor
            l.lineWidth = 1.5
            l.isHidden = true
            layer.addSublayer(l)
        }
        selectionLayer.fillColor = UIColor.systemBlue.withAlphaComponent(0.06).cgColor
        selectionLayer.lineDashPattern = [6, 4]
        knobLayer.fillColor = UIColor.white.cgColor
        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: "trash")
        config.cornerStyle = .capsule
        config.baseBackgroundColor = .systemRed
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        removeButton.configuration = config
        removeButton.accessibilityLabel = "Remove the cut piece"
        removeButton.isHidden = true
        removeButton.addAction(UIAction { [weak self] _ in self?.removeSelection() }, for: .touchUpInside)
        addSubview(removeButton)
        clear(keepingUndo: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Nothing drawn (all white).
    var isBlank: Bool {
        guard let data = context.data else { return true }
        let n = StampStore.faceSide * StampStore.faceSide
        let p = data.bindMemory(to: UInt8.self, capacity: n)
        for i in 0..<n where p[i] < 250 { return false }
        return true
    }

    /// The face as drawn (a piece still floating is put down first).
    func face() -> CGImage? {
        placeSelection()
        return context.makeImage()
    }

    func clear(keepingUndo: Bool = true) {
        placeSelection()
        if keepingUndo { pushUndo() } else { undoStack.removeAll() }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        show()
    }

    func load(_ image: CGImage) {
        dropSelection()
        undoStack.removeAll()
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        paint(image)
        show()
    }

    /// Back a step (a piece floating goes back where it was cut from).
    func undo() {
        dropSelection()
        guard let image = undoStack.popLast() else { return }
        paint(image)
        show()
    }

    /// The whole face from an image of it.
    private func paint(_ image: CGImage) {
        // CGContext.draw puts an image's top at the rect's top only in an
        // unflipped space: unflip for it.
        context.saveGState()
        context.translateBy(x: 0, y: Self.side)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        context.restoreGState()
    }

    private func pushUndo() {
        guard let image = context.makeImage() else { return }
        undoStack.append(image)
        if undoStack.count > 30 { undoStack.removeFirst() }
    }

    private func show() {
        layer.contents = context.makeImage()
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard touch == nil, let t = touches.first else { return }
        touch = t
        let p = t.location(in: self)
        if shape == .cut {
            beginCut(at: p)
            return
        }
        pushUndo()
        if shape != .free {
            shapeStart = p
            shapeBase = undoStack.last
            return
        }
        // Smoothed through the midpoints of the eased samples.
        last = [p]
        eased = p
        easedTime = t.timestamp
        lastRaw = p
        speed = 0
        context.setFillColor(gray: white ? 1 : 0, alpha: 1)
        let dab = CGRect(x: p.x - tip / 2, y: p.y - tip / 2, width: tip, height: tip)
        if squareBrush { context.fill(dab) } else { context.fillEllipse(in: dab) }
        show()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touch, touches.contains(t) else { return }
        if shape == .cut {
            for c in event?.coalescedTouches(for: t) ?? [t] { moveCut(to: c.location(in: self)) }
            return
        }
        if let a = shapeStart {
            drawShape(from: a, to: t.location(in: self))
            show()
            return
        }
        for c in event?.coalescedTouches(for: t) ?? [t] { add(smoothed(c)) }
        show()
    }

    /// The touch's place, eased: each sample moves the pen part of the way
    /// to it, more the longer since the last and the faster the touch, so
    /// a tremor's quick wobbles mostly cancel while the stroke's own course
    /// comes through.
    private func smoothed(_ touch: UITouch) -> CGPoint {
        let p = touch.location(in: self)
        guard let e = eased else {
            eased = p
            easedTime = touch.timestamp
            lastRaw = p
            return p
        }
        let dt = max(touch.timestamp - easedTime, 0)
        easedTime = touch.timestamp
        if dt > 0 {
            let v = hypot(p.x - lastRaw.x, p.y - lastRaw.y) / CGFloat(dt)
            speed += (v - speed) * CGFloat(min(1, dt / 0.05))
        }
        lastRaw = p
        let tau = Self.easing / Double(1 + speed / Self.easingSpeed)
        let k = CGFloat(1 - exp(-dt / tau))
        let next = CGPoint(x: e.x + (p.x - e.x) * k, y: e.y + (p.y - e.y) * k)
        eased = next
        return next
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touch, touches.contains(t) else { return }
        if shape == .cut {
            endCut(at: t.location(in: self), cancelled: false)
            touch = nil
            return
        }
        if let a = shapeStart {
            let p = t.location(in: self)
            if hypot(p.x - a.x, p.y - a.y) >= 2 {
                drawShape(from: a, to: p)
            } else {
                // A tap draws no shape: nothing to undo either.
                if let base = shapeBase { paint(base) }
                _ = undoStack.popLast()
            }
            endShape()
            return
        }
        // To where the pen lifted (the easing trails it a little).
        add(t.location(in: self))
        if let a = last.last { segment(from: last.count >= 2 ? mid(last[last.count - 2], a) : a, control: a, to: a) }
        touch = nil
        last = []
        eased = nil
        show()
    }

    /// Cancelled (a second finger made the two-finger tap, say): the
    /// stroke or shape is taken back, as if it had not begun.
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touch, touches.contains(t) else { return }
        if shape == .cut {
            endCut(at: t.location(in: self), cancelled: true)
            touch = nil
            return
        }
        if shapeStart != nil {
            if let base = shapeBase { paint(base) }
            _ = undoStack.popLast()
            endShape()
            return
        }
        if let before = undoStack.popLast() { paint(before) }
        touch = nil
        last = []
        eased = nil
        show()
    }

    private func endShape() {
        shapeStart = nil
        shapeBase = nil
        touch = nil
        show()
    }

    /// The face as it was when the drag began, and the shape on it.
    private func drawShape(from a: CGPoint, to b: CGPoint) {
        if let base = shapeBase { paint(base) }
        let path = Self.path(shape, from: a, to: b)
        guard squareBrush else {
            context.setStrokeColor(gray: white ? 1 : 0, alpha: 1)
            context.setLineWidth(tip)
            context.addPath(path)
            context.strokePath()
            return
        }
        // The square swept along the shape's outline, a short straight
        // stretch at a time.
        context.setFillColor(gray: white ? 1 : 0, alpha: 1)
        for run in Self.polylines(path) {
            guard var prev = run.first else { continue }
            if run.count == 1 { sweepSquare(from: prev, to: prev) }
            for p in run.dropFirst() {
                sweepSquare(from: prev, to: p)
                prev = p
            }
        }
    }

    /// A path's subpaths as runs of points, its curves cut into short
    /// straight stretches (each at most about two points long).
    static func polylines(_ path: CGPath) -> [[CGPoint]] {
        var runs: [[CGPoint]] = []
        var run: [CGPoint] = []
        var start = CGPoint.zero
        func flush() {
            if !run.isEmpty { runs.append(run) }
            run = []
        }
        func curve(_ n: Int, _ at: (CGFloat) -> CGPoint) {
            for i in 1...max(n, 1) { run.append(at(CGFloat(i) / CGFloat(max(n, 1)))) }
        }
        path.applyWithBlock { e in
            let el = e.pointee
            let pts = el.points
            let cur = run.last ?? start
            switch el.type {
            case .moveToPoint:
                flush()
                start = pts[0]
                run = [pts[0]]
            case .addLineToPoint:
                run.append(pts[0])
            case .addQuadCurveToPoint:
                let c = pts[0], b = pts[1]
                let n = Int((hypot(c.x - cur.x, c.y - cur.y) + hypot(b.x - c.x, b.y - c.y)) / 2) + 1
                curve(n) { t in
                    let u = 1 - t
                    return CGPoint(x: u * u * cur.x + 2 * u * t * c.x + t * t * b.x,
                                   y: u * u * cur.y + 2 * u * t * c.y + t * t * b.y)
                }
            case .addCurveToPoint:
                let c1 = pts[0], c2 = pts[1], b = pts[2]
                let n = Int((hypot(c1.x - cur.x, c1.y - cur.y) + hypot(c2.x - c1.x, c2.y - c1.y)
                             + hypot(b.x - c2.x, b.y - c2.y)) / 2) + 1
                curve(n) { t in
                    let u = 1 - t
                    let a = u * u * u, bb = 3 * u * u * t, cc = 3 * u * t * t, d = t * t * t
                    return CGPoint(x: a * cur.x + bb * c1.x + cc * c2.x + d * b.x,
                                   y: a * cur.y + bb * c1.y + cc * c2.y + d * b.y)
                }
            case .closeSubpath:
                run.append(start)
                flush()
            @unknown default:
                break
            }
        }
        flush()
        return runs
    }

    /// The square brush moved straight from a to b: the shape it covers
    /// (the outline round the square at both ends), filled in the pen's
    /// colour. The fill colour is set by the caller.
    private func sweepSquare(from a: CGPoint, to b: CGPoint) {
        let h = tip / 2
        var pts: [CGPoint] = []
        for c in [a, b] {
            pts += [CGPoint(x: c.x - h, y: c.y - h), CGPoint(x: c.x + h, y: c.y - h),
                    CGPoint(x: c.x + h, y: c.y + h), CGPoint(x: c.x - h, y: c.y + h)]
        }
        let hull = Self.convexHull(pts)
        guard hull.count >= 3 else { return }
        context.addLines(between: hull)
        context.closePath()
        context.fillPath()
    }

    /// The convex hull of a few points, counterclockwise (monotone chain).
    static func convexHull(_ points: [CGPoint]) -> [CGPoint] {
        let p = points.sorted { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        guard p.count > 2 else { return p }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = [], upper: [CGPoint] = []
        for q in p {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], q) <= 0 { lower.removeLast() }
            lower.append(q)
        }
        for q in p.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], q) <= 0 { upper.removeLast() }
            upper.append(q)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    /// A shape dragged from a to b, in points. A line goes where it is
    /// drawn; the others fill the box dragged out, which turns square (a
    /// triangle equilateral) when it is nearly so.
    static func path(_ shape: Shape, from a: CGPoint, to b: CGPoint) -> CGPath {
        let path = CGMutablePath()
        var dx = b.x - a.x, dy = b.y - a.y
        switch shape {
        case .free, .cut:
            break
        case .line:
            path.move(to: a)
            path.addLine(to: b)
        case .square, .circle, .triangle:
            // Height over width when even: 1, or an equilateral triangle's.
            let even: CGFloat = shape == .triangle ? sqrt(3) / 2 : 1
            let w = abs(dx), h = abs(dy)
            if w > 0, h > 0, abs(h / (w * even) - 1) < 0.12 {
                let side = (w + h / even) / 2
                dx = (dx < 0 ? -1 : 1) * side
                dy = (dy < 0 ? -1 : 1) * side * even
            }
            let box = CGRect(x: min(a.x, a.x + dx), y: min(a.y, a.y + dy), width: abs(dx), height: abs(dy))
            switch shape {
            case .square:
                path.addRect(box)
            case .circle:
                path.addEllipse(in: box)
            default:
                // The point toward where the drag began (up, dragged down).
                let apexY = dy >= 0 ? box.minY : box.maxY
                let baseY = dy >= 0 ? box.maxY : box.minY
                path.move(to: CGPoint(x: box.midX, y: apexY))
                path.addLine(to: CGPoint(x: box.maxX, y: baseY))
                path.addLine(to: CGPoint(x: box.minX, y: baseY))
                path.closeSubpath()
            }
        }
        return path
    }

    private func add(_ p: CGPoint) {
        guard let a = last.last, hypot(p.x - a.x, p.y - a.y) >= 0.75 else { return }
        if last.count >= 2 {
            let b = last[last.count - 2]
            segment(from: mid(b, a), control: a, to: mid(a, p))
        } else {
            segment(from: a, control: a, to: mid(a, p))
        }
        last.append(p)
        if last.count > 3 { last.removeFirst() }
    }

    private func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }

    private func segment(from a: CGPoint, control c: CGPoint, to b: CGPoint) {
        guard squareBrush else {
            context.setStrokeColor(gray: white ? 1 : 0, alpha: 1)
            context.setLineWidth(tip)
            context.move(to: a)
            context.addQuadCurve(to: b, control: c)
            context.strokePath()
            return
        }
        let path = CGMutablePath()
        path.move(to: a)
        path.addQuadCurve(to: b, control: c)
        context.setFillColor(gray: white ? 1 : 0, alpha: 1)
        for run in Self.polylines(path) {
            guard var prev = run.first else { continue }
            if run.count == 1 { sweepSquare(from: prev, to: prev) }
            for p in run.dropFirst() {
                sweepSquare(from: prev, to: p)
                prev = p
            }
        }
    }

    // MARK: The knife

    /// With a piece floating: its knob turns it, anywhere else moves it (a
    /// tap off it puts it down). Without: drawing round a part cuts it out.
    private func beginCut(at p: CGPoint) {
        dragStart = p
        dragMoved = false
        if let f = floating {
            poseBefore = (f.center, f.angle)
            if let k = knobPoint(f), hypot(p.x - k.x, p.y - k.y) <= 24 {
                drag = .turn(start: f.angle, from: atan2(p.y - f.center.y, p.x - f.center.x))
            } else {
                drag = .move(start: f.center, from: p)
            }
        } else {
            drag = .lasso
            lasso = [p]
            showLasso()
        }
    }

    private func moveCut(to p: CGPoint) {
        if hypot(p.x - dragStart.x, p.y - dragStart.y) > 4 { dragMoved = true }
        switch drag {
        case .lasso?:
            guard let a = lasso.last, hypot(p.x - a.x, p.y - a.y) >= 1.5 else { return }
            lasso.append(CGPoint(x: min(max(p.x, 0), Self.side), y: min(max(p.y, 0), Self.side)))
            showLasso()
        case .move(let start, let from)?:
            guard var f = floating, dragMoved else { return }
            f.center = CGPoint(x: min(max(start.x + p.x - from.x, 0), Self.side),
                               y: min(max(start.y + p.y - from.y, 0), Self.side))
            floating = f
            drawFloating()
        case .turn(let start, let from)?:
            guard var f = floating else { return }
            f.angle = Self.held(start + atan2(p.y - f.center.y, p.x - f.center.x) - from)
            floating = f
            drawFloating()
        case nil:
            break
        }
    }

    private func endCut(at p: CGPoint, cancelled: Bool) {
        defer { drag = nil }
        switch drag {
        case .lasso?:
            let path = lasso
            lasso = []
            selectionLayer.isHidden = true
            if !cancelled { lift(path) }
        case .move?, .turn?:
            if cancelled, var f = floating, let before = poseBefore {
                f.center = before.center
                f.angle = before.angle
                floating = f
                drawFloating()
            } else if !dragMoved, let f = floating, !outlinePath(f).contains(p) {
                // A tap off it: it is put down.
                placeSelection()
            }
        case nil:
            break
        }
    }

    /// Holds at each 45° within 3°.
    private static func held(_ a: CGFloat) -> CGFloat {
        let step = CGFloat.pi / 4
        let near = (a / step).rounded() * step
        return abs(a - near) < 3 * .pi / 180 ? near : a
    }

    /// The part inside `polygon` (points) comes off the face and floats.
    private func lift(_ polygon: [CGPoint]) {
        guard polygon.count >= 3 else { return }
        let bounds = polygon.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        // Whole pixels, inside the face.
        let px = CGRect(x: bounds.minX * scale, y: bounds.minY * scale,
                        width: bounds.width * scale, height: bounds.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: StampStore.faceSide, height: StampStore.faceSide))
        guard px.width >= 4, px.height >= 4, let base = context.makeImage(), let cut = base.cropping(to: px) else { return }
        let rect = CGRect(x: px.minX / scale, y: px.minY / scale, width: px.width / scale, height: px.height / scale)
        let w = Int(px.width), h = Int(px.height)
        guard let piece = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
        piece.draw(cut, in: CGRect(x: 0, y: 0, width: w, height: h))
        // White off the cut (top down, in points from the piece's corner).
        piece.saveGState()
        piece.translateBy(x: 0, y: CGFloat(h))
        piece.scaleBy(x: scale, y: -scale)
        piece.translateBy(x: -rect.minX, y: -rect.minY)
        let outside = CGMutablePath()
        outside.addRect(rect.insetBy(dx: -1, dy: -1))
        outside.addLines(between: polygon)
        outside.closeSubpath()
        piece.addPath(outside)
        piece.setFillColor(gray: 1, alpha: 1)
        piece.fillPath(using: .evenOdd)
        piece.restoreGState()
        guard let image = piece.makeImage() else { return }
        // The face before the cut, for Undo.
        pushUndo()
        let hole = CGMutablePath()
        hole.addLines(between: polygon)
        hole.closeSubpath()
        context.addPath(hole)
        context.setFillColor(gray: 1, alpha: 1)
        context.fillPath()
        guard let rest = context.makeImage() else { return }
        let c = CGPoint(x: rect.midX, y: rect.midY)
        floating = Floating(image: image, size: rect.size, center: c, angle: 0,
                            outline: polygon.map { CGPoint(x: $0.x - c.x, y: $0.y - c.y) }, hole: rest)
        drawFloating()
    }

    /// The face with the piece taken out, and the piece where it floats
    /// (its white leaves what is under it).
    private func drawFloating() {
        guard let f = floating else { return }
        paint(f.hole)
        context.saveGState()
        context.setBlendMode(.darken)
        context.translateBy(x: f.center.x, y: f.center.y)
        context.rotate(by: f.angle)
        context.scaleBy(x: 1, y: -1)
        context.draw(f.image, in: CGRect(x: -f.size.width / 2, y: -f.size.height / 2,
                                         width: f.size.width, height: f.size.height))
        context.restoreGState()
        show()
        showSelection()
    }

    /// The floating piece is put down where it is (one Undo takes back
    /// the cut and the move together).
    func placeSelection() {
        guard floating != nil else { return }
        floating = nil
        hideSelection()
    }

    /// The floating piece is let go without putting it down: Undo, which
    /// calls this first, then brings back the face from before the cut.
    private func dropSelection() {
        floating = nil
        drag = nil
        lasso = []
        hideSelection()
    }

    /// The bin: the piece goes, its place left white.
    private func removeSelection() {
        guard let f = floating else { return }
        paint(f.hole)
        floating = nil
        hideSelection()
        show()
    }

    private func outlinePath(_ f: Floating) -> CGPath {
        let t = CGAffineTransform(translationX: f.center.x, y: f.center.y).rotated(by: f.angle)
        let path = CGMutablePath()
        path.addLines(between: f.outline, transform: t)
        path.closeSubpath()
        return path
    }

    /// The knob above the piece (below, when above is off the square).
    private func knobPoint(_ f: Floating) -> CGPoint? {
        let t = CGAffineTransform(translationX: f.center.x, y: f.center.y).rotated(by: f.angle)
        let up = CGPoint(x: 0, y: -f.size.height / 2 - Self.knobGap).applying(t)
        if bounds.insetBy(dx: 8, dy: 8).contains(up) { return up }
        return CGPoint(x: 0, y: f.size.height / 2 + Self.knobGap).applying(t)
    }

    private func showLasso() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = CGMutablePath()
        path.addLines(between: lasso)
        selectionLayer.path = path
        selectionLayer.isHidden = false
        knobLayer.isHidden = true
        CATransaction.commit()
    }

    private func showSelection() {
        guard let f = floating else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let outline = outlinePath(f)
        selectionLayer.path = outline
        selectionLayer.isHidden = false
        let t = CGAffineTransform(translationX: f.center.x, y: f.center.y).rotated(by: f.angle)
        let knob = CGMutablePath()
        if let k = knobPoint(f) {
            let edge = CGPoint(x: 0, y: (k.applying(t.inverted()).y < 0 ? -1 : 1) * f.size.height / 2).applying(t)
            knob.move(to: edge)
            knob.addLine(to: k)
            knob.addEllipse(in: CGRect(x: k.x - 7, y: k.y - 7, width: 14, height: 14))
        }
        knobLayer.path = knob
        knobLayer.isHidden = false
        CATransaction.commit()
        // The bin by the piece's top right, inside the square.
        let box = outline.boundingBox
        removeButton.sizeToFit()
        let size = removeButton.bounds.size
        removeButton.center = CGPoint(x: min(max(box.maxX + 4, size.width / 2 + 4), bounds.width - size.width / 2 - 4),
                                      y: min(max(box.minY - 4, size.height / 2 + 4), bounds.height - size.height / 2 - 4))
        removeButton.isHidden = false
    }

    private func hideSelection() {
        selectionLayer.isHidden = true
        knobLayer.isHidden = true
        removeButton.isHidden = true
    }
}

// MARK: - The stamp over the canvas

/// The stamp while its tool is selected: its face in the guides' blue,
/// in a square frame with a knob above it. One finger (or the Pencil)
/// drags it; two fingers (the first on it) move and turn it; the knob turns it; a tap
/// on it prints it. A Pencil tap away from it brings it there. It never
/// scales: it shows the size it prints at.
final class StampOverlay: UIView, UIGestureRecognizerDelegate {
    /// A tap on the stamp: print it here (its middle in view points, its
    /// turn on screen).
    var onPrint: ((CGPoint, CGFloat) -> Void)?
    private(set) var isActive = false
    /// The stamp's width on screen (view points), as it prints.
    var side: CGFloat = 200 { didSet { if side != oldValue { layoutStamp() } } }
    private var stampCenter: CGPoint?
    private var angle: CGFloat = 0

    private let body = UIView()
    private let faceView = UIImageView()
    private let frameLayer = CAShapeLayer()
    private let knobLayer = CAShapeLayer()
    private let angleLabel = UILabel()
    private let drag = UIPanGestureRecognizer()
    private let tap = UITapGestureRecognizer()
    private let twoMove = UIPanGestureRecognizer()
    private let twist = UIRotationGestureRecognizer()
    private var dragOffset: CGPoint?
    private var turning: (start: CGFloat, from: CGFloat)?
    private var twoStart: (center: CGPoint, angle: CGFloat, centroid: CGPoint, rotation: CGFloat)?
    private var twoDipped = false
    private var steadier = PoseSteadier()
    /// The tap's touch was the Pencil's.
    private var tapByPencil = false
    /// Touches the stamp has claimed and that are still down: while a
    /// finger is on it, a second finger anywhere joins it (to turn it).
    private var held: [UITouch] = []
    private static let knobGap: CGFloat = 30

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isHidden = true
        isUserInteractionEnabled = false
        body.isUserInteractionEnabled = false
        addSubview(body)
        faceView.contentMode = .scaleToFill
        body.addSubview(faceView)
        frameLayer.fillColor = RulerBand.fill.withAlphaComponent(0.12).cgColor
        frameLayer.strokeColor = RulerBand.ink.cgColor
        frameLayer.lineWidth = 1
        frameLayer.lineDashPattern = [6, 4]
        body.layer.addSublayer(frameLayer)
        knobLayer.fillColor = UIColor.white.withAlphaComponent(0.9).cgColor
        knobLayer.strokeColor = RulerBand.ink.cgColor
        knobLayer.lineWidth = 1.5
        body.layer.addSublayer(knobLayer)
        angleLabel.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        angleLabel.textColor = RulerBand.ink
        angleLabel.backgroundColor = UIColor(white: 1, alpha: 0.85)
        angleLabel.textAlignment = .center
        angleLabel.layer.cornerRadius = 8
        angleLabel.clipsToBounds = true
        angleLabel.isHidden = true
        addSubview(angleLabel)

        let fingerAndPencil = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                               NSNumber(value: UITouch.TouchType.pencil.rawValue),
                               NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        drag.maximumNumberOfTouches = 1
        drag.allowedTouchTypes = fingerAndPencil
        drag.addTarget(self, action: #selector(dragged(_:)))
        tap.allowedTouchTypes = fingerAndPencil
        tap.addTarget(self, action: #selector(tapped(_:)))
        twoMove.minimumNumberOfTouches = 2
        twoMove.maximumNumberOfTouches = 2
        twoMove.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        twoMove.addTarget(self, action: #selector(twoFingers(_:)))
        twist.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        twist.addTarget(self, action: #selector(twoFingers(_:)))
        for g in [drag, tap, twoMove, twist] as [UIGestureRecognizer] {
            g.delegate = self
            addGestureRecognizer(g)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(stampsChanged),
                                               name: StampStore.didChange, object: nil)
        stampsChanged()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setActive(_ on: Bool) {
        isActive = on
        isUserInteractionEnabled = on
        isHidden = !on
        if on { layoutStamp() }
    }

    /// The face, drawn again (another stamp chosen, or this one edited).
    @objc private func stampsChanged() {
        guard let id = StampStore.shared.selected, let image = StampStore.shared.image(id)?.cgImage else {
            faceView.image = nil
            return
        }
        faceView.image = Self.tinted(image)
    }

    /// The face in the guides' blue: the rubber tinted, the rest clear.
    private static func tinted(_ face: CGImage) -> UIImage? {
        let n = 400
        var gray = [UInt8](repeating: 255, count: n * n)
        let drew: Bool = gray.withUnsafeMutableBytes { b in
            guard let c = CGContext(data: b.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                                    space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .high
            c.draw(face, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drew else { return nil }
        var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0, a: CGFloat = 0
        RulerBand.ink.getRed(&r, green: &g, blue: &bl, alpha: &a)
        var rgba = [UInt8](repeating: 0, count: n * n * 4)
        for i in 0..<(n * n) {
            let cover = Float(255 - gray[i]) / 255 * 0.62
            rgba[i * 4] = UInt8(Float(r) * cover * 255)
            rgba[i * 4 + 1] = UInt8(Float(g) * cover * 255)
            rgba[i * 4 + 2] = UInt8(Float(bl) * cover * 255)
            rgba[i * 4 + 3] = UInt8(cover * 255)
        }
        let made: CGImage? = rgba.withUnsafeMutableBytes { b in
            CGContext(data: b.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
        return made.map { UIImage(cgImage: $0) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutStamp()
    }

    private func layoutStamp() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let c = clamped(stampCenter ?? CGPoint(x: bounds.midX, y: bounds.midY))
        stampCenter = c
        let s = side
        if body.bounds.size != CGSize(width: s, height: s) {
            body.transform = .identity
            body.bounds = CGRect(x: 0, y: 0, width: s, height: s)
            faceView.frame = body.bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            frameLayer.path = UIBezierPath(rect: body.bounds).cgPath
            let knob = UIBezierPath(ovalIn: CGRect(x: s / 2 - 8, y: -Self.knobGap - 8, width: 16, height: 16))
            knob.move(to: CGPoint(x: s / 2, y: -Self.knobGap + 8))
            knob.addLine(to: CGPoint(x: s / 2, y: 0))
            knobLayer.path = knob.cgPath
            CATransaction.commit()
        }
        body.center = c
        body.transform = CGAffineTransform(rotationAngle: angle)
        angleLabel.sizeToFit()
        angleLabel.bounds.size = CGSize(width: angleLabel.bounds.width + 16, height: angleLabel.bounds.height + 8)
        angleLabel.center = CGPoint(x: c.x, y: c.y - s / 2 - Self.knobGap - 30)
    }

    private func clamped(_ p: CGPoint) -> CGPoint {
        let r = bounds.insetBy(dx: 10, dy: 10)
        guard r.width > 0, r.height > 0 else { return p }
        return CGPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
    }

    /// A view point in the stamp's own square (0...side each way when on it).
    private func local(_ p: CGPoint) -> CGPoint {
        let c = stampCenter ?? .zero
        let d = CGPoint(x: p.x - c.x, y: p.y - c.y)
        return CGPoint(x: d.x * cos(angle) + d.y * sin(angle) + side / 2,
                       y: -d.x * sin(angle) + d.y * cos(angle) + side / 2)
    }

    func isOnStamp(_ p: CGPoint, slop: CGFloat = 12) -> Bool {
        guard isActive else { return false }
        let q = local(p)
        return q.x >= -slop && q.y >= -slop && q.x <= side + slop && q.y <= side + slop
    }

    private func isOnKnob(_ p: CGPoint) -> Bool {
        let q = local(p)
        return hypot(q.x - side / 2, q.y + Self.knobGap) <= 26
    }

    /// The stamp's own touches: on it, on its knob, the Pencil anywhere,
    /// or a finger anywhere while another finger holds the stamp. The
    /// canvas's gestures leave these alone.
    func claims(_ touch: UITouch) -> Bool {
        guard isActive else { return false }
        held.removeAll { $0.phase == .ended || $0.phase == .cancelled }
        if held.contains(where: { $0 === touch }) { return true }
        let p = touch.location(in: self)
        let mine = touch.type == .pencil || isOnStamp(p, slop: 40) || isOnKnob(p)
            || (touch.type == .direct && held.contains { $0.type == .direct })
        if mine { held.append(touch) }
        return mine
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard claims(touch) else { return false }
        if g === tap { tapByPencil = touch.type == .pencil }
        return true
    }

    /// The two-finger move and turn go together, and either can take over
    /// from a one-finger drag when a second finger comes down.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        let mine: [UIGestureRecognizer] = [drag, twoMove, twist]
        return mine.contains { $0 === g } && mine.contains { $0 === other }
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        if isOnStamp(p, slop: 0), let c = stampCenter {
            onPrint?(c, angle)
            // The print shows: the blue steps aside for a moment.
            faceView.alpha = 0
            frameLayer.opacity = 0.4
            UIView.animate(withDuration: 0.35, delay: 0.9, options: [.allowUserInteraction]) {
                self.faceView.alpha = 1
            } completion: { _ in
                self.frameLayer.opacity = 1
            }
        } else if tapByPencil {
            // The Pencil away from the stamp: the stamp comes to it.
            stampCenter = clamped(p)
            layoutStamp()
        }
    }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        // Two fingers have it.
        if twoStart != nil { return }
        let p = g.location(in: self)
        switch g.state {
        case .began:
            faceView.alpha = 1
            frameLayer.opacity = 1
            if isOnKnob(p), let c = stampCenter {
                turning = (angle, atan2(p.y - c.y, p.x - c.x))
            } else if isOnStamp(p, slop: 40), let c = stampCenter {
                dragOffset = CGPoint(x: c.x - p.x, y: c.y - p.y)
            } else {
                // The Pencil away from the stamp: it comes to the Pencil.
                dragOffset = .zero
            }
        case .changed, .ended:
            if let t = turning, let c = stampCenter {
                var a = t.start + atan2(p.y - c.y, p.x - c.x) - t.from
                a = Self.held(a)
                angle = a
                showAngle()
            } else if let o = dragOffset {
                stampCenter = clamped(CGPoint(x: p.x + o.x, y: p.y + o.y))
            }
            layoutStamp()
            if g.state == .ended { endDrag() }
        default:
            endDrag()
        }
    }

    private func endDrag() {
        turning = nil
        dragOffset = nil
        angleLabel.isHidden = true
    }

    /// Holds at each 45° within 3°.
    private static func held(_ a: CGFloat) -> CGFloat {
        let step = CGFloat.pi / 4
        let near = (a / step).rounded() * step
        return abs(a - near) < 3 * .pi / 180 ? near : a
    }

    private func showAngle() {
        var degrees = Int((angle * 180 / .pi).rounded()) % 360
        if degrees < 0 { degrees += 360 }
        angleLabel.text = "\(degrees)°"
        angleLabel.isHidden = false
    }

    @objc private func twoFingers(_ g: UIGestureRecognizer) {
        let active: (UIGestureRecognizer) -> Bool = { $0.state == .began || $0.state == .changed }
        guard active(twoMove) || active(twist) else {
            if twoStart != nil, let pose = steadier.settled() {
                stampCenter = pose.center
                angle = pose.angle
                layoutStamp()
            }
            twoStart = nil
            twoDipped = false
            steadier.reset()
            angleLabel.isHidden = true
            return
        }
        let source: UIGestureRecognizer = active(twoMove) ? twoMove : twist
        guard source.numberOfTouches >= 2, !active(twist) || twist.numberOfTouches >= 2 else {
            twoDipped = true
            return
        }
        if drag.state == .began || drag.state == .changed {
            // A second finger: the one-finger drag gives way.
            drag.isEnabled = false
            drag.isEnabled = true
            endDrag()
        }
        let centroid = source.location(in: self)
        if twoStart == nil || twoDipped, let c = stampCenter {
            twoStart = (c, angle, centroid, twist.rotation)
            twoDipped = false
        }
        guard let s = twoStart else { return }
        let a = Self.held(s.angle + (twist.rotation - s.rotation))
        let turn = a - s.angle
        let d = CGPoint(x: s.center.x - s.centroid.x, y: s.center.y - s.centroid.y)
        let rd = CGPoint(x: d.x * cos(turn) - d.y * sin(turn), y: d.x * sin(turn) + d.y * cos(turn))
        angle = a
        stampCenter = clamped(CGPoint(x: centroid.x + rd.x, y: centroid.y + rd.y))
        steadier.record(center: stampCenter ?? centroid, angle: angle)
        showAngle()
        layoutStamp()
    }
}
