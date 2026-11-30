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

    var title: String {
        didSet { nameLabel.text = title; refresh() }
    }
    private let nameLabel = UILabel()
    private let amountLabel = UILabel()
    private var startValue: Float = 0
    private var startY: CGFloat = 0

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
        let stack = UIStackView(arrangedSubviews: [nameLabel, amountLabel])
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
        accessibilityLabel = title
        accessibilityValue = amount
    }

    // The whole tinted box tracks the touch: put a finger or the Pencil
    // anywhere on the name or the amount and slide.
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        startValue = value
        startY = touch.location(in: self).y
        backgroundColor = UIColor.tintColor.withAlphaComponent(0.22)
        UISelectionFeedbackGenerator().selectionChanged()
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let next = startValue + Float((startY - touch.location(in: self).y) / travel)
        if next != value {
            value = next
            sendActions(for: .valueChanged)
        }
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        backgroundColor = .clear
    }

    override func cancelTracking(with event: UIEvent?) {
        backgroundColor = .clear
    }

    // A little slack around the box, so a touch on its edge still counts.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -2, dy: -1).contains(point)
    }

    override func accessibilityIncrement() {
        value += 0.05
        sendActions(for: .valueChanged)
    }

    override func accessibilityDecrement() {
        value -= 0.05
        sendActions(for: .valueChanged)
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

    static func load() -> [ToolPreset] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([ToolPreset].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [ToolPreset]) {
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key) }
    }

    /// The preset's icon: a short left-to-right stroke in its colour, drawn
    /// at the brush's real width on screen (its size in px is screen pixels
    /// on an unzoomed canvas). The icon is laid out against the sidebar's
    /// right edge, so a wide brush runs off the left edge of the screen.
    /// Ink fades with water; the sponge, which has no colour, is a grey
    /// band with holes, fine for a soft kitchen sponge and coarse and
    /// lumpy for a hard sea sponge, its ends round, square or torn like the
    /// sponge, with a pin when it keeps its pattern.
    func icon(displayScale: CGFloat) -> UIImage {
        let width = max(CGFloat(radius) * 2 / max(displayScale, 1), 0.5)
        let size = CGSize(width: ceil(max(44, width + 40)), height: ceil(max(26, width + 8)))
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let g = ctx.cgContext
            var stroke = uiColor
            switch kind {
            case .sponge: stroke = UIColor.systemGray.withAlphaComponent(0.7)
            case .ink: stroke = stroke.withAlphaComponent(CGFloat(1 - 0.6 * water) * CGFloat(0.4 + 0.6 * load))
            default: break
            }
            let inset = width / 2 + 3
            let mid = size.height / 2
            let bend = min(3, size.height * 0.1)
            let path = UIBezierPath()
            path.move(to: CGPoint(x: inset, y: mid + bend * 0.7))
            path.addCurve(to: CGPoint(x: size.width - inset, y: mid - bend * 0.7),
                          controlPoint1: CGPoint(x: size.width * 0.4, y: mid - bend),
                          controlPoint2: CGPoint(x: size.width * 0.6, y: mid + bend))
            let outline = kind == .sponge ? Int((self.shape ?? 0).rounded()) : 0
            path.lineCapStyle = outline == 1 ? .square : outline == 2 ? .butt : .round
            // A faint outline keeps white or pale colours visible on the panel.
            g.setStrokeColor(UIColor.separator.cgColor)
            path.lineWidth = width + 1.5
            path.stroke()
            g.setStrokeColor(stroke.cgColor)
            path.lineWidth = width
            path.stroke()
            if kind == .sponge {
                punchSpongeHoles(in: g, size: size, displayScale: displayScale)
                if outline == 2 { tearEdges(in: g, size: size, band: width, inset: inset) }
                if patternSeed != nil, let pin = UIImage(systemName: "pin.fill")?
                    .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal) {
                    let side = min(10, size.height * 0.45)
                    pin.draw(in: CGRect(x: size.width - side - 1, y: 1, width: side, height: side))
                }
            }
        }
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
