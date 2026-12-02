// ColorWheel.swift
//
// The colour picker: a swatch in the sidebar that opens a wheel, hues
// around the outside and a square inside for saturation (left to right)
// and brightness (top to bottom) of the chosen hue. Colours change as the
// finger or Pencil moves.

import UIKit

/// The colour dot in the top bar. Tap it for the wheel; `.valueChanged` is
/// sent as the colour changes there. Setting `selectedColor` sends nothing.
final class ColorSwatchButton: UIControl, UIPopoverPresentationControllerDelegate {

    var selectedColor: UIColor? {
        didSet { swatch.backgroundColor = selectedColor ?? .clear }
    }

    private let swatch = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        swatch.isUserInteractionEnabled = false
        swatch.layer.cornerRadius = 15
        swatch.layer.borderWidth = 2
        swatch.layer.borderColor = UIColor(white: 0.85, alpha: 1).cgColor
        swatch.translatesAutoresizingMaskIntoConstraints = false
        addSubview(swatch)
        NSLayoutConstraint.activate([
            swatch.centerXAnchor.constraint(equalTo: centerXAnchor),
            swatch.centerYAnchor.constraint(equalTo: centerYAnchor),
            swatch.widthAnchor.constraint(equalToConstant: 30),
            swatch.heightAnchor.constraint(equalToConstant: 30),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        addAction(UIAction { [weak self] _ in self?.openPicker() }, for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: CGSize { CGSize(width: 40, height: 40) }

    override var isHighlighted: Bool {
        didSet { swatch.alpha = isHighlighted ? 0.6 : 1 }
    }

    private var host: UIViewController? {
        var r: UIResponder? = self
        while let next = r?.next {
            if let vc = next as? UIViewController { return vc }
            r = next
        }
        return nil
    }

    private func openPicker() {
        guard let host = host, host.presentedViewController == nil else { return }
        let vc = ColorWheelViewController(color: selectedColor ?? .black)
        vc.onChange = { [weak self] c in
            guard let self = self else { return }
            self.selectedColor = c
            self.sendActions(for: .valueChanged)
        }
        vc.modalPresentationStyle = .popover
        if let pop = vc.popoverPresentationController {
            pop.sourceView = self
            pop.sourceRect = bounds
            pop.permittedArrowDirections = [.up]
            pop.delegate = self
        }
        host.present(vc, animated: true)
    }

    func adaptivePresentationStyle(for controller: UIPresentationController,
                                   traitCollection: UITraitCollection) -> UIModalPresentationStyle { .none }
}

/// The popover: the wheel, and the colour before and now under it.
final class ColorWheelViewController: UIViewController {

    var onChange: ((UIColor) -> Void)?
    private let original: UIColor
    private let wheel = ColorWheelView()
    private let before = UIView()
    private let now = UIView()

    init(color: UIColor) {
        original = color
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = CGSize(width: 320, height: 372)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = BarView.fill.withAlphaComponent(1)
        wheel.color = original
        wheel.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.now.backgroundColor = self.wheel.color
            self.onChange?(self.wheel.color)
        }, for: .valueChanged)
        before.backgroundColor = original
        now.backgroundColor = original
        before.isAccessibilityElement = true
        before.accessibilityLabel = "Previous colour"
        before.accessibilityTraits = .button
        // Tap the previous colour to go back to it.
        before.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(revert)))
        let compare = UIStackView(arrangedSubviews: [before, now])
        compare.distribution = .fillEqually
        compare.layer.cornerRadius = 8
        compare.clipsToBounds = true
        for v in [wheel, compare] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        NSLayoutConstraint.activate([
            wheel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            wheel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            wheel.widthAnchor.constraint(equalToConstant: 296),
            wheel.heightAnchor.constraint(equalToConstant: 296),
            compare.topAnchor.constraint(equalTo: wheel.bottomAnchor, constant: 14),
            compare.leadingAnchor.constraint(equalTo: wheel.leadingAnchor, constant: 24),
            compare.trailingAnchor.constraint(equalTo: wheel.trailingAnchor, constant: -24),
            compare.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    @objc private func revert() {
        wheel.color = original
        now.backgroundColor = original
        onChange?(original)
    }
}

/// Hue ring around a saturation and brightness square.
final class ColorWheelView: UIControl {

    private(set) var hue: CGFloat = 0
    private(set) var saturation: CGFloat = 0
    private(set) var brightness: CGFloat = 0

    /// The chosen colour (sRGB). Setting it moves the knobs; a grey keeps
    /// the hue the wheel had.
    var color: UIColor {
        get { UIColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1) }
        set {
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if newValue.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
                if s > 0.001 && b > 0.001 { hue = min(max(h, 0), 1) }
                saturation = min(max(s, 0), 1)
                brightness = min(max(b, 0), 1)
            }
            setNeedsLayout()
        }
    }

    private let ring = UIImageView()
    private let square = UIView()
    private let whiteFade = CAGradientLayer()
    private let blackFade = CAGradientLayer()
    private let hueKnob = Knob()
    private let squareKnob = Knob()
    private var ringSize: CGSize = .zero

    private enum Drag { case hue, square }
    private var drag: Drag?

    // Geometry, from the bounds.
    private var wheelCenter: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
    private var outer: CGFloat { min(bounds.width, bounds.height) / 2 - 2 }
    private var thickness: CGFloat { outer * 0.17 }
    private var inner: CGFloat { outer - thickness }
    private var squareRect: CGRect {
        let side = (inner - 10) * sqrt(2)
        return CGRect(x: wheelCenter.x - side / 2, y: wheelCenter.y - side / 2, width: side, height: side)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = false
        whiteFade.colors = [UIColor.white.cgColor, UIColor.white.withAlphaComponent(0).cgColor]
        whiteFade.startPoint = CGPoint(x: 0, y: 0.5)
        whiteFade.endPoint = CGPoint(x: 1, y: 0.5)
        blackFade.colors = [UIColor.black.withAlphaComponent(0).cgColor, UIColor.black.cgColor]
        blackFade.startPoint = CGPoint(x: 0.5, y: 0)
        blackFade.endPoint = CGPoint(x: 0.5, y: 1)
        square.layer.addSublayer(whiteFade)
        square.layer.addSublayer(blackFade)
        square.layer.cornerRadius = 4
        square.clipsToBounds = true
        for v in [ring, square, hueKnob, squareKnob] as [UIView] {
            v.isUserInteractionEnabled = false
            addSubview(v)
        }
        isAccessibilityElement = true
        accessibilityLabel = "Colour wheel"
        accessibilityTraits = .adjustable
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != ringSize {
            ringSize = bounds.size
            ring.frame = bounds
            ring.image = Self.hueRing(size: bounds.size, outer: outer, inner: inner,
                                      scale: max(traitCollection.displayScale, 1))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        square.frame = squareRect
        whiteFade.frame = square.bounds
        blackFade.frame = square.bounds
        square.backgroundColor = UIColor(hue: hue, saturation: 1, brightness: 1, alpha: 1)
        let a = hue * 2 * .pi
        let mid = (outer + inner) / 2
        hueKnob.bounds = CGRect(x: 0, y: 0, width: thickness + 6, height: thickness + 6)
        hueKnob.center = CGPoint(x: wheelCenter.x + cos(a) * mid, y: wheelCenter.y - sin(a) * mid)
        hueKnob.fill = UIColor(hue: hue, saturation: 1, brightness: 1, alpha: 1)
        let r = squareRect
        squareKnob.bounds = CGRect(x: 0, y: 0, width: 26, height: 26)
        squareKnob.center = CGPoint(x: r.minX + saturation * r.width, y: r.minY + (1 - brightness) * r.height)
        squareKnob.fill = color
        CATransaction.commit()
        accessibilityValue = String(format: "Hue %.0f degrees, saturation %.0f%%, brightness %.0f%%",
                                    hue * 360, saturation * 100, brightness * 100)
    }

    // MARK: Touch

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let p = touch.location(in: self)
        let d = hypot(p.x - wheelCenter.x, p.y - wheelCenter.y)
        if d >= inner - 12 && d <= outer + 14 {
            drag = .hue
        } else if squareRect.insetBy(dx: -16, dy: -16).contains(p) {
            drag = .square
        } else {
            return false
        }
        move(to: p)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        move(to: touch.location(in: self))
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) { drag = nil }
    override func cancelTracking(with event: UIEvent?) { drag = nil }

    private func move(to p: CGPoint) {
        switch drag {
        case .hue:
            var a = atan2(wheelCenter.y - p.y, p.x - wheelCenter.x) / (2 * .pi)
            if a < 0 { a += 1 }
            hue = a
        case .square:
            let r = squareRect
            saturation = min(max((p.x - r.minX) / r.width, 0), 1)
            brightness = 1 - min(max((p.y - r.minY) / r.height, 0), 1)
        case nil:
            return
        }
        setNeedsLayout()
        layoutIfNeeded()
        sendActions(for: .valueChanged)
    }

    // VoiceOver: swipe up and down to step the brightness.
    override func accessibilityIncrement() {
        brightness = min(brightness + 0.05, 1)
        setNeedsLayout()
        sendActions(for: .valueChanged)
    }

    override func accessibilityDecrement() {
        brightness = max(brightness - 0.05, 0)
        setNeedsLayout()
        sendActions(for: .valueChanged)
    }

    // MARK: Drawing

    /// Hues around a ring, red at the right, turning anticlockwise, edges
    /// antialiased.
    private static func hueRing(size: CGSize, outer: CGFloat, inner: CGFloat, scale: CGFloat) -> UIImage? {
        let w = Int(size.width * scale), h = Int(size.height * scale)
        guard w > 0, h > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cx = CGFloat(w) / 2, cy = CGFloat(h) / 2
        let ro = outer * scale, ri = inner * scale
        for y in 0..<h {
            for x in 0..<w {
                let dx = CGFloat(x) + 0.5 - cx, dy = cy - (CGFloat(y) + 0.5)
                let d = hypot(dx, dy)
                let alpha = min(max(ro - d + 0.5, 0), 1) * min(max(d - ri + 0.5, 0), 1)
                guard alpha > 0 else { continue }
                var a = atan2(dy, dx) / (2 * .pi)
                if a < 0 { a += 1 }
                let (r, g, b) = rgb(hue: a)
                let i = (y * w + x) * 4
                // Premultiplied RGBA.
                pixels[i] = UInt8(r * alpha * 255 + 0.5)
                pixels[i + 1] = UInt8(g * alpha * 255 + 0.5)
                pixels[i + 2] = UInt8(b * alpha * 255 + 0.5)
                pixels[i + 3] = UInt8(alpha * 255 + 0.5)
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }

    /// Fully saturated, full brightness sRGB of a hue (0...1).
    private static func rgb(hue: CGFloat) -> (CGFloat, CGFloat, CGFloat) {
        let h = hue * 6
        let x = 1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)
        switch Int(h) % 6 {
        case 0: return (1, x, 0)
        case 1: return (x, 1, 0)
        case 2: return (0, 1, x)
        case 3: return (0, x, 1)
        case 4: return (x, 0, 1)
        default: return (1, 0, x)
        }
    }
}

/// A knob: a filled circle with a white rim and a dark outline, readable
/// on any colour.
private final class Knob: UIView {
    var fill: UIColor = .white { didSet { setNeedsDisplay() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ rect: CGRect) {
        let r = bounds.insetBy(dx: 2, dy: 2)
        let path = UIBezierPath(ovalIn: r)
        fill.setFill()
        path.fill()
        UIColor.white.setStroke()
        path.lineWidth = 3
        path.stroke()
        UIColor(white: 0, alpha: 0.45).setStroke()
        let rim = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        rim.lineWidth = 1
        rim.stroke()
    }
}
