// ToolSidebar.swift
//
// Pieces of the left-edge sidebar: the settings shown under the selected
// tool (a word and an amount, changed by holding it and sliding the Pencil
// or a finger up or down) and the presets saved below the tools.

import UIKit

/// A tool setting shown as its name and amount ("Size" over "30 px").
/// Hold it, then slide up to raise the amount or down to lower it; the
/// whole range takes `travel` points. `value` runs 0...1.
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
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.12
        hold.allowableMovement = 12
        addGestureRecognizer(hold)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityHint = "Hold and slide up or down to change."
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func refresh() {
        let amount = format(value)
        amountLabel.text = amount
        accessibilityLabel = title
        accessibilityValue = amount
    }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        let y = g.location(in: self).y
        switch g.state {
        case .began:
            startValue = value
            startY = y
            backgroundColor = UIColor.tintColor.withAlphaComponent(0.22)
            UISelectionFeedbackGenerator().selectionChanged()
        case .changed:
            let next = startValue + Float((startY - y) / travel)
            if next != value {
                value = next
                sendActions(for: .valueChanged)
            }
        default:
            backgroundColor = .clear
        }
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

    /// The preset's icon: a short left-to-right stroke in its colour, as
    /// thick as the brush (relative to the tool's size range). Ink thins
    /// with water; the sponge, which has no colour, is a soft grey band.
    func icon(sizeRange: ClosedRange<Float>) -> UIImage {
        let size = CGSize(width: 44, height: 26)
        let lo = sizeRange.lowerBound, hi = sizeRange.upperBound
        let t = CGFloat(log(Double(max(radius, lo) / lo)) / log(Double(hi / lo)))
        let width = 2 + 14 * min(max(t, 0), 1)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let g = ctx.cgContext
            var stroke = uiColor
            switch kind {
            case .sponge: stroke = UIColor.systemGray.withAlphaComponent(0.55)
            case .ink: stroke = stroke.withAlphaComponent(CGFloat(1 - 0.6 * water) * CGFloat(0.4 + 0.6 * load))
            default: break
            }
            let inset = width / 2 + 3
            let mid = size.height / 2
            let path = UIBezierPath()
            path.move(to: CGPoint(x: inset, y: mid + 2))
            path.addCurve(to: CGPoint(x: size.width - inset, y: mid - 2),
                          controlPoint1: CGPoint(x: size.width * 0.4, y: mid - 3),
                          controlPoint2: CGPoint(x: size.width * 0.6, y: mid + 3))
            path.lineCapStyle = .round
            // A faint outline keeps white or pale colours visible on the panel.
            g.setStrokeColor(UIColor.separator.cgColor)
            path.lineWidth = width + 1.5
            path.stroke()
            g.setStrokeColor(stroke.cgColor)
            path.lineWidth = width
            path.stroke()
        }
    }
}
