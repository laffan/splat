// ToolSidebar.swift
//
// Pieces of the left-edge sidebar: the settings shown under the selected
// tool (a word and an amount, changed by touching anywhere on it and
// sliding the Pencil or a finger up or down) and the presets saved below
// the tools.

import UIKit

/// A tool setting shown as its name and amount ("Size" over "30 px").
/// Touch it anywhere, then slide up to raise the amount or down to lower
/// it; the whole range takes `travel` points. `value` runs 0...1.
final class ScrubControl: UIControl {

    var value: Float = 0 {
        didSet { value = min(max(value, 0), 1); refresh() }
    }
    /// Text for the amount, from `value`.
    var format: (Float) -> String = { String(format: "%.0f%%", $0 * 100) } {
        didSet { refresh() }
    }
    /// Points of vertical travel for the whole range.
    var travel: CGFloat = 220
    /// Steps the value takes (the pencil's grades), nil for any value. A
    /// tick of the selection feedback marks each step.
    var snap: ((Float) -> Float)?
    /// How far one VoiceOver swipe moves the value.
    var step: Float = 0.05
    /// A double tap on it (a finger or the Pencil that did not slide); nil
    /// for none.
    var onDoubleTap: (() -> Void)?
    /// A picture in place of the amount (the stamp's design), from
    /// `value`; nil for the amount in words.
    var picture: ((Float) -> UIImage?)? {
        didSet { refresh() }
    }
    /// A tap on it (no slide, the value unchanged); nil for none. With a
    /// double tap as well, the first tap of a double tap counts too.
    var onTap: (() -> Void)?
    /// The name over the amount; off for a picture alone (the stamp).
    var showsTitle = true {
        didSet { nameLabel.isHidden = !showsTitle }
    }
    /// The picture's width and height.
    var pictureSide: CGFloat = 34 {
        didSet {
            pictureWidth?.constant = pictureSide
            pictureHeight?.constant = pictureSide
        }
    }
    private var pictureWidth: NSLayoutConstraint?
    private var pictureHeight: NSLayoutConstraint?

    var title: String {
        didSet { nameLabel.text = title; refresh() }
    }
    private let nameLabel = UILabel()
    private let amountLabel = UILabel()
    private let pictureView = UIImageView()
    private var startValue: Float = 0
    private var startY: CGFloat = 0
    /// How far the touch has strayed from where it came down (points).
    private var strayed: CGFloat = 0
    private var startPoint = CGPoint.zero

    init(title: String) {
        self.title = title
        super.init(frame: .zero)
        nameLabel.text = title
        nameLabel.font = .preferredFont(forTextStyle: .caption2)
        nameLabel.textColor = .secondaryLabel
        nameLabel.adjustsFontSizeToFitWidth = true
        nameLabel.minimumScaleFactor = 0.7
        amountLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        amountLabel.adjustsFontSizeToFitWidth = true
        amountLabel.minimumScaleFactor = 0.7
        pictureView.contentMode = .scaleAspectFit
        pictureView.isHidden = true
        pictureView.layer.cornerRadius = 4
        pictureView.layer.cornerCurve = .continuous
        pictureView.clipsToBounds = true
        pictureView.backgroundColor = UIColor(white: 1, alpha: 0.92)
        pictureView.translatesAutoresizingMaskIntoConstraints = false
        pictureWidth = pictureView.widthAnchor.constraint(equalToConstant: pictureSide)
        pictureHeight = pictureView.heightAnchor.constraint(equalToConstant: pictureSide)
        pictureWidth?.isActive = true
        pictureHeight?.isActive = true
        let stack = UIStackView(arrangedSubviews: [nameLabel, amountLabel, pictureView])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 0
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        layer.cornerRadius = 8
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityHint = "Touch and slide up or down to change."
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func refresh() {
        let amount = format(value)
        amountLabel.text = amount
        if let picture = picture {
            pictureView.image = picture(value)
            pictureView.isHidden = false
            amountLabel.isHidden = true
        } else {
            pictureView.isHidden = true
            amountLabel.isHidden = false
        }
        accessibilityLabel = title
        accessibilityValue = amount
    }

    // The whole tinted box tracks the touch: put a finger or the Pencil
    // anywhere on the name or the amount and slide.
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        startValue = value
        startY = touch.location(in: self).y
        startPoint = touch.location(in: self)
        strayed = 0
        backgroundColor = UIColor.tintColor.withAlphaComponent(0.22)
        UISelectionFeedbackGenerator().selectionChanged()
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let p = touch.location(in: self)
        strayed = max(strayed, hypot(p.x - startPoint.x, p.y - startPoint.y))
        var next = startValue + Float((startY - touch.location(in: self).y) / travel)
        if let snap = snap {
            next = snap(min(max(next, 0), 1))
            if next != value { UISelectionFeedbackGenerator().selectionChanged() }
        }
        if next != value {
            value = next
            sendActions(for: .valueChanged)
        }
        return true
    }

    // .editingDidEnd marks the end of a slide, for settings that act once
    // the finger lifts.
    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        backgroundColor = .clear
        sendActions(for: .editingDidEnd)
        // The second tap of a double tap, with no slide in it.
        if let t = touch, t.tapCount >= 2, strayed < 6, let tapped = onDoubleTap {
            if value != startValue {
                value = startValue
                sendActions(for: .valueChanged)
            }
            tapped()
        } else if let t = touch, strayed < 6, value == startValue,
                  t.tapCount == 1 || onDoubleTap == nil, let tapped = onTap {
            tapped()
        }
    }

    override func accessibilityActivate() -> Bool {
        guard let tapped = onTap else { return false }
        tapped()
        return true
    }

    override func cancelTracking(with event: UIEvent?) {
        backgroundColor = .clear
        sendActions(for: .editingDidEnd)
    }

    // A little slack around the box, so a touch on its edge still counts.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -2, dy: -1).contains(point)
    }

    override func accessibilityIncrement() {
        value = (snap ?? { $0 })(min(value + step, 1))
        sendActions(for: .valueChanged)
        sendActions(for: .editingDidEnd)
    }

    override func accessibilityDecrement() {
        value = (snap ?? { $0 })(max(value - step, 0))
        sendActions(for: .valueChanged)
        sendActions(for: .editingDidEnd)
    }
}

/// The six sizes every tool comes in, small to large (S1, S2, M1, M2, L1,
/// L2): marks 20 to 150 px across for the brushes and 4 to 25 for the
/// pencil (screen pixels on an unzoomed canvas), each about half again the
/// one before. A tool's radius is always one of its six; presets and
/// settings saved with other sizes take the nearest.
enum BrushSize {
    /// Each size's width (px across) for a tool: the brushes 20 to 150,
    /// the pencil 4 to 25, each step about half again the last.
    static func diameters(_ kind: ToolKind) -> [Float] {
        kind == .pencil ? [4, 6, 8, 12, 17, 25] : [20, 30, 45, 67, 100, 150]
    }
    static let names = ["S1", "S2", "M1", "M2", "L1", "L2"]
    static var count: Int { names.count }

    /// The size nearest a radius (px), by ratio.
    static func index(ofRadius r: Float, _ kind: ToolKind) -> Int {
        let d = max(r * 2, 0.01), list = diameters(kind)
        var best = 0
        for i in list.indices where abs(log(list[i] / d)) < abs(log(list[best] / d)) { best = i }
        return best
    }

    static func radius(ofIndex i: Int, _ kind: ToolKind) -> Float {
        let list = diameters(kind)
        return list[min(max(i, 0), list.count - 1)] / 2
    }
    static func snapped(_ r: Float, _ kind: ToolKind) -> Float { radius(ofIndex: index(ofRadius: r, kind), kind) }
    static func name(ofRadius r: Float, _ kind: ToolKind) -> String { names[index(ofRadius: r, kind)] }

    /// The Size control's 0...1 for a size, and back (one step a size).
    static func value(ofRadius r: Float, _ kind: ToolKind) -> Float { Float(index(ofRadius: r, kind)) / Float(count - 1) }
    static func index(ofValue v: Float) -> Int { Int((min(max(v, 0), 1) * Float(count - 1)).rounded()) }
}

/// Each tool's settings as last used, and the selected tool: kept across
/// drawings and launches.
struct ToolSettings: Codable, Equatable {
    var current: Int           // ToolKind.rawValue
    var tools: [ToolPreset]
    /// The sidebar's buttons top to bottom ("move", "zoom", "cut", "tool.<raw>");
    /// nil in settings saved before the tools could be put in order.
    var order: [String]? = nil

    static func load() -> ToolSettings? {
        guard let url = ToolPreset.settingsFile("ToolSettings.json"), let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(ToolSettings.self, from: data)
    }

    func save() {
        guard let url = ToolPreset.settingsFile("ToolSettings.json"),
              let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// Saved colours (sRGB 0...1, r g b), kept across drawings and launches.
enum ColorPresets {
    static func load() -> [[Float]] {
        guard let url = ToolPreset.settingsFile("ColorPresets.json"), let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([[Float]].self, from: data) else { return [] }
        return list.filter { $0.count == 3 }
    }

    static func save(_ list: [[Float]]) {
        guard let url = ToolPreset.settingsFile("ColorPresets.json"),
              let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func uiColor(_ c: [Float]) -> UIColor {
        let c = c + [0, 0, 0]
        return UIColor(red: CGFloat(c[0]), green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: 1)
    }
}

/// The colours and brushes used last on the canvas, newest first, kept
/// across launches (RecentColors.json, RecentBrushes.json).
enum Recents {
    static let colorLimit = 5
    static let brushLimit = 8

    static func loadColors() -> [[Float]] {
        guard let url = ToolPreset.settingsFile("RecentColors.json"), let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([[Float]].self, from: data) else { return [] }
        return Array(list.filter { $0.count == 3 }.prefix(colorLimit))
    }

    static func saveColors(_ list: [[Float]]) {
        guard let url = ToolPreset.settingsFile("RecentColors.json"),
              let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func loadBrushes() -> [ToolPreset] {
        guard let url = ToolPreset.settingsFile("RecentBrushes.json"), let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([ToolPreset].self, from: data) else { return [] }
        return Array(list.prefix(brushLimit))
    }

    static func saveBrushes(_ list: [ToolPreset]) {
        guard let url = ToolPreset.settingsFile("RecentBrushes.json"),
              let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// `rgb` first in `list`, a colour within a step of it taken out.
    static func adding(_ rgb: [Float], to list: [[Float]]) -> [[Float]] {
        var out = list.filter { c in !(c.count == 3 && zip(c, rgb).allSatisfy { abs($0 - $1) < 1.5 / 255 }) }
        out.insert(rgb, at: 0)
        return Array(out.prefix(colorLimit))
    }

    /// `brush` first in `list`, the same brush taken out (its colour too:
    /// a brush used in another colour is the same brush).
    static func adding(_ brush: ToolPreset, to list: [ToolPreset]) -> [ToolPreset] {
        var out = list.filter { !$0.sameBrush(as: brush) }
        out.insert(brush, at: 0)
        return Array(out.prefix(brushLimit))
    }
}

extension ToolPreset {
    /// The same tool and settings, whatever the colour.
    func sameBrush(as o: ToolPreset) -> Bool {
        var a = self, b = o
        a.color = []
        b.color = []
        return a == b
    }

    /// The settings in a few words, as the sliders name them.
    var summary: String {
        func pc(_ v: Float) -> String { "\(Int((v * 100).rounded()))%" }
        let size = BrushSize.name(ofRadius: radius, kind)
        switch kind {
        case .pencil:
            return [size, PencilGrade.name(of: hardness ?? PencilGrade.defaultHardness),
                    (soluble ?? false) ? "Water-soluble" : nil].compactMap { $0 }.joined(separator: " · ")
        case .ink:
            return "\(size) · Load \(pc(load)) · Water \(pc(water)) · Presence \(pc(presence))"
        case .oil:
            return "\(size) · Load \(pc(load)) · Density \(pc(paintDensity))"
        case .sponge:
            let shapes = ["Round", "Square", "Torn"]
            let s = shapes[min(max(Int((shape ?? 0).rounded()), 0), 2)]
            return "\(size) · Absorb \(pc(load)) · Softness \(pc(paintDensity)) · \(s)"
        }
    }
}

/// A saved set of colours, put back in place of the saved colours.
struct ColorGroup: Codable, Equatable {
    var name: String
    var colors: [[Float]]      // sRGB 0...1, r g b
}

enum ColorGroups {
    static func load() -> [ColorGroup] {
        guard let url = ToolPreset.settingsFile("ColorGroups.json"), let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([ColorGroup].self, from: data) else { return [] }
        return list.map { ColorGroup(name: $0.name, colors: $0.colors.filter { $0.count == 3 }) }
    }

    static func save(_ list: [ColorGroup]) {
        guard let url = ToolPreset.settingsFile("ColorGroups.json"),
              let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// A strip of the group's colours, for its row in the menu.
    static func swatch(_ colors: [[Float]]) -> UIImage {
        let n = max(min(colors.count, 8), 1)
        let size = CGSize(width: CGFloat(n) * 10 + 4, height: 14)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            for (i, c) in colors.prefix(8).enumerated() {
                ColorPresets.uiColor(c).setFill()
                UIBezierPath(ovalIn: CGRect(x: CGFloat(i) * 10, y: 1, width: 12, height: 12)).fill()
                UIColor(white: 0, alpha: 0.35).setStroke()
                let ring = UIBezierPath(ovalIn: CGRect(x: CGFloat(i) * 10 + 0.25, y: 1.25, width: 11.5, height: 11.5))
                ring.lineWidth = 0.5
                ring.stroke()
            }
        }.withRenderingMode(.alwaysOriginal)
    }
}

/// A saved tool with all its settings.
struct ToolPreset: Codable, Equatable {
    var tool: Int              // ToolKind.rawValue
    var radius: Float
    var load: Float
    var water: Float
    var presence: Float
    var paintDensity: Float
    var color: [Float]         // sRGB 0...1, r g b
    /// Sponge outline (0 round, 1 square, 2 torn); absent in older presets.
    var shape: Float?
    /// Sponge: the kept pattern (a stroke seed), or nil for a new one each press.
    var patternSeed: Float?
    /// Pencil: a water-soluble lead; absent in older presets.
    var soluble: Bool?
    /// Pencil: its grade's hardness (PencilGrade); absent in older presets,
    /// which were the 4B the pencil was before grades.
    var hardness: Float?

    var kind: ToolKind { ToolKind(rawValue: tool) ?? .ink }

    var uiColor: UIColor {
        let c = color + [0, 0, 0]
        return UIColor(red: CGFloat(c[0]), green: CGFloat(c[1]), blue: CGFloat(c[2]), alpha: 1)
    }

    static func components(of c: UIColor) -> [Float] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b].map { Float(min(max($0, 0), 1)) }
    }

    private static let key = "toolPresets.v1"

    /// A file in Application Support, written as soon as the presets
    /// change (user defaults are written lazily and can lose the last
    /// changes when the app is stopped from Xcode).
    static func settingsFile(_ name: String) -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent(name)
    }

    /// The saved presets: the file, or user defaults where presets were
    /// kept before.
    static func load() -> [ToolPreset] {
        let decoder = JSONDecoder()
        if let url = settingsFile("Presets.json"), let data = try? Data(contentsOf: url),
           let list = try? decoder.decode([ToolPreset].self, from: data) {
            return list
        }
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? decoder.decode([ToolPreset].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [ToolPreset]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        if let url = settingsFile("Presets.json") { try? data.write(to: url, options: .atomic) }
        UserDefaults.standard.set(data, forKey: key)
    }

    /// The preset's icon: a short left-to-right stroke in its colour, drawn
    /// at the brush's real width on screen (its size in px is screen pixels
    /// on an unzoomed canvas). The icon is laid out against the sidebar's
    /// right edge and is long enough that every stroke starts past the left
    /// edge of the screen: `reach` is how far that edge is from the icon's
    /// right edge, in points. A pencil or ink stroke lies on a strip of
    /// `paper` (the current paper, at about one canvas pixel to a screen
    /// pixel) when it is given.
    /// Each stroke looks like its medium (see `mediumStroke`): pencil grain,
    /// a dried ink stroke, oil's bristle ridges. The sponge, which has no
    /// colour, is a grey band with holes, fine for a soft kitchen sponge and
    /// coarse and lumpy for a hard sea sponge, its ends round, square or
    /// torn like the sponge, with a pin when it keeps its pattern.
    func icon(displayScale: CGFloat, reach: CGFloat = 0, paper: CGImage? = nil) -> UIImage {
        let width = max(CGFloat(radius) * 2 / max(displayScale, 1), 0.5)
        // The stroke runs from width/2 + 3 in from the left; its cap (as
        // wide again) and 8 points more go off the screen.
        let size = CGSize(width: ceil(max(44, width + 40, reach + width + 11)), height: ceil(max(26, width + 8)))
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let g = ctx.cgContext
            let inset = width / 2 + 3
            let mid = size.height / 2
            let bend = min(3, size.height * 0.1)
            if kind != .sponge {
                let onPaper = paper != nil && (kind == .pencil || kind == .ink)
                if onPaper, let paper = paper {
                    // The strip, square at the screen's edge, rounded at
                    // its right end; the paper's pixels tile it.
                    let strip = CGRect(x: 0, y: 1, width: size.width, height: size.height - 2)
                    let px = 1 / max(format.scale, 1)
                    let tile = CGRect(x: 0, y: 0, width: CGFloat(paper.width) * px, height: CGFloat(paper.height) * px)
                    g.saveGState()
                    UIBezierPath(roundedRect: strip, byRoundingCorners: [.topRight, .bottomRight],
                                 cornerRadii: CGSize(width: 4, height: 4)).addClip()
                    // Upright: this context runs top down, Core Graphics
                    // images bottom up (the paper's light comes from above).
                    g.translateBy(x: 0, y: size.height)
                    g.scaleBy(x: 1, y: -1)
                    g.draw(paper, in: tile, byTiling: true)
                    g.restoreGState()
                }
                if let stroke = mediumStroke(size: size, scale: max(format.scale, 1), width: width, inset: inset,
                                             mid: mid, bend: bend, band: !onPaper) {
                    stroke.draw(in: CGRect(origin: .zero, size: size))
                }
                if kind == .pencil, soluble == true, let drop = UIImage(systemName: "drop.fill")?
                    .withTintColor(.systemBlue, renderingMode: .alwaysOriginal) {
                    let side = min(10, size.height * 0.45)
                    drop.draw(in: CGRect(x: size.width - side - 1, y: 1, width: side * 0.75, height: side))
                }
                return
            }
            let path = UIBezierPath()
            path.move(to: CGPoint(x: inset, y: mid + bend * 0.7))
            path.addCurve(to: CGPoint(x: size.width - inset, y: mid - bend * 0.7),
                          controlPoint1: CGPoint(x: size.width * 0.4, y: mid - bend),
                          controlPoint2: CGPoint(x: size.width * 0.6, y: mid + bend))
            let outline = Int((self.shape ?? 0).rounded())
            path.lineCapStyle = outline == 1 ? .square : outline == 2 ? .butt : .round
            // A faint outline keeps the band visible on the panel.
            g.setStrokeColor(UIColor.separator.cgColor)
            path.lineWidth = width + 1.5
            path.stroke()
            g.setStrokeColor(UIColor.systemGray.withAlphaComponent(0.7).cgColor)
            path.lineWidth = width
            path.stroke()
            punchSpongeHoles(in: g, size: size, displayScale: displayScale)
            if outline == 2 { tearEdges(in: g, size: size, band: width, inset: inset) }
            if patternSeed != nil, let pin = UIImage(systemName: "pin.fill")?
                .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal) {
                let side = min(10, size.height * 0.45)
                pin.draw(in: CGRect(x: size.width - side - 1, y: 1, width: side, height: side))
            }
        }
    }

    /// The stroke in its medium, worked out pixel by pixel over a faint
    /// pale band (so a dark colour still shows on the dark sidebar):
    /// - Pencil: graphite caught on the paper's tooth, with fine streaks
    ///   along the stroke and broken edges.
    /// - Ink: a dried brush stroke that swells and tapers, its edge darker
    ///   where the ink pooled as it dried (more so with water), and a
    ///   dry-brush tail that splits into hairs (more so with less load).
    /// - Oil: bristle ridges along the stroke, lit on their crests, ragged
    ///   edges, and paint that runs thin toward the end with less paint.
    private func mediumStroke(size: CGSize, scale: CGFloat, width: CGFloat, inset: CGFloat, mid: CGFloat,
                              bend: CGFloat, band: Bool = true) -> UIImage? {
        let pw = Int(ceil(size.width * scale)), ph = Int(ceil(size.height * scale))
        guard pw > 0, ph > 0 else { return nil }
        typealias N = SidebarIcons
        let fs = Float(scale)
        let hw = Float(width / 2)
        let aa = 1 / (fs * hw)                       // one pixel, in half-widths
        let x0 = Float(inset), x1 = Float(max(size.width - inset, inset))
        let len = max(x1 - x0, 0.001)
        let m = Float(mid), b = Float(bend)
        let c = color + [0, 0, 0]
        let base = SIMD3<Float>(c[0], c[1], c[2])
        let paint = load, wet = water, density = paintDensity
        let grade = hardness ?? PencilGrade.defaultHardness
        var px = [UInt8](repeating: 0, count: pw * ph * 4)
        for y in 0..<ph {
            let v = (Float(y) + 0.5) / fs
            for x in 0..<pw {
                let u = (Float(x) + 0.5) / fs
                // Along the stroke (0 at its start, 1 at its end) and the
                // distance from its centre line in half-widths. The stroke
                // runs right to left: it starts full at the right, in
                // sight, and its tail (thinning, dry-brush hairs) runs off
                // the screen's left edge.
                let t = 1 - min(max((u - x0) / len, 0), 1)
                let centre = m + b * 0.7 * cos(Float.pi * t) - b * 0.5 * sin(2 * Float.pi * t)
                let dx = u < x0 ? x0 - u : (u > x1 ? u - x1 : 0)
                let dy = v - centre
                let s = (dx * dx + dy * dy).squareRoot() / hw
                if s > 1.3 { continue }
                var rgb = base
                var a: Float = 0
                var edge: Float = 1
                switch kind {
                case .pencil:
                    let tooth = N.noise(u / 0.9, v / 0.9, 11)
                    let mottle = N.noise(u / 4.5, v / 4.5, 12)
                    let streak = N.noise(u / 5, v / 0.8, 13)
                    let grain = 0.45 * tooth + 0.2 * mottle + 0.35 * streak
                    // Harder grades: greyer and grainier.
                    let bite = 0.32 + 0.22 * grade
                    let cover = 0.25 + 0.75 * N.smooth(bite, bite + 0.30, grain)
                    edge = 1 - 0.25 * N.noise(u / 1.5, v / 1.5, 14)
                    a = N.smooth(edge, edge - aa - 0.12, s) * cover * 0.95 * (1 - 0.6 * grade)
                case .ink:
                    let swell = 0.62 + 0.38 * sin(Float.pi * min(t * 1.1, 1))
                    edge = swell * (1 - 0.35 * N.smooth(0.8, 1, t)) * (1 - 0.05 * N.noise(u / 1.2, v / 1.2, 21))
                    let inside = N.smooth(edge + aa * 0.5, edge - aa, s)
                    let dry = min(max(N.smooth(0.4, 1, t) * (1.45 - paint), 0), 0.9)
                    let across = dy / hw * max(Float(width) / 2, 4) / 1.6
                    let hairs = 0.7 * N.noise(u / 14, across, 22) + 0.3 * N.noise(u / 3, across * 2, 23)
                    let keep = N.smooth(dry - 0.06, dry + 0.06, hairs)
                    let strength = (1 - 0.6 * wet) * (0.45 + 0.55 * paint)
                    let rim = N.smooth(0.55, 0.98, s / max(edge, 0.001)) * (0.2 + 0.6 * wet)
                    let bloom = (N.noise(u / 6, v / 6, 24) - 0.5) * wet * 0.5
                    a = inside * keep * min(max(strength * (0.78 + rim + bloom), 0), 1)
                case .oil:
                    let streaks = min(max(Float(width) / 1.8, 5), 60)
                    let across = dy / hw * streaks / 2
                    let ridge = 0.6 * N.noise(u / 22, across, 31) + 0.4 * N.noise(u / 6, across * 1.7, 32)
                    edge = 1 - 0.12 * N.noise(u / 9, across, 33)
                    let thin = min(max(N.smooth(0.62, 1, t) * (1.15 - paint), 0), 0.9)
                    let keep = N.smooth(thin - 0.08, thin + 0.08, ridge)
                    let inside = N.smooth(edge, edge - aa - 0.05, s)
                    let shade = 0.8 + 0.45 * (ridge - 0.5)
                    let light = N.smooth(0.66, 0.86, ridge) * 0.3
                    rgb = (base * shade + SIMD3<Float>(repeating: light))
                        .clamped(lowerBound: SIMD3<Float>(repeating: 0), upperBound: SIMD3<Float>(repeating: 1))
                    a = inside * keep * (0.82 + 0.18 * density)
                default:
                    break
                }
                a = min(max(a, 0), 1)
                // No band on paper: the paper shows round the stroke.
                let under = band ? N.smooth(edge + 2 * aa, edge, s) * 0.09 : 0
                // Premultiplied: the stroke over a pale band.
                let alpha = a + under * (1 - a)
                let out = rgb * a + SIMD3<Float>(repeating: under * (1 - a))
                let i = (y * pw + x) * 4
                px[i] = UInt8(min(max(out.x, 0), 1) * 255 + 0.5)
                px[i + 1] = UInt8(min(max(out.y, 0), 1) * 255 + 0.5)
                px[i + 2] = UInt8(min(max(out.z, 0), 1) * 255 + 0.5)
                px[i + 3] = UInt8(alpha * 255 + 0.5)
            }
        }
        guard let image = N.cgImage(px, width: pw, height: ph, alpha: true) else { return nil }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }

    /// Ragged bites out of the band's edges and ends, for a torn sponge.
    private func tearEdges(in g: CGContext, size: CGSize, band: CGFloat, inset: CGFloat) {
        var seed = UInt64(abs(radius * 733).rounded()) &+ 0x7F4A7C15
        func rnd() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(Double(seed >> 33) / Double(1 << 31))
        }
        g.setBlendMode(.clear)
        let mid = size.height / 2
        let n = 14
        for i in 0..<n {
            let x = inset + (size.width - 2 * inset) * (CGFloat(i) + rnd()) / CGFloat(n)
            let top = rnd() > 0.5
            let depth = band * (0.08 + 0.22 * rnd())
            let w = band * (0.15 + 0.3 * rnd())
            let edge = top ? mid - band / 2 - 2 : mid + band / 2 + 2
            let into = top ? edge + depth + 2 : edge - depth - 2
            let tri = UIBezierPath()
            tri.move(to: CGPoint(x: x - w, y: edge))
            tri.addLine(to: CGPoint(x: x, y: into))
            tri.addLine(to: CGPoint(x: x + w, y: edge))
            tri.close()
            tri.fill()
        }
        // Torn ends: notches into each end.
        for end in [inset, size.width - inset] {
            let dir: CGFloat = end == inset ? 1 : -1
            for _ in 0..<3 {
                let y = mid + (rnd() - 0.5) * band
                let d = band * (0.1 + 0.25 * rnd())
                let h = band * (0.1 + 0.15 * rnd())
                let tri = UIBezierPath()
                tri.move(to: CGPoint(x: end - dir * 2, y: y - h))
                tri.addLine(to: CGPoint(x: end + dir * d, y: y))
                tri.addLine(to: CGPoint(x: end - dir * 2, y: y + h))
                tri.close()
                tri.fill()
            }
        }
        g.setBlendMode(.normal)
    }

    /// Holes through the sponge band, at the sizes the sponge prints them:
    /// a cell of about 3 px for a soft kitchen sponge (softness 1) and 9 px,
    /// gathered into lumps, for a hard sea sponge (softness 0).
    private func punchSpongeHoles(in g: CGContext, size: CGSize, displayScale: CGFloat) {
        let soft = CGFloat(min(max(paintDensity, 0), 1))
        let px = 1 / max(displayScale, 1)
        let cell = (9 - 5.8 * soft) * px                 // hole spacing, points
        var seed = UInt64(abs(radius * 1000).rounded()) &+ UInt64(soft * 977) &+ 0x9E3779B9
        func rnd() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(Double(seed >> 33) / Double(1 << 31))
        }
        g.setBlendMode(.clear)
        let lumps = (0..<6).map { _ in (CGPoint(x: rnd() * size.width, y: rnd() * size.height), (0.25 + rnd() * 0.35) * size.height) }
        let n = Int(min(12000, size.width * size.height / (cell * cell)))
        for _ in 0..<n {
            let p = CGPoint(x: rnd() * size.width, y: rnd() * size.height)
            // The sea sponge's lumps: fewer, larger holes away from them.
            var r = cell * (0.25 + 0.25 * rnd())
            if soft < 1 {
                let near = lumps.contains { hypot(p.x - $0.0.x, p.y - $0.0.y) < $0.1 }
                if !near && rnd() > soft { r *= 1.8 }
            }
            g.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
        }
        g.setBlendMode(.normal)
    }
}

/// Sidebar icons drawn here rather than taken from SF Symbols.
enum SidebarIcons {
    /// Value noise in 0...1 on a unit lattice, smooth between its points.
    static func noise(_ x: Float, _ y: Float, _ seed: UInt32) -> Float {
        let xf = x.rounded(.down), yf = y.rounded(.down)
        var fx = x - xf, fy = y - yf
        fx = fx * fx * (3 - 2 * fx)
        fy = fy * fy * (3 - 2 * fy)
        let xi = Int(xf), yi = Int(yf)
        let a = lattice(xi, yi, seed), b = lattice(xi + 1, yi, seed)
        let c = lattice(xi, yi + 1, seed), d = lattice(xi + 1, yi + 1, seed)
        return a + (b - a) * fx + (c - a) * fy + (a - b - c + d) * fx * fy
    }

    private static func lattice(_ x: Int, _ y: Int, _ seed: UInt32) -> Float {
        var h = (UInt32(truncatingIfNeeded: x) &* 0x8DA6_B343) ^ (UInt32(truncatingIfNeeded: y) &* 0xD816_3841)
            ^ (seed &* 0xCB1A_B31F)
        h = (h ^ (h >> 13)) &* 0x5BD1_E995
        h ^= h >> 15
        return Float(h & 0xFF_FFFF) / Float(0xFF_FFFF)
    }

    /// Smoothstep from e0 to e1 (e1 may be below e0: then it falls).
    static func smooth(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
        let t = min(max((x - e0) / (e1 - e0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// An sRGB image from bytes, r g b a per pixel (premultiplied when
    /// `alpha`, the fourth byte unused otherwise), top row first.
    static func cgImage(_ bytes: [UInt8], width: Int, height: Int, alpha: Bool) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: info.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// A kitchen sponge seen from the side and a little above: a block of
    /// sponge with round pores, a scouring pad on top. A template image,
    /// so it takes the button's colour.
    static func sponge(pointSize: CGFloat = 26) -> UIImage {
        let w = pointSize * 1.25, h = pointSize
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            let g = ctx.cgContext
            UIColor.black.setFill()
            // Sponge block: the front face and the top face in perspective.
            let front = CGRect(x: w * 0.04, y: h * 0.40, width: w * 0.80, height: h * 0.50)
            let depth = CGPoint(x: w * 0.12, y: -h * 0.16)
            let top = UIBezierPath()
            top.move(to: CGPoint(x: front.minX, y: front.minY))
            top.addLine(to: CGPoint(x: front.minX + depth.x, y: front.minY + depth.y))
            top.addLine(to: CGPoint(x: front.maxX + depth.x, y: front.minY + depth.y))
            top.addLine(to: CGPoint(x: front.maxX, y: front.minY))
            top.close()
            let side = UIBezierPath()
            side.move(to: CGPoint(x: front.maxX, y: front.minY))
            side.addLine(to: CGPoint(x: front.maxX + depth.x, y: front.minY + depth.y))
            side.addLine(to: CGPoint(x: front.maxX + depth.x, y: front.maxY + depth.y))
            side.addLine(to: CGPoint(x: front.maxX, y: front.maxY))
            side.close()
            UIBezierPath(roundedRect: front, cornerRadius: h * 0.07).fill()
            top.fill()
            side.fill()
            // The scouring pad: a band across the top of the block, set off
            // from the sponge by a gap.
            let gapY = front.minY + front.height * 0.30
            g.setBlendMode(.clear)
            g.setLineWidth(max(h * 0.05, 1))
            g.move(to: CGPoint(x: front.minX - 1, y: gapY))
            g.addLine(to: CGPoint(x: front.maxX, y: gapY))
            g.addLine(to: CGPoint(x: front.maxX + depth.x + 1, y: gapY + depth.y))
            g.strokePath()
            // Pores in the sponge below the pad, of a few sizes.
            let pores: [(CGFloat, CGFloat, CGFloat)] = [
                (0.13, 0.65, 0.045), (0.28, 0.71, 0.035), (0.44, 0.64, 0.050), (0.60, 0.74, 0.040),
                (0.74, 0.65, 0.032), (0.19, 0.80, 0.035), (0.36, 0.81, 0.045), (0.52, 0.82, 0.030),
                (0.70, 0.81, 0.042), (0.92, 0.60, 0.028), (0.92, 0.74, 0.028),
            ]
            for (px, py, r) in pores {
                g.fillEllipse(in: CGRect(x: w * px - r * h, y: h * py - r * h, width: 2 * r * h, height: 2 * r * h))
            }
            g.setBlendMode(.normal)
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    /// A drop of water, filled with a check mark when on, outlined when off.
    static func soluble(on: Bool, pointSize: CGFloat = 17) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        guard let drop = UIImage(systemName: on ? "drop.fill" : "drop", withConfiguration: config) else { return nil }
        guard on, let check = UIImage(systemName: "checkmark.circle.fill",
                                       withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize * 0.55,
                                                                                      weight: .bold)) else { return drop }
        let size = CGSize(width: drop.size.width + check.size.width * 0.5, height: drop.size.height)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            drop.withTintColor(.tintColor, renderingMode: .alwaysOriginal).draw(at: .zero)
            let at = CGPoint(x: size.width - check.size.width, y: size.height - check.size.height)
            // A ring in the panel's colour keeps the check readable over the drop.
            UIColor.systemBackground.setFill()
            UIBezierPath(ovalIn: CGRect(origin: at, size: check.size).insetBy(dx: -1, dy: -1)).fill()
            check.withTintColor(.systemGreen, renderingMode: .alwaysOriginal).draw(at: at)
        }.withRenderingMode(.alwaysOriginal)
    }
}

/// A row or column of saved things (colours, brushes) that can be put in
/// order, as on the Home Screen: hold one and they all jiggle, each with a
/// delete badge at its upper left; drag one to move it. A touch anywhere
/// else ends it (the owner calls `setEditing(false)`). While it jiggles,
/// tapping an item does nothing.
final class JiggleList: UIView {
    let stack = UIStackView()
    /// An item moved from one place to another (once the drag ends).
    var onMove: ((Int, Int) -> Void)?
    /// An item's badge deleted it.
    var onDelete: ((Int) -> Void)?
    var onEditingChanged: ((Bool) -> Void)?
    /// The view whose upper left corner holds an item's badge.
    var badgeAnchor: (UIView) -> UIView = { $0 }
    /// Items have a delete badge while they jiggle (not the tools).
    var deletable = true
    /// A hold on an item this rejects doesn't start putting them in order
    /// (the tools' settings tray, which sits among them).
    var isMovable: (UIView) -> Bool = { _ in true }
    /// Runs as the list starts to jiggle, before its items do.
    var willBeginEditing: (() -> Void)?
    private(set) var isEditing = false

    private var badges: [ObjectIdentifier: UIButton] = [:]
    private let press = UILongPressGestureRecognizer()
    private var dragged: UIView?
    private var ghost: UIView?
    private var grab = CGPoint.zero
    private var dragFrom = 0

    /// `inset` leaves room around the items for their badges.
    init(axis: NSLayoutConstraint.Axis, inset: UIEdgeInsets) {
        super.init(frame: .zero)
        stack.axis = axis
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: inset.top),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset.bottom),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset.left),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset.right),
        ])
        press.addTarget(self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.5
        addGestureRecognizer(press)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var items: [UIView] { stack.arrangedSubviews }

    /// Puts these in place of the items there (they jiggle too if the list
    /// is being put in order).
    func setItems(_ views: [UIView]) {
        dropDrag()
        for v in stack.arrangedSubviews { v.removeFromSuperview() }
        for b in badges.values { b.removeFromSuperview() }
        badges.removeAll()
        for v in views { stack.addArrangedSubview(v) }
        if views.isEmpty {
            setEditing(false)
        } else if isEditing {
            layoutIfNeeded()
            for v in views { startJiggle(v) }
        }
    }

    func setEditing(_ on: Bool) {
        guard on != isEditing, !(on && items.isEmpty) else { return }
        if !on { endDrag() }
        if on { willBeginEditing?() }
        isEditing = on
        // While it jiggles, a short hold picks an item up.
        press.minimumPressDuration = on ? 0.15 : 0.5
        if on { layoutIfNeeded() }
        for v in items {
            if on { startJiggle(v) } else { stopJiggle(v) }
        }
        if on { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
        onEditingChanged?(on)
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === press else { return super.gestureRecognizerShouldBegin(g) }
        let p = g.location(in: stack)
        guard let v = items.first(where: { $0.frame.contains(p) }) else { return false }
        return isMovable(v)
    }

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: stack)
        switch g.state {
        case .began:
            guard let v = items.first(where: { $0.frame.contains(p) }) else { return }
            var at = p
            if !isEditing {
                // Starting may move the item (the tools' tray goes away);
                // keep the touch the same distance from its centre.
                let before = v.center
                setEditing(true)
                at.x += v.center.x - before.x
                at.y += v.center.y - before.y
            }
            beginDrag(v, at: at)
        case .changed:
            dragMoved(to: p)
        case .ended, .cancelled, .failed:
            endDrag()
        default:
            break
        }
    }

    // MARK: Jiggle and badges

    private func startJiggle(_ v: UIView) {
        v.isUserInteractionEnabled = false
        let key = ObjectIdentifier(v)
        if deletable && badges[key] == nil {
            let b = Badge(type: .custom)
            var config = UIButton.Configuration.filled()
            config.image = UIImage(systemName: "xmark",
                                   withConfiguration: UIImage.SymbolConfiguration(pointSize: 8, weight: .bold))
            config.baseBackgroundColor = UIColor(white: 0.36, alpha: 1)
            config.baseForegroundColor = .white
            config.cornerStyle = .capsule
            config.contentInsets = .zero
            b.configuration = config
            b.accessibilityLabel = "Delete"
            b.translatesAutoresizingMaskIntoConstraints = false
            b.addAction(UIAction { [weak self, weak v] _ in
                if let v = v { self?.delete(v) }
            }, for: .touchUpInside)
            addSubview(b)
            let anchor = badgeAnchor(v)
            let x = b.centerXAnchor.constraint(equalTo: anchor.leadingAnchor, constant: 7)
            x.priority = .defaultHigh
            NSLayoutConstraint.activate([
                b.widthAnchor.constraint(equalToConstant: 18),
                b.heightAnchor.constraint(equalToConstant: 18),
                x,
                b.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 1),
                b.centerYAnchor.constraint(equalTo: anchor.topAnchor, constant: 7),
            ])
            badges[key] = b
            b.transform = CGAffineTransform(scaleX: 0.2, y: 0.2)
            UIView.animate(withDuration: 0.2) { b.transform = .identity }
        }
        wobble(v)
    }

    private func stopJiggle(_ v: UIView) {
        v.layer.removeAnimation(forKey: "jiggle")
        v.isUserInteractionEnabled = true
        guard let b = badges.removeValue(forKey: ObjectIdentifier(v)) else { return }
        b.layer.removeAnimation(forKey: "jiggle")
        UIView.animate(withDuration: 0.15, animations: {
            b.alpha = 0
            b.transform = CGAffineTransform(scaleX: 0.2, y: 0.2)
        }, completion: { _ in b.removeFromSuperview() })
    }

    /// A small rocking, out of step from item to item; less for a wide one.
    private func wobble(_ v: UIView) {
        let width = max(v.bounds.width, badgeAnchor(v).bounds.width, 1)
        let angle = min(0.035, 3 / width)
        for layer in [v.layer, badges[ObjectIdentifier(v)]?.layer].compactMap({ $0 }) {
            let a = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            a.values = [-angle, angle, -angle]
            a.duration = 0.26 + Double.random(in: 0...0.05)
            a.timeOffset = Double.random(in: 0..<a.duration)
            a.repeatCount = .infinity
            layer.add(a, forKey: "jiggle")
        }
    }

    private func delete(_ v: UIView) {
        let badge = badges.removeValue(forKey: ObjectIdentifier(v))
        UIView.animate(withDuration: 0.18, animations: {
            v.transform = CGAffineTransform(scaleX: 0.2, y: 0.2)
            v.alpha = 0
            badge?.alpha = 0
        }, completion: { _ in
            badge?.removeFromSuperview()
            guard let i = self.items.firstIndex(of: v) else { return }
            v.removeFromSuperview()
            UIView.animate(withDuration: 0.2) { self.layoutIfNeeded() }
            self.onDelete?(i)
            if self.items.isEmpty { self.setEditing(false) }
        })
    }

    // MARK: Dragging

    /// The item stays in the list, hidden, as the gap it will drop into;
    /// a picture of it follows the touch along the list.
    private func beginDrag(_ v: UIView, at p: CGPoint) {
        guard dragged == nil, let i = items.firstIndex(of: v),
              let snap = v.snapshotView(afterScreenUpdates: false) else { return }
        v.layer.removeAnimation(forKey: "jiggle")
        snap.frame = stack.convert(v.frame, to: self)
        addSubview(snap)
        UIView.animate(withDuration: 0.15) {
            snap.transform = CGAffineTransform(scaleX: 1.12, y: 1.12)
            snap.alpha = 0.9
        }
        v.alpha = 0
        badges[ObjectIdentifier(v)]?.isHidden = true
        dragged = v
        ghost = snap
        dragFrom = i
        grab = CGPoint(x: v.center.x - p.x, y: v.center.y - p.y)
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func dragMoved(to p: CGPoint) {
        guard let v = dragged, let snap = ghost else { return }
        let vertical = stack.axis == .vertical
        var c = CGPoint(x: p.x + grab.x, y: p.y + grab.y)
        if vertical { c.x = v.center.x } else { c.y = v.center.y }
        snap.center = stack.convert(c, to: self)
        let along = vertical ? c.y : c.x
        let target = items.filter { $0 !== v && (vertical ? $0.center.y : $0.center.x) < along }.count
        guard let now = items.firstIndex(of: v), target != now else { return }
        stack.removeArrangedSubview(v)
        stack.insertArrangedSubview(v, at: target)
        UISelectionFeedbackGenerator().selectionChanged()
        UIView.animate(withDuration: 0.2) { self.layoutIfNeeded() }
    }

    private func endDrag() {
        guard let v = dragged, let snap = ghost else { return }
        dragged = nil
        ghost = nil
        let from = dragFrom
        let to = items.firstIndex(of: v) ?? from
        layoutIfNeeded()
        UIView.animate(withDuration: 0.2, animations: {
            snap.transform = .identity
            snap.frame = self.stack.convert(v.frame, to: self)
            snap.alpha = 1
        }, completion: { _ in
            snap.removeFromSuperview()
            v.alpha = 1
            self.badges[ObjectIdentifier(v)]?.isHidden = false
            if self.isEditing { self.wobble(v) }
        })
        if to != from { onMove?(from, to) }
    }

    /// Ends a drag without reporting it (the items are being replaced).
    private func dropDrag() {
        ghost?.removeFromSuperview()
        dragged?.alpha = 1
        dragged = nil
        ghost = nil
    }

    /// The delete badge, easier to hit than it looks.
    private final class Badge: UIButton {
        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            bounds.insetBy(dx: -8, dy: -8).contains(point)
        }
    }
}

/// A strip of colours, the hue across it and the lightness down it (white
/// at the top, black at the bottom), at the saturation set beside it.
/// Touch or drag to pick; the ring marks the colour picked.
final class HueLightnessStrip: UIControl {
    var hue: CGFloat = 0 {
        didSet { setNeedsLayout() }
    }
    var lightness: CGFloat = 0.5 {
        didSet { setNeedsLayout() }
    }
    var saturation: CGFloat = 1 {
        didSet {
            guard abs(saturation - oldValue) > 0.001 else { return }
            redraw()
            setNeedsLayout()
        }
    }
    private let imageView = UIImageView()
    private let marker = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.isUserInteractionEnabled = false
        imageView.contentMode = .scaleToFill
        imageView.layer.cornerRadius = 7
        imageView.layer.cornerCurve = .continuous
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        marker.isUserInteractionEnabled = false
        marker.bounds = CGRect(x: 0, y: 0, width: 14, height: 14)
        marker.layer.cornerRadius = 7
        marker.layer.borderWidth = 2
        marker.layer.borderColor = UIColor.white.cgColor
        marker.layer.shadowColor = UIColor.black.cgColor
        marker.layer.shadowOpacity = 0.5
        marker.layer.shadowRadius = 1.5
        marker.layer.shadowOffset = .zero
        addSubview(marker)
        isAccessibilityElement = true
        accessibilityLabel = "Colour strip"
        accessibilityTraits = .adjustable
        accessibilityHint = "Touch or drag: hue across, lightness up and down."
        redraw()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        marker.center = CGPoint(x: hue * bounds.width, y: (1 - lightness) * bounds.height)
        let c = Self.rgb(h: hue, s: saturation, l: lightness)
        marker.backgroundColor = UIColor(red: c.r, green: c.g, blue: c.b, alpha: 1)
    }

    private func redraw() {
        let w = 120, h = 32
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            let l = 1 - (CGFloat(y) + 0.5) / CGFloat(h)
            for x in 0..<w {
                let c = Self.rgb(h: (CGFloat(x) + 0.5) / CGFloat(w), s: saturation, l: l)
                let i = (y * w + x) * 4
                px[i] = UInt8(min(max(c.r, 0), 1) * 255 + 0.5)
                px[i + 1] = UInt8(min(max(c.g, 0), 1) * 255 + 0.5)
                px[i + 2] = UInt8(min(max(c.b, 0), 1) * 255 + 0.5)
            }
        }
        imageView.image = SidebarIcons.cgImage(px, width: w, height: h, alpha: false).map { UIImage(cgImage: $0) }
    }

    private func pick(_ touch: UITouch) {
        let p = touch.location(in: self)
        hue = min(max(p.x / max(bounds.width, 1), 0), 0.9999)
        lightness = min(max(1 - p.y / max(bounds.height, 1), 0), 1)
        sendActions(for: .valueChanged)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        pick(touch)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        pick(touch)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        sendActions(for: .editingDidEnd)
    }

    override func accessibilityIncrement() {
        hue = (hue + 0.03).truncatingRemainder(dividingBy: 1)
        sendActions(for: .valueChanged)
    }

    override func accessibilityDecrement() {
        hue = (hue + 0.97).truncatingRemainder(dividingBy: 1)
        sendActions(for: .valueChanged)
    }

    /// HSL (each 0...1) to sRGB.
    static func rgb(h: CGFloat, s: CGFloat, l: CGFloat) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let c = (1 - abs(2 * l - 1)) * s
        let hp = (h - h.rounded(.down)) * 6
        let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1))
        let m = l - c / 2
        switch Int(hp) {
        case 0: return (c + m, x + m, m)
        case 1: return (x + m, c + m, m)
        case 2: return (m, c + m, x + m)
        case 3: return (m, x + m, c + m)
        case 4: return (x + m, m, c + m)
        default: return (c + m, m, x + m)
        }
    }

    static func color(h: CGFloat, s: CGFloat, l: CGFloat) -> UIColor {
        let c = rgb(h: h, s: s, l: l)
        return UIColor(red: c.r, green: c.g, blue: c.b, alpha: 1)
    }

    /// sRGB to HSL (each 0...1); a grey has hue 0 and saturation 0.
    static func hsl(of color: UIColor) -> (h: CGFloat, s: CGFloat, l: CGFloat) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        r = min(max(r, 0), 1)
        g = min(max(g, 0), 1)
        b = min(max(b, 0), 1)
        let hi = max(r, g, b), lo = min(r, g, b)
        let l = (hi + lo) / 2
        let d = hi - lo
        guard d > 1e-6 else { return (0, 0, l) }
        let s = d / max(1 - abs(2 * l - 1), 1e-6)
        var h: CGFloat
        if hi == r {
            h = (g - b) / d
        } else if hi == g {
            h = (b - r) / d + 2
        } else {
            h = (r - g) / d + 4
        }
        h /= 6
        if h < 0 { h += 1 }
        return (h, min(s, 1), l)
    }
}

/// The tools as pictures (Splat/Assets.xcassets/Tools, cut from the sheets
/// in art/ by art/extract_tools.py): each brush, the pencil and the sponge
/// at several sizes, smallest first, and the craft knife for Cut. Each is
/// drawn at the size whose tip is as wide as the brush's mark (`pick`). The
/// pencil's lead and the brushes' bristles take the tool's colour, through
/// a grey mask of that part (`-tip`), shaded by the picture's own light,
/// and each picture shows the rest of its settings (`Look`).
enum ToolArt {
    /// What a picture shows of its tool's settings besides size and
    /// colour. The ink brush: its load is how strong the colour is at the
    /// tip, its water how far back up the hairs the colour fades. The oil
    /// brush: its paint is how far up the bristles the colour goes, its
    /// density the paint clumped on the bristles' end. The pencil: its
    /// grade printed on the barrel, with a drop beside it when the lead is
    /// water-soluble.
    struct Look: Equatable {
        var load: Float = 1
        var water: Float = 0.5
        var density: Float = 0
        var grade: String?
        var soluble = false

        static func ink(load: Float, water: Float) -> Look { Look(load: load, water: water) }
        static func oil(paint: Float, density: Float) -> Look { Look(load: paint, density: density) }
        static func pencil(hardness: Float, soluble: Bool) -> Look {
            Look(grade: PencilGrade.name(of: hardness), soluble: soluble)
        }

        /// The look of `kind` with these settings (nil for the sponge,
        /// whose picture shows none).
        static func of(_ kind: ToolKind, load: Float, water: Float, density: Float,
                       hardness: Float?, soluble: Bool) -> Look? {
            switch kind {
            case .ink: return .ink(load: load, water: water)
            case .oil: return .oil(paint: load, density: density)
            case .pencil: return .pencil(hardness: hardness ?? PencilGrade.defaultHardness, soluble: soluble)
            case .sponge: return nil
            }
        }

        static func of(_ preset: ToolPreset) -> Look? {
            of(preset.kind, load: preset.load, water: preset.water, density: preset.paintDensity,
               hardness: preset.hardness, soluble: preset.soluble ?? false)
        }

        /// The settings in the steps the pictures are drawn and kept in.
        static let steps: Float = 32
        static func step(_ v: Float) -> Int { Int((min(max(v, 0), 1) * steps).rounded()) }
        var key: String {
            "\(Self.step(load)) \(Self.step(water)) \(Self.step(density)) \(grade ?? "-") \(soluble)"
        }
    }

    // BEGIN GENERATED by art/extract_tools.py
    /// How wide each size picture's mark is, in points: the width its tip
    /// stands for (see tip_width in the script).
    static let tips: [ToolKind: [CGFloat]] = [
        .pencil: [2.0, 3.6, 5.8, 8.0, 13.2],
        .ink: [5.46, 7.54, 9.36, 11.96, 15.34, 18.2, 22.62, 27.04, 33.02, 42.12, 52.78],
        .oil: [4.4, 6.8, 9.2, 13.4, 17.6, 23.0, 27.8, 35.0, 50.2],
        .sponge: [22.27, 31.11, 39.61, 52.53, 70.38],
    ]
    // END GENERATED

    /// How far a picture may be drawn smaller or larger than it was cut,
    /// to bring its tip to the brush's width, and how tall it may get.
    static let minScale: CGFloat = 0.6
    static let maxScale: CGFloat = 1.5
    static let maxHeight: CGFloat = 64

    /// The size picture whose tip is nearest `width` (the brush's mark on
    /// screen, in points), and the scale that makes its tip that wide, as
    /// far as the limits above allow. The picture is never drawn so small
    /// that it stops short of the screen's edge, `reach` points left of
    /// its tip (this holds the sponge, which isn't lengthened, a little
    /// larger).
    static func pick(_ kind: ToolKind, width: CGFloat, reach: CGFloat = 76) -> (index: Int, scale: CGFloat) {
        guard let t = tips[kind], !t.isEmpty else { return (0, 1) }
        let w = max(width, 0.25)
        var best = 0
        for i in t.indices where abs(log(t[i] / w)) < abs(log(t[best] / w)) { best = i }
        var scale = min(max(w / t[best], minScale), maxScale)
        if let size = UIImage(named: name(kind, index: best))?.size {
            if size.height * scale > maxHeight { scale = max(maxHeight / size.height, minScale) }
            scale = max(scale, reach / max(size.width, 1))
        }
        return (best, scale)
    }

    static func name(_ kind: ToolKind, index: Int) -> String {
        let word: String
        switch kind {
        case .pencil: word = "pencil"
        case .ink: word = "ink"
        case .oil: word = "oil"
        case .sponge: word = "sponge"
        }
        return "tool-\(word)-\(index)"
    }

    /// The picture laid in a strip `width` points wide: the tool lies along
    /// it, its tip `tipInset` points from the right edge, the rest running
    /// off the left edge (the screen's). `color` (sRGB, 0...1) paints the
    /// tip as `look` has it; `flipped` turns it round, the other end out
    /// (the eraser). A pencil's grade (and drop) is printed on the barrel
    /// just short of the sharpened wood, the right way round either way.
    static func strip(_ name: String, width: CGFloat, tipInset: CGFloat, color: SIMD3<Float>?,
                      flipped: Bool, scale: CGFloat = 1, look: Look? = nil) -> UIImage? {
        guard let base = UIImage(named: name) else { return nil }
        let size = CGSize(width: base.size.width * scale, height: base.size.height * scale)
        var art = base.cgImage
        if let color = color, let tinted = tinted(name, color: color, look: look ?? Look()) { art = tinted }
        guard let cg = art else { return nil }
        let pad: CGFloat = 2
        let out = CGSize(width: width, height: ceil(size.height) + pad * 2)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: out, format: format).image { ctx in
            let g = ctx.cgContext
            let rect = CGRect(x: width - tipInset - size.width, y: pad, width: size.width, height: size.height)
            g.interpolationQuality = .high
            g.saveGState()
            // Core Graphics draws images bottom up; this context runs top
            // down. Flipped, the picture also turns end for end about its
            // own rect (the tip stays where the tip was).
            g.translateBy(x: flipped ? 2 * rect.midX : 0, y: out.height)
            g.scaleBy(x: flipped ? -1 : 1, y: -1)
            g.draw(cg, in: CGRect(x: rect.minX, y: out.height - rect.maxY, width: rect.width, height: rect.height))
            g.restoreGState()
            if let grade = look?.grade, let p = pixels(name), let end = p.barrelEnd, p.width > 0 {
                let perPixel = rect.width / CGFloat(p.width)
                printGrade(grade, soluble: look?.soluble ?? false, in: g, barrelEnd: rect.minX + CGFloat(end) * perPixel,
                           midY: rect.midY, barrelHeight: rect.height)
            }
        }
    }

    /// The grade (and, for a water-soluble lead, a drop before it) on the
    /// barrel, ending a little short of `barrelEnd`, in type sized to the
    /// barrel and made smaller where the strip shows little of it.
    private static func printGrade(_ grade: String, soluble: Bool, in g: CGContext, barrelEnd: CGFloat,
                                   midY: CGFloat, barrelHeight: CGFloat) {
        let right = barrelEnd - max(2, barrelHeight * 0.12)
        var size = min(max(barrelHeight * 0.4, 6), 12)
        func layout(_ size: CGFloat) -> (NSAttributedString, UIImage?, CGFloat) {
            let text = NSAttributedString(string: grade, attributes: [
                .font: UIFont.systemFont(ofSize: size, weight: .bold),
                .foregroundColor: UIColor(white: 0.28, alpha: 0.9),
                .kern: size * 0.02,
            ])
            var drop: UIImage?
            if soluble {
                drop = UIImage(systemName: "drop.fill",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: size * 0.85, weight: .bold))?
                    .withTintColor(.systemBlue, renderingMode: .alwaysOriginal)
            }
            let w = text.size().width + (drop.map { $0.size.width + size * 0.2 } ?? 0)
            return (text, drop, w)
        }
        var (text, drop, w) = layout(size)
        while right - w < 1, size > 5 {
            size -= 0.5
            (text, drop, w) = layout(size)
        }
        g.saveGState()
        // Only on the barrel: never over the wood.
        g.clip(to: CGRect(x: 0, y: midY - barrelHeight, width: max(right + 1, 0), height: barrelHeight * 2))
        var x = right - w
        if let drop {
            drop.draw(at: CGPoint(x: x, y: midY - drop.size.height / 2))
            x += drop.size.width + size * 0.2
        }
        let th = text.size().height
        text.draw(at: CGPoint(x: x, y: midY - th / 2))
        g.restoreGState()
    }

    // MARK: Tinting

    private struct Pixels {
        var rgba: [UInt8]          // premultiplied, sRGB
        var tip: [UInt8]           // 0...255, the part that takes the colour
        var width: Int, height: Int
        var reference: Float       // the tip's mean luminance
        /// The columns the tip's mask covers, from the ferrule (or the
        /// wood) to the point, and where its fade in from the ferrule (the
        /// brushes' masks start with one) reaches full.
        var tipStart = 0, tipEnd = 0, fadeEnd = 0
        /// The rows the tip covers, and the last column it covers in each
        /// row (-1 where none): the bristles' end.
        var tipTop = 0, tipBottom = 0
        var rowEnd: [Int] = []
        /// A pencil's: the first column of its sharpened wood.
        var barrelEnd: Int?
    }
    private static var pixelCache: [String: Pixels] = [:]
    private static var tintCache: [String: CGImage] = [:]

    private static func pixels(_ name: String) -> Pixels? {
        if let p = pixelCache[name] { return p }
        guard let base = UIImage(named: name)?.cgImage, let mask = UIImage(named: name + "-tip")?.cgImage else { return nil }
        let w = base.width, h = base.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        var tip = [UInt8](repeating: 0, count: w * h)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let drew = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        let drewMask = tip.withUnsafeMutableBytes { buf -> Bool in
            guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .high
            c.draw(mask, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew, drewMask else { return nil }
        var sum: Float = 0, weight: Float = 0
        for i in 0..<(w * h) where tip[i] > 0 && rgba[i * 4 + 3] > 0 {
            let a = Float(rgba[i * 4 + 3])
            let l = luma(Float(rgba[i * 4]) / a, Float(rgba[i * 4 + 1]) / a, Float(rgba[i * 4 + 2]) / a)
            let m = Float(tip[i]) / 255
            sum += l * m
            weight += m
        }
        var p = Pixels(rgba: rgba, tip: tip, width: w, height: h, reference: weight > 0 ? max(sum / weight, 0.05) : 0.5)
        var x0 = w, x1 = -1, y0 = h, y1 = -1
        p.rowEnd = [Int](repeating: -1, count: h)
        for y in 0..<h {
            for x in 0..<w where tip[y * w + x] > 0 {
                x0 = min(x0, x)
                x1 = max(x1, x)
                if tip[y * w + x] > 127 {
                    p.rowEnd[y] = x
                    y0 = min(y0, y)
                    y1 = max(y1, y)
                }
            }
        }
        if x1 >= x0 {
            p.tipStart = x0
            p.tipEnd = x1
            let mid = h / 2
            p.fadeEnd = (x0...x1).first { tip[mid * w + $0] >= 250 } ?? (x0 + (x1 - x0) / 2)
        }
        if y1 >= y0 {
            p.tipTop = y0
            p.tipBottom = y1
        }
        if name.hasPrefix("tool-pencil-") {
            // The wood: warm (red well above blue), opaque, not the lead.
            columns: for x in 0..<w {
                for y in 0..<h {
                    let i = y * w + x
                    let a = Int(rgba[i * 4 + 3])
                    if a > 128, tip[i] == 0, Int(rgba[i * 4]) - Int(rgba[i * 4 + 2]) > 35 * a / 255 {
                        p.barrelEnd = x
                        break columns
                    }
                }
            }
        }
        pixelCache[name] = p
        return p
    }

    private static func luma(_ r: Float, _ g: Float, _ b: Float) -> Float {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private static func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
        let t = min(max((x - e0) / max(e1 - e0, 1e-6), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// 0...1 from two numbers, the same each time (where clumps go).
    private static func noise(_ i: Int, _ k: UInt32) -> Float {
        var h = (UInt32(truncatingIfNeeded: i) &* 0x9E37_79B1) ^ (k &* 0x85EB_CA77)
        h ^= h >> 16
        h = h &* 0x7feb_352d
        h ^= h >> 15
        h = h &* 0x846c_a68b
        h ^= h >> 16
        return Float(h & 0xFFFF) / 65535
    }

    /// The picture with its tip in `color`: the colour darkened where the
    /// picture is darker than the tip's mean (shadows, the gaps between
    /// hairs) and lifted toward white where it is lighter (highlights).
    /// The ink brush's colour is as strong at the point as its load and
    /// fades back toward the ferrule over a length that grows with its
    /// water (from an eighth of the hairs when dry to all of them); the oil
    /// brush's covers its paint's share of the bristles from the end, with
    /// clumps of paint on the end as many and as large as its density.
    private static func tinted(_ name: String, color: SIMD3<Float>, look: Look) -> CGImage? {
        let q = (color * 63).rounded(.toNearestOrAwayFromZero)
        let ink = name.hasPrefix("tool-ink-"), oil = name.hasPrefix("tool-oil-")
        let key = "\(name) \(Int(q.x)) \(Int(q.y)) \(Int(q.z))" + (ink || oil ? " \(look.key)" : "")
        if let hit = tintCache[key] { return hit }
        guard var p = pixels(name) else { return nil }
        let c = q / 63
        let load = Float(Look.step(look.load)) / Look.steps
        let water = Float(Look.step(look.water)) / Look.steps
        let density = Float(Look.step(look.density)) / Look.steps
        // Per column: how much of the colour, and what the mask's fade in
        // from the ferrule is divided by to give the bristles' own outline
        // (kept from going to nothing, so the colour still eases in there).
        var share = [Float](repeating: 1, count: p.width)
        var divisor = [Float](repeating: 1, count: p.width)
        if ink || oil {
            let length = Float(max(p.tipEnd - p.tipStart, 1))
            let fade = Float(max(p.fadeEnd - p.tipStart + 1, 1))
            let g = 0.12 + 0.88 * water
            for x in 0..<p.width {
                let u = min(max(Float(x - p.tipStart) / length, 0), 1)
                share[x] = ink ? load * smoothstep(1 - g, 1 - 0.2 * g, u)
                    : (load > 0.01 ? smoothstep(1 - load - 0.04, 1 - load + 0.04, u) : 0)
                divisor[x] = max(min(Float(x - p.tipStart + 1) / fade, 1), 0.15)
            }
        }
        for i in 0..<(p.width * p.height) where p.tip[i] > 0 {
            let ai = p.rgba[i * 4 + 3]
            guard ai > 0 else { continue }
            let x = i % p.width
            let m = ink || oil ? min(Float(p.tip[i]) / 255 / divisor[x], 1) * share[x] : Float(p.tip[i]) / 255
            guard m > 0 else { continue }
            let a = Float(ai) / 255
            let r = Float(p.rgba[i * 4]) / 255 / a, g = Float(p.rgba[i * 4 + 1]) / 255 / a, b = Float(p.rgba[i * 4 + 2]) / 255 / a
            let s = min(max(luma(r, g, b) / p.reference, 0), 1.6)
            let shade = c * min(s, 1)
            let lift = min(max((s - 1) / 0.6, 0), 1) * 0.55
            let paint = shade + (SIMD3<Float>(repeating: 1) - shade) * lift
            let out = SIMD3<Float>(r, g, b) * (1 - m) + paint * m
            p.rgba[i * 4] = UInt8(min(max(out.x * a, 0), 1) * 255 + 0.5)
            p.rgba[i * 4 + 1] = UInt8(min(max(out.y * a, 0), 1) * 255 + 0.5)
            p.rgba[i * 4 + 2] = UInt8(min(max(out.z * a, 0), 1) * 255 + 0.5)
        }
        if oil, density > 0.01, load > 0.01, p.tipBottom > p.tipTop {
            addClumps(&p, color: c, density: density)
        }
        guard let image = SidebarIcons.cgImage(p.rgba, width: p.width, height: p.height, alpha: true) else { return nil }
        if tintCache.count > 64 { tintCache.removeAll() }
        tintCache[key] = image
        return image
    }

    /// Glossy clumps of paint along the oil brush's end, lit from the
    /// upper left: more of the end carries them, and they are larger, the
    /// denser the paint.
    private static func addClumps(_ p: inout Pixels, color c: SIMD3<Float>, density: Float) {
        let top = Float(p.tipTop), bottom = Float(p.tipBottom)
        let height = bottom - top + 1
        let r0 = max(height * (0.08 + 0.07 * density), 2.2)
        let span = height * (0.25 + 0.75 * density)
        let count = max(1, Int((span / (r0 * 1.1)).rounded()))
        func unit(_ v: SIMD3<Float>) -> SIMD3<Float> { v / (v * v).sum().squareRoot() }
        let light = unit(SIMD3<Float>(-0.45, -0.6, 0.66))
        let half = unit(light + SIMD3<Float>(0, 0, 1))
        let mid = (top + bottom) / 2 + (height - span) * (noise(0, 7) - 0.5) * 0.8
        for i in 0..<count {
            let r = r0 * (0.5 + 0.5 * noise(i, 1))
            let t = (Float(i) + 0.5) / Float(count) - 0.5 + (noise(i, 3) - 0.5) * 0.5 / Float(count)
            let cy = min(max(mid + t * span, top + r * 0.7), bottom - r * 0.7)
            let row = min(max(Int(cy.rounded()), 0), p.height - 1)
            let end = Float(p.rowEnd[row] >= 0 ? p.rowEnd[row] : p.tipEnd)
            let cx = end - r * max(0.6 + 0.9 * noise(i, 2), 0.9)
            let rx = r * (1.2 + 0.5 * noise(i, 4)), ry = r
            let xs = max(Int(cx - rx - 1), 0)...min(Int(cx + rx + 1), p.width - 1)
            let ys = max(Int(cy - ry - 1), 0)...min(Int(cy + ry + 1), p.height - 1)
            guard !xs.isEmpty, !ys.isEmpty else { continue }
            for y in ys {
                for x in xs {
                    let dx = (Float(x) + 0.5 - cx) / rx, dy = (Float(y) + 0.5 - cy) / ry
                    let d2 = dx * dx + dy * dy
                    guard d2 < 1 else { continue }
                    let cover = min(max((1 - d2.squareRoot()) * ry * 0.9, 0), 1)
                    let n = SIMD3<Float>(dx, dy, max(1 - d2, 0).squareRoot())
                    let lambert = min(max((n * light).sum(), 0), 1)
                    let spec = pow(min(max((n * half).sum(), 0), 1), 10)
                    let paint = c * (0.55 + 0.5 * lambert) + SIMD3<Float>(repeating: 0.35 * spec)
                    let i = (y * p.width + x) * 4
                    for k in 0..<3 {
                        let under = Float(p.rgba[i + k]) / 255
                        p.rgba[i + k] = UInt8(min(max(under * (1 - cover) + paint[k] * cover, 0), 1) * 255 + 0.5)
                    }
                    let a = Float(p.rgba[i + 3]) / 255
                    p.rgba[i + 3] = UInt8(min(max(a * (1 - cover) + cover, 0), 1) * 255 + 0.5)
                }
            }
        }
    }
}

/// The brushes used last, newest first: each row the tool's picture with
/// its name and settings under it. Tapping a row picks it and closes.
final class RecentBrushesViewController: UIViewController {
    struct Row {
        let image: UIImage?
        let title: String
        let summary: String
        let color: UIColor?
        /// Already among the presets.
        var saved = false
    }

    var onPick: ((Int) -> Void)?
    /// The + beside a brush: keep it as a preset (the list stays open).
    var onAdd: ((Int) -> Void)?
    private let rows: [Row]
    private static let rowHeight: CGFloat = 66
    private static let width: CGFloat = 300

    init(rows: [Row]) {
        self.rows = rows
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let heading = UILabel()
        heading.text = "Recent brushes"
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        let list = UIStackView()
        list.axis = .vertical
        list.spacing = 2
        for (i, row) in rows.enumerated() {
            list.addArrangedSubview(makeRow(row, index: i))
        }
        let stack = UIStackView(arrangedSubviews: [heading, list])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -14),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -28),
        ])
        let height = 14 + 18 + 8 + CGFloat(rows.count) * (Self.rowHeight + 2) + 10
        preferredContentSize = CGSize(width: Self.width, height: min(height, 560))
    }

    private func makeRow(_ row: Row, index: Int) -> UIView {
        let button = UIButton(type: .custom)
        button.layer.cornerRadius = 10
        button.accessibilityLabel = "\(row.title), \(row.summary)"
        button.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            let pick = self.onPick
            self.dismiss(animated: true)
            pick?(index)
        }, for: .touchUpInside)
        button.addAction(UIAction { b in
            (b.sender as? UIView)?.backgroundColor = .tertiarySystemFill
        }, for: [.touchDown, .touchDragEnter])
        button.addAction(UIAction { b in
            (b.sender as? UIView)?.backgroundColor = .clear
        }, for: [.touchUpInside, .touchUpOutside, .touchDragExit, .touchCancel])

        let art = UIImageView(image: row.image)
        art.contentMode = .scaleAspectFit
        let dot = UIView()
        dot.backgroundColor = row.color
        dot.isHidden = row.color == nil
        dot.layer.cornerRadius = 5
        dot.layer.borderWidth = 0.5
        dot.layer.borderColor = UIColor.separator.cgColor
        let title = UILabel()
        title.text = row.title
        title.font = .systemFont(ofSize: 14, weight: .medium)
        let summary = UILabel()
        summary.text = row.summary
        summary.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        summary.textColor = .secondaryLabel
        summary.numberOfLines = 2
        summary.adjustsFontSizeToFitWidth = true
        summary.minimumScaleFactor = 0.8
        for v in [art, dot, title, summary] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.isUserInteractionEnabled = false
            button.addSubview(v)
        }
        // +: keep this brush as a preset; a check once it is one.
        let add = UIButton(type: .system)
        add.translatesAutoresizingMaskIntoConstraints = false
        func showSaved(_ saved: Bool) {
            add.setImage(UIImage(systemName: saved ? "checkmark.circle.fill" : "plus.circle",
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)),
                         for: .normal)
            add.isEnabled = !saved
            add.accessibilityLabel = saved ? "Saved as a preset" : "Save as preset"
        }
        showSaved(row.saved)
        add.addAction(UIAction { [weak self] _ in
            self?.onAdd?(index)
            showSaved(true)
        }, for: .touchUpInside)
        button.addSubview(add)
        if !row.saved {
            button.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Save as preset") { [weak self] _ in
                self?.onAdd?(index)
                showSaved(true)
                return true
            }]
        }
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            art.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 4),
            art.topAnchor.constraint(equalTo: button.topAnchor, constant: 4),
            art.widthAnchor.constraint(equalToConstant: 120),
            art.heightAnchor.constraint(equalToConstant: 24),
            dot.leadingAnchor.constraint(equalTo: art.trailingAnchor, constant: 8),
            dot.centerYAnchor.constraint(equalTo: art.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
            title.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
            title.centerYAnchor.constraint(equalTo: art.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: add.leadingAnchor, constant: -4),
            add.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -2),
            add.centerYAnchor.constraint(equalTo: art.centerYAnchor),
            add.widthAnchor.constraint(equalToConstant: 36),
            add.heightAnchor.constraint(equalToConstant: 36),
            summary.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 8),
            summary.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -8),
            summary.topAnchor.constraint(equalTo: art.bottomAnchor, constant: 6),
        ])
        return button
    }
}
