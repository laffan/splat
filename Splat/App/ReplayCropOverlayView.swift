// ReplayCropOverlayView.swift
//
// Replay Crop's bounding-box editing over the canvas: drag inside the box to move it,
// drag a corner or edge handle to resize it. Crop / New / Cancel and the
// "only strokes in the box" switch sit below the box (inside it when there
// is no room). Works with finger or Pencil.

import UIKit

final class ReplayCropOverlayView: UIView {

    /// The box in this view's coordinates, and whether to redraw only the
    /// parts of strokes near it (faster) rather than every stroke whole.
    var onCrop: ((CGRect, Bool) -> Void)?
    var onNew: ((CGRect, Bool) -> Void)?
    var onCancel: (() -> Void)?

    /// The displayed canvas, in this view's coordinates; the box stays inside.
    private let limit: CGRect
    private(set) var cropRect: CGRect

    private let shades = (0..<4).map { _ in UIView(frame: .zero) }
    private let border = UIView(frame: .zero)
    private let handles = (0..<8).map { _ in UIView(frame: .zero) }
    private let buttons: UIStackView
    private let sizeLabel = UILabel()
    private let onlyInside = UISwitch()

    // Which edges a drag moves: (left, top, right, bottom); all = move.
    private var dragEdges: (Bool, Bool, Bool, Bool)?
    private var dragStart = CGPoint.zero
    private var rectStart = CGRect.zero
    private let handleReach: CGFloat = 28
    private let minimumSide: CGFloat = 40

    init(frame: CGRect, limit: CGRect) {
        self.limit = limit
        cropRect = limit.insetBy(dx: limit.width * 0.2, dy: limit.height * 0.2)
        var cropConfig = UIButton.Configuration.filled()
        cropConfig.title = "Crop"
        var newConfig = UIButton.Configuration.filled()
        newConfig.title = "New"
        var cancelConfig = UIButton.Configuration.gray()
        cancelConfig.title = "Cancel"
        let crop = UIButton(configuration: cropConfig)
        let new = UIButton(configuration: newConfig)
        let cancel = UIButton(configuration: cancelConfig)
        let onlyLabel = UILabel()
        onlyLabel.text = "Only strokes in the box"
        onlyLabel.textColor = .white
        buttons = UIStackView(arrangedSubviews: [cancel, crop, new, onlyInside, onlyLabel])
        super.init(frame: frame)
        backgroundColor = .clear
        for v in shades {
            v.backgroundColor = UIColor(white: 0, alpha: 0.45)
            v.isUserInteractionEnabled = false
            addSubview(v)
        }
        border.backgroundColor = .clear
        border.layer.borderWidth = 2
        border.layer.borderColor = UIColor(white: 1, alpha: 0.95).cgColor
        border.isUserInteractionEnabled = false
        addSubview(border)
        for h in handles {
            h.backgroundColor = .white
            h.layer.borderWidth = 1
            h.layer.borderColor = UIColor(white: 0.2, alpha: 1).cgColor
            h.layer.cornerRadius = 3
            h.isUserInteractionEnabled = false
            addSubview(h)
        }
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        sizeLabel.textColor = .white
        addSubview(sizeLabel)
        crop.addTarget(self, action: #selector(cropTapped), for: .touchUpInside)
        new.addTarget(self, action: #selector(newTapped), for: .touchUpInside)
        cancel.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        // On: strokes are trimmed to the box (faster). Off: every stroke is
        // redrawn whole, for paint or ink carried in from outside.
        onlyInside.isOn = true
        buttons.axis = .horizontal
        buttons.spacing = 10
        buttons.alignment = .center
        addSubview(buttons)
        isMultipleTouchEnabled = false
        layoutBox()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func cropTapped() { onCrop?(cropRect, onlyInside.isOn) }
    @objc private func newTapped() { onNew?(cropRect, onlyInside.isOn) }
    @objc private func cancelTapped() { onCancel?() }

    private func layoutBox() {
        let r = cropRect
        let b = bounds
        shades[0].frame = CGRect(x: b.minX, y: b.minY, width: b.width, height: max(r.minY - b.minY, 0))
        shades[1].frame = CGRect(x: b.minX, y: r.maxY, width: b.width, height: max(b.maxY - r.maxY, 0))
        shades[2].frame = CGRect(x: b.minX, y: r.minY, width: max(r.minX - b.minX, 0), height: r.height)
        shades[3].frame = CGRect(x: r.maxX, y: r.minY, width: max(b.maxX - r.maxX, 0), height: r.height)
        border.frame = r
        let xs = [r.minX, r.midX, r.maxX], ys = [r.minY, r.midY, r.maxY]
        var i = 0
        for (yi, y) in ys.enumerated() {
            for (xi, x) in xs.enumerated() where !(xi == 1 && yi == 1) {
                handles[i].frame = CGRect(x: x - 8, y: y - 8, width: 16, height: 16)
                i += 1
            }
        }
        sizeLabel.text = String(format: "%.0f × %.0f pt", r.width, r.height)
        sizeLabel.frame = CGRect(x: r.minX, y: r.minY - 22, width: 200, height: 18)
        let size = CGSize(width: 470, height: 40)
        let below = r.maxY + 12 + size.height <= b.maxY
        let y = below ? r.maxY + 12 : r.maxY - size.height - 12
        let x = min(max(r.midX - size.width / 2, b.minX + 8), b.maxX - size.width - 8)
        buttons.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutBox()
    }

    // MARK: Dragging

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first else { return }
        let p = t.location(in: self)
        let r = cropRect
        let nearL = abs(p.x - r.minX) < handleReach, nearR = abs(p.x - r.maxX) < handleReach
        let nearT = abs(p.y - r.minY) < handleReach, nearB = abs(p.y - r.maxY) < handleReach
        let withinX = p.x > r.minX - handleReach && p.x < r.maxX + handleReach
        let withinY = p.y > r.minY - handleReach && p.y < r.maxY + handleReach
        if withinX && withinY && (nearL || nearR || nearT || nearB) {
            dragEdges = (nearL && withinY, nearT && withinX, nearR && withinY, nearB && withinX)
        } else if r.contains(p) {
            dragEdges = (true, true, true, true)
        } else {
            dragEdges = nil
        }
        dragStart = p
        rectStart = r
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, let e = dragEdges else { return }
        let p = t.location(in: self)
        let dx = p.x - dragStart.x, dy = p.y - dragStart.y
        var r = rectStart
        if e.0 && e.1 && e.2 && e.3 {
            r.origin.x = min(max(r.minX + dx, limit.minX), limit.maxX - r.width)
            r.origin.y = min(max(r.minY + dy, limit.minY), limit.maxY - r.height)
        } else {
            var minX = rectStart.minX, minY = rectStart.minY, maxX = rectStart.maxX, maxY = rectStart.maxY
            if e.0 { minX = min(max(minX + dx, limit.minX), maxX - minimumSide) }
            if e.2 { maxX = max(min(maxX + dx, limit.maxX), minX + minimumSide) }
            if e.1 { minY = min(max(minY + dy, limit.minY), maxY - minimumSide) }
            if e.3 { maxY = max(min(maxY + dy, limit.maxY), minY + minimumSide) }
            r = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
        cropRect = r
        layoutBox()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { dragEdges = nil }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { dragEdges = nil }
}
