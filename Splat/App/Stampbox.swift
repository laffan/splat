// The stamp tool: stamps made in the stampbox (StampStore keeps them for
// the whole app), the stampbox itself (a modal: the stamps on the left, a
// black and white pen on the right), and the stamp on the canvas
// (StampOverlay), in the guides' blue, dragged and turned, then tapped to
// print.
import UIKit
import UIKit.UIGestureRecognizerSubclass

// MARK: - The stamps

/// The stamps made in the stampbox, shared by every drawing: one file per
/// stamp in Application Support/Stamps, and their order (newest first).
final class StampStore {
    static let shared = StampStore()
    /// Posted on the main queue when a stamp is added or deleted.
    static let changed = Notification.Name("StampStoreChanged")

    private(set) var stamps: [StampFace] = []
    private let folder: URL

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        folder = base.appendingPathComponent("Stamps", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        load()
    }

    private var orderURL: URL { folder.appendingPathComponent("order.json") }
    private func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".stamp") }

    private func load() {
        guard let data = try? Data(contentsOf: orderURL),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return }
        stamps = ids.compactMap { UUID(uuidString: $0) }.compactMap { id in
            (try? Data(contentsOf: url(id))).flatMap { Self.decode($0, id: id) }
        }
    }

    private func saveOrder() {
        let ids = stamps.map { $0.id.uuidString }
        if let data = try? JSONEncoder().encode(ids) { try? data.write(to: orderURL, options: .atomic) }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    func add(_ face: StampFace) {
        try? Self.encode(face).write(to: url(face.id), options: .atomic)
        stamps.insert(face, at: 0)
        saveOrder()
    }

    func delete(_ id: UUID) {
        stamps.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: url(id))
        saveOrder()
    }

    /// Its width and height (2 u32, little endian), then a byte a pixel.
    private static func encode(_ face: StampFace) -> Data {
        var d = Data()
        for v in [UInt32(face.width), UInt32(face.height)] {
            withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
        }
        d.append(contentsOf: face.pixels)
        return d
    }

    private static func decode(_ d: Data, id: UUID) -> StampFace? {
        let b = [UInt8](d)
        guard b.count >= 8 else { return nil }
        func u32(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 }
        let w = u32(0), h = u32(4)
        guard w > 0, h > 0, w <= 4096, h <= 4096, b.count == 8 + w * h else { return nil }
        return StampFace(id: id, width: w, height: h, pixels: Array(b[8...]))
    }

    /// The face as a picture: `color` where the rubber is raised, clear
    /// elsewhere (a template image when `color` is nil). `scale`: the
    /// picture's pixels per face pixel.
    static func image(of face: StampFace, color: UIColor? = nil, scale: CGFloat = 1) -> UIImage? {
        guard let provider = CGDataProvider(data: Data(face.pixels) as CFData),
              let mask = CGImage(width: face.width, height: face.height, bitsPerComponent: 8, bitsPerPixel: 8,
                                 bytesPerRow: face.width, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        let size = CGSize(width: face.width, height: face.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let g = ctx.cgContext
            // Upright: Core Graphics draws from the bottom.
            g.translateBy(x: 0, y: size.height)
            g.scaleBy(x: 1, y: -1)
            // The raised rubber (bright) as alpha.
            g.clip(to: CGRect(origin: .zero, size: size), mask: mask)
            (color ?? .black).setFill()
            g.fill(CGRect(origin: .zero, size: size))
        }
        return color == nil ? image.withRenderingMode(.alwaysTemplate) : image
    }
}

// MARK: - The editor

/// Where a stamp is drawn: up to 400 points square, white, with a black
/// pen (the raised rubber) or a white one (cut away). Kept at the
/// screen's resolution, so a stamp prints at the size it was drawn on a
/// page at its whole size.
final class StampEditorView: UIView {
    static let side: CGFloat = 400
    /// Black: the rubber stays (it prints); white: it is cut away.
    var penIsBlack = true
    /// The pen's tip across, in points.
    var tip: CGFloat = 8

    private var context: CGContext?
    private var pixelScale: CGFloat = 2
    private var last: CGPoint?
    private var activeTouch: UITouch?
    private(set) var isBlank = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .white
        isMultipleTouchEnabled = false
        layer.borderWidth = 1
        layer.borderColor = UIColor(white: 0.75, alpha: 1).cgColor
        accessibilityLabel = "Stamp drawing area"
        addGestureRecognizer(PenHold(target: nil, action: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if context == nil, let w = window { makeContext(scale: w.screen.scale) }
    }

    private func makeContext(scale: CGFloat) {
        pixelScale = max(1, scale)
        let n = Int(Self.side * pixelScale)
        guard let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                                space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
        // Points, top-left origin, as the view.
        c.translateBy(x: 0, y: CGFloat(n))
        c.scaleBy(x: pixelScale, y: -pixelScale)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        context = c
        clear()
    }

    func clear() {
        guard let c = context else { return }
        c.setFillColor(gray: 1, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        isBlank = true
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let image = context?.makeImage(), let g = UIGraphicsGetCurrentContext() else { return }
        g.interpolationQuality = .none
        g.saveGState()
        g.translateBy(x: 0, y: bounds.height)
        g.scaleBy(x: 1, y: -1)
        g.draw(image, in: bounds)
        g.restoreGState()
    }

    private func stroke(from a: CGPoint, to b: CGPoint) {
        guard let c = context else { return }
        c.setStrokeColor(gray: penIsBlack ? 0 : 1, alpha: 1)
        c.setLineWidth(tip)
        c.move(to: a)
        c.addLine(to: b)
        c.strokePath()
        if penIsBlack { isBlank = false }
        let r = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        setNeedsDisplay(r.insetBy(dx: -tip, dy: -tip))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let t = touches.first else { return }
        activeTouch = t
        let p = t.preciseLocation(in: self)
        last = p
        stroke(from: p, to: p)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        for c in event?.coalescedTouches(for: t) ?? [t] {
            let p = c.preciseLocation(in: self)
            if let l = last { stroke(from: l, to: p) }
            last = p
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        activeTouch = nil
        last = nil
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }

    /// What is drawn, as a stamp's face: cut to the drawing (and a few
    /// pixels round it), 255 where it is black. Nil when nothing is drawn.
    func face() -> StampFace? {
        guard let c = context, let data = c.data else { return nil }
        let n = c.width, stride = c.bytesPerRow
        let px = data.bindMemory(to: UInt8.self, capacity: stride * n)
        var lo = (x: n, y: n), hi = (x: -1, y: -1)
        for y in 0..<n {
            let row = px + y * stride
            for x in 0..<n where row[x] < 128 {
                lo.x = min(lo.x, x); hi.x = max(hi.x, x)
                lo.y = min(lo.y, y); hi.y = max(hi.y, y)
            }
        }
        guard hi.x >= lo.x, hi.y >= lo.y else { return nil }
        let pad = 6
        let x0 = max(lo.x - pad, 0), y0 = max(lo.y - pad, 0)
        let x1 = min(hi.x + pad, n - 1), y1 = min(hi.y + pad, n - 1)
        let w = x1 - x0 + 1, h = y1 - y0 + 1
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = px + (y0 + y) * stride + x0
            for x in 0..<w { out[y * w + x] = 255 - row[x] }
        }
        return StampFace(width: w, height: h, pixels: out)
    }
}

/// Takes a touch on the drawing area for itself the moment it lands, so
/// the sheet the stampbox sits in never reads a stroke as a drag to move
/// or close it. It draws nothing: the view's own touch handling does, and
/// still gets every touch.
private final class PenHold: UIGestureRecognizer {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible { state = .began }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .began || state == .changed { state = .changed }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .began || state == .changed { state = .ended } else { state = .failed }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .cancelled
    }

    /// Every other gesture on the way (the sheet's drag among them) waits
    /// for this one to fail, which it never does on the drawing area.
    override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool {
        other.view !== view
    }

    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}

// MARK: - The stampbox

/// The stamps made so far down the left (tap one to use it, hold one to
/// delete it); on the right, the editor, the pen's colour and tip, and +,
/// which makes what is drawn a stamp.
final class StampboxViewController: UIViewController {
    /// A stamp was picked: the stampbox has closed.
    var onPick: ((StampFace) -> Void)?

    private let column = UIStackView()
    private let columnScroll = UIScrollView()
    private let editor = StampEditorView(frame: CGRect(x: 0, y: 0, width: StampEditorView.side,
                                                       height: StampEditorView.side))
    private let penControl = UISegmentedControl(items: ["Black", "White"])
    private let tipSlider = UISlider()
    private let tipLabel = UILabel()
    private let addButton = UIButton(type: .system)
    private let emptyLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        preferredContentSize = CGSize(width: 720, height: 600)

        // The stamps, newest at the top.
        let side = UIView()
        side.backgroundColor = .secondarySystemBackground
        side.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(side)
        let heading = UILabel()
        heading.text = "Stamps"
        heading.font = .preferredFont(forTextStyle: .headline)
        heading.translatesAutoresizingMaskIntoConstraints = false
        side.addSubview(heading)
        columnScroll.translatesAutoresizingMaskIntoConstraints = false
        columnScroll.alwaysBounceVertical = true
        side.addSubview(columnScroll)
        column.axis = .vertical
        column.spacing = 12
        column.alignment = .center
        column.translatesAutoresizingMaskIntoConstraints = false
        columnScroll.addSubview(column)
        emptyLabel.text = "Stamps you make show here."
        emptyLabel.font = .preferredFont(forTextStyle: .footnote)
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.numberOfLines = 0
        emptyLabel.textAlignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        side.addSubview(emptyLabel)

        // The editor and its controls.
        let title = UILabel()
        title.text = "Stampbox"
        title.font = .preferredFont(forTextStyle: .title3)
        title.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(title)
        let close = UIButton(type: .close)
        close.accessibilityLabel = "Close Stampbox"
        close.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(close)
        editor.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(editor)

        penControl.selectedSegmentIndex = 0
        penControl.accessibilityLabel = "Pen colour"
        penControl.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.editor.penIsBlack = self.penControl.selectedSegmentIndex == 0
        }, for: .valueChanged)
        tipSlider.minimumValue = 2
        tipSlider.maximumValue = 40
        tipSlider.value = Float(editor.tip)
        tipSlider.accessibilityLabel = "Pen tip size"
        tipSlider.addAction(UIAction { [weak self] _ in self?.tipChanged() }, for: .valueChanged)
        tipLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        tipLabel.textColor = .secondaryLabel
        tipLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true
        let tipIcon = UIImageView(image: UIImage(systemName: "circle.fill"))
        tipIcon.tintColor = .label
        tipIcon.contentMode = .scaleAspectFit
        tipIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        let bottom = UIStackView(arrangedSubviews: [penControl, tipIcon, tipSlider, tipLabel])
        bottom.spacing = 12
        bottom.alignment = .center
        bottom.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottom)
        tipChanged()

        var plus = UIButton.Configuration.filled()
        plus.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
        plus.cornerStyle = .capsule
        addButton.configuration = plus
        addButton.accessibilityLabel = "Make Stamp"
        addButton.accessibilityHint = "Makes what is drawn a stamp and clears the drawing area"
        addButton.addAction(UIAction { [weak self] _ in self?.makeStamp() }, for: .touchUpInside)
        addButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(addButton)

        let s = StampEditorView.side
        // The space right of the stamps, which the editor is centred in.
        let right = UILayoutGuide()
        view.addLayoutGuide(right)
        NSLayoutConstraint.activate([
            right.leadingAnchor.constraint(equalTo: side.trailingAnchor),
            right.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            side.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            side.topAnchor.constraint(equalTo: view.topAnchor),
            side.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            side.widthAnchor.constraint(equalToConstant: 150),
            heading.topAnchor.constraint(equalTo: side.safeAreaLayoutGuide.topAnchor, constant: 16),
            heading.centerXAnchor.constraint(equalTo: side.centerXAnchor),
            columnScroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 12),
            columnScroll.leadingAnchor.constraint(equalTo: side.leadingAnchor),
            columnScroll.trailingAnchor.constraint(equalTo: side.trailingAnchor),
            columnScroll.bottomAnchor.constraint(equalTo: side.bottomAnchor),
            column.topAnchor.constraint(equalTo: columnScroll.contentLayoutGuide.topAnchor),
            column.bottomAnchor.constraint(equalTo: columnScroll.contentLayoutGuide.bottomAnchor, constant: -16),
            column.leadingAnchor.constraint(equalTo: columnScroll.frameLayoutGuide.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: columnScroll.frameLayoutGuide.trailingAnchor),
            emptyLabel.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 20),
            emptyLabel.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 12),
            emptyLabel.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -12),

            title.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            title.leadingAnchor.constraint(equalTo: side.trailingAnchor, constant: 24),
            close.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            editor.widthAnchor.constraint(equalToConstant: s),
            editor.heightAnchor.constraint(equalToConstant: s),
            editor.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 16),
            editor.centerXAnchor.constraint(equalTo: right.centerXAnchor),
            bottom.topAnchor.constraint(equalTo: editor.bottomAnchor, constant: 18),
            bottom.leadingAnchor.constraint(equalTo: editor.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: editor.trailingAnchor),
            addButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            addButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
            addButton.widthAnchor.constraint(equalToConstant: 56),
            addButton.heightAnchor.constraint(equalToConstant: 56),
        ])

        NotificationCenter.default.addObserver(self, selector: #selector(stampsChanged),
                                               name: StampStore.changed, object: nil)
        rebuildColumn()
    }

    private func tipChanged() {
        let v = CGFloat(tipSlider.value.rounded())
        editor.tip = v
        tipLabel.text = "\(Int(v)) pt"
        tipSlider.accessibilityValue = "\(Int(v)) points"
    }

    @objc private func stampsChanged() { rebuildColumn() }

    private func rebuildColumn() {
        column.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let stamps = StampStore.shared.stamps
        emptyLabel.isHidden = !stamps.isEmpty
        for (i, face) in stamps.enumerated() {
            var config = UIButton.Configuration.plain()
            // The picture fits the square whatever the stamp's shape.
            config.image = StampStore.image(of: face, color: .label, scale: 1).map { Self.fit($0, in: 96) }
            config.background.backgroundColor = .systemBackground
            config.background.cornerRadius = 8
            config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
            let b = UIButton(configuration: config)
            b.accessibilityLabel = "Stamp \(i + 1)"
            b.accessibilityHint = "Use this stamp. Hold to delete it."
            b.addAction(UIAction { [weak self] _ in self?.pick(face) }, for: .touchUpInside)
            b.addInteraction(UIContextMenuInteraction(delegate: self))
            b.tag = i
            b.widthAnchor.constraint(equalToConstant: 112).isActive = true
            b.heightAnchor.constraint(equalToConstant: 112).isActive = true
            column.addArrangedSubview(b)
        }
    }

    /// A picture drawn to fit a square of `side` points, aspect kept.
    static func fit(_ image: UIImage, in side: CGFloat) -> UIImage {
        let k = min(side / max(image.size.width, 1), side / max(image.size.height, 1))
        let size = CGSize(width: image.size.width * k, height: image.size.height * k)
        return UIGraphicsImageRenderer(size: size).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.withRenderingMode(.alwaysOriginal)
    }

    private func pick(_ face: StampFace) {
        let done = onPick
        dismiss(animated: true) { done?(face) }
    }

    private func makeStamp() {
        guard let face = editor.face() else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        StampStore.shared.add(face)
        editor.clear()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        columnScroll.setContentOffset(.zero, animated: true)
    }
}

extension StampboxViewController: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let i = interaction.view?.tag, StampStore.shared.stamps.indices.contains(i) else { return nil }
        let id = StampStore.shared.stamps[i].id
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: [UIAction(title: "Delete Stamp", image: UIImage(systemName: "trash"),
                                       attributes: .destructive) { _ in StampStore.shared.delete(id) }])
        }
    }
}

// MARK: - The stamp on the canvas

/// The stamp over the page, in the guides' blue: a finger or the Pencil
/// drags it, its knob or two fingers turn it (it is never scaled), and a
/// tap prints it in the current colour (the Pencil's pressure says how
/// hard). It sits on the page, so it follows the page as it slides, turns
/// and zooms. It takes only the touches that land on it or its knob.
final class StampOverlay: UIView {
    weak var renderer: Renderer?
    /// A tap: print here, this hard (0...1).
    var onPrint: ((Float) -> Void)?

    private(set) var face: StampFace?
    /// Where the stamp's centre sits on the page, in reference pixels.
    var pageCenter: SIMD2<Float> = .zero { didSet { refresh() } }
    /// Its angle on the page, radians.
    var pageRotation: Float = 0 { didSet { refresh() } }

    private let picture = UIImageView()
    private let stem = CAShapeLayer()
    private let knob = UIView()
    private static let knobRadius: CGFloat = 13
    private static let knobReach: CGFloat = 30

    private var touch: UITouch?
    private var touchStart: CGPoint = .zero
    private var touchTime: TimeInterval = 0
    private var maxForce: CGFloat = 0
    private var dragging = false
    private var turning = false
    private var startCenter: SIMD2<Float> = .zero
    private var startRotation: Float = 0
    private var twist: UIRotationGestureRecognizer!

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        picture.contentMode = .scaleToFill
        picture.isUserInteractionEnabled = false
        addSubview(picture)
        stem.strokeColor = RulerBand.ink.cgColor
        stem.lineWidth = 1.5
        stem.fillColor = nil
        layer.addSublayer(stem)
        knob.bounds = CGRect(x: 0, y: 0, width: Self.knobRadius * 2, height: Self.knobRadius * 2)
        knob.layer.cornerRadius = Self.knobRadius
        knob.backgroundColor = RulerBand.fill.withAlphaComponent(0.85)
        knob.layer.borderColor = RulerBand.ink.cgColor
        knob.layer.borderWidth = 1.5
        knob.isUserInteractionEnabled = false
        let arrow = UIImageView(image: UIImage(systemName: "arrow.clockwise",
                                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)))
        arrow.tintColor = RulerBand.ink
        arrow.center = CGPoint(x: Self.knobRadius, y: Self.knobRadius)
        knob.addSubview(arrow)
        addSubview(knob)
        twist = UIRotationGestureRecognizer(target: self, action: #selector(twisted(_:)))
        addGestureRecognizer(twist)
        isAccessibilityElement = true
        accessibilityLabel = "Stamp"
        accessibilityHint = "Drag to move it. Tap to print it in the current colour."
        accessibilityTraits = .button
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows `face` (nil hides the stamp). The guides' blue, faint enough
    /// that a print shows through it.
    func setFace(_ face: StampFace?) {
        self.face = face
        if let f = face {
            picture.image = StampStore.image(of: f, color: RulerBand.ink.withAlphaComponent(0.45), scale: 1)
            picture.layer.borderColor = RulerBand.ink.withAlphaComponent(0.6).cgColor
            picture.layer.borderWidth = 1
            picture.backgroundColor = RulerBand.fill.withAlphaComponent(0.12)
        }
        refresh()
    }

    // The stamp on screen: its centre, how many points a face pixel
    // spans, and its angle there.
    private func placement() -> (center: CGPoint, unit: CGFloat, angle: CGFloat)? {
        guard let r = renderer, let f = face, f.width > 0 else { return nil }
        let scale = superview?.contentScaleFactor ?? window?.screen.scale ?? 2
        let k = r.document.scale
        let c = pageCenter * k
        let a = r.viewPoint(fromCanvasPoint: c, scale: scale)
        let dir = SIMD2<Float>(cos(pageRotation), sin(pageRotation)) * k
        let b = r.viewPoint(fromCanvasPoint: c + dir, scale: scale)
        let unit = hypot(b.x - a.x, b.y - a.y)
        guard unit.isFinite, unit > 0 else { return nil }
        return (a, unit, atan2(b.y - a.y, b.x - a.x))
    }

    /// Turns it to stand upright on screen, however the page is turned.
    func makeUpright() {
        pageRotation = 0
        if let p = placement() { pageRotation = -Float(p.angle) }
    }

    /// After the page or the stamp moved.
    func refresh() {
        guard let f = face, let p = placement() else {
            picture.isHidden = true
            knob.isHidden = true
            stem.path = nil
            return
        }
        picture.isHidden = false
        knob.isHidden = false
        picture.transform = .identity
        picture.bounds = CGRect(x: 0, y: 0, width: CGFloat(f.width) * p.unit, height: CGFloat(f.height) * p.unit)
        picture.center = p.center
        picture.transform = CGAffineTransform(rotationAngle: p.angle)
        // The knob on a stem above its top edge, as it is turned.
        let up = CGPoint(x: sin(p.angle), y: -cos(p.angle))
        let edge = CGFloat(f.height) * p.unit / 2
        let top = CGPoint(x: p.center.x + up.x * edge, y: p.center.y + up.y * edge)
        let k = CGPoint(x: p.center.x + up.x * (edge + Self.knobReach), y: p.center.y + up.y * (edge + Self.knobReach))
        knob.center = k
        let path = UIBezierPath()
        path.move(to: top)
        path.addLine(to: CGPoint(x: k.x - up.x * Self.knobRadius, y: k.y - up.y * Self.knobRadius))
        stem.path = path.cgPath
    }

    /// After a print: the stamp fades for a moment so the print shows.
    func flash() {
        picture.alpha = 0.15
        UIView.animate(withDuration: 0.5, delay: 0.35, options: [.allowUserInteraction]) { self.picture.alpha = 1 }
    }

    private func onKnob(_ p: CGPoint) -> Bool {
        !knob.isHidden && hypot(p.x - knob.center.x, p.y - knob.center.y) <= Self.knobRadius + 10
    }

    private func onStamp(_ p: CGPoint) -> Bool {
        guard !picture.isHidden else { return false }
        let q = p.applying(CGAffineTransform(translationX: -picture.center.x, y: -picture.center.y)
            .concatenating(picture.transform.inverted()))
        let b = picture.bounds
        return abs(q.x) <= b.width / 2 + 8 && abs(q.y) <= b.height / 2 + 8
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        !isHidden && (onKnob(point) || onStamp(point))
    }

    private func canvas(_ p: CGPoint) -> SIMD2<Float>? {
        guard let r = renderer else { return nil }
        let scale = superview?.contentScaleFactor ?? window?.screen.scale ?? 2
        return r.canvasPoint(fromViewPoint: p, scale: scale) / r.document.scale
    }

    // One touch drags, turns by the knob or (lifted soon, without moving)
    // prints. Touches are kept here: the Pencil does not draw under the
    // stamp.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard touch == nil, let t = touches.first else { return }
        touch = t
        let p = t.location(in: self)
        touchStart = p
        touchTime = t.timestamp
        maxForce = t.force
        dragging = false
        turning = onKnob(p)
        startCenter = pageCenter
        startRotation = pageRotation
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touch, touches.contains(t), twist.state != .changed else { return }
        let p = t.location(in: self)
        maxForce = max(maxForce, t.force)
        if turning {
            let c = picture.center
            let a0 = atan2(touchStart.y - c.y, touchStart.x - c.x)
            let a1 = atan2(p.y - c.y, p.x - c.x)
            pageRotation = startRotation + Float(a1 - a0)
            return
        }
        if !dragging && hypot(p.x - touchStart.x, p.y - touchStart.y) > 8 { dragging = true }
        if dragging, let a = canvas(touchStart), let b = canvas(p) {
            pageCenter = startCenter + (b - a)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touch, touches.contains(t) else { return }
        touch = nil
        maxForce = max(maxForce, t.force)
        guard !dragging, !turning, twist.state == .possible || twist.state == .failed,
              t.timestamp - touchTime < 0.6 else { return }
        // The Pencil's pressure says how hard; a finger presses firmly.
        var pressure: Float = 0.8
        if t.type == .pencil, t.maximumPossibleForce > 0 {
            let f = Float(maxForce / t.maximumPossibleForce)
            pressure = 0.5 + 0.5 * min(1, f / 0.6)
        }
        onPrint?(pressure)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touch, touches.contains(t) else { return }
        touch = nil
    }

    @objc private func twisted(_ g: UIRotationGestureRecognizer) {
        switch g.state {
        case .began:
            dragging = true
            turning = false
        case .changed:
            pageRotation += Float(g.rotation)
            g.rotation = 0
        default:
            break
        }
    }

    override var accessibilityFrame: CGRect {
        get { UIAccessibility.convertToScreenCoordinates(picture.frame, in: self) }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        onPrint?(0.8)
        return true
    }
}
