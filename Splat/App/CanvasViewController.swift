// CanvasViewController.swift
//
// Full-screen canvas with a two-row control panel on top:
//   tool | surface | undo, dry, clear, export
//   size | load | water, presence (ink) | colour well + quick swatches

import MetalKit
import UIKit

final class CanvasViewController: UIViewController {

    private struct ToolPrefs {
        var radius: Float
        var load: Float
        var water: Float = 0
        var presence: Float = 0.5
        var color: UIColor
        var sizeRange: ClosedRange<Float>
    }

    private var renderer: Renderer?
    private var canvasView: CanvasView?

    private let toolControl = UISegmentedControl(items: ["Ink brush", "Pencil 4B", "Oil"])
    private let surfaceControl = UISegmentedControl(items: ["Flat white", "Graph paper", "Watercolor"])
    private let sizeSlider = UISlider()
    private let sizeValue = UILabel()
    private let loadTitle = UILabel()
    private let loadSlider = UISlider()
    private let waterTitle = UILabel()
    private let waterSlider = UISlider()
    private let waterValue = UILabel()
    private let presenceTitle = UILabel()
    private let presenceSlider = UISlider()
    private let colorWell = UIColorWell()
    private var swatchButtons: [UIButton] = []
    private var exportButton = UIButton()
    private let errorLabel = UILabel()

    private var currentTool: ToolKind = .ink
    private var currentSurface: SurfaceKind = .flat

    private var prefs: [ToolKind: ToolPrefs] = [
        .ink: ToolPrefs(radius: 14, load: 1.0, color: CanvasViewController.srgb(12, 12, 14), sizeRange: 2...160),
        // Graphite by default; any colour gives a coloured pencil.
        .pencil: ToolPrefs(radius: 3.5, load: 1.0, color: CanvasViewController.srgb(13, 14, 17), sizeRange: 1...24),
        .oil: ToolPrefs(radius: 40, load: 1.0, color: CanvasViewController.srgb(28, 52, 170), sizeRange: 8...400),
    ]

    /// Quick test colours (sRGB): ivory black, sepia, ultramarine,
    /// cadmium yellow, cadmium red, phthalo green, titanium white.
    private static let swatches: [(Int, Int, Int)] = [
        (12, 12, 14), (92, 52, 22), (28, 52, 170), (250, 205, 20),
        (205, 30, 30), (10, 110, 80), (250, 250, 248),
    ]

    private static func srgb(_ r: Int, _ g: Int, _ b: Int) -> UIColor {
        UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.17, alpha: 1)

        guard let device = MTLCreateSystemDefaultDevice(), let r = Renderer(device: device) else {
            showError("Metal is not available on this device.")
            return
        }
        renderer = r
        let cv = CanvasView(frame: view.bounds, device: device)
        cv.renderer = r
        cv.delegate = r
        cv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(cv)
        canvasView = cv

        buildPanel()
        selectTool(.ink)
        if let e = r.setupError { showError(e) }
    }

    // MARK: - Panel

    private func buildPanel() {
        let panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.layer.cornerRadius = 14
        panel.clipsToBounds = true
        view.addSubview(panel)

        toolControl.selectedSegmentIndex = 0
        toolControl.addTarget(self, action: #selector(toolChanged), for: .valueChanged)
        surfaceControl.selectedSegmentIndex = 0
        surfaceControl.addTarget(self, action: #selector(surfaceChanged), for: .valueChanged)

        let undo = makeButton("Undo", #selector(undoTapped))
        let dry = makeButton("Dry", #selector(dryTapped))
        let clear = makeButton("Clear", #selector(clearTapped))
        exportButton = makeButton("Export", #selector(exportTapped))

        let row1 = UIStackView(arrangedSubviews: [toolControl, surfaceControl, UIView(), undo, dry, clear, exportButton])
        row1.axis = .horizontal
        row1.spacing = 12
        row1.alignment = .center

        let sizeTitle = UILabel()
        sizeTitle.text = "Size"
        sizeSlider.minimumValue = 0
        sizeSlider.maximumValue = 1
        sizeSlider.addTarget(self, action: #selector(sizeChanged), for: .valueChanged)
        preferWidth(sizeSlider, 200, minimum: 110)
        sizeValue.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        sizeValue.widthAnchor.constraint(equalToConstant: 64).isActive = true

        loadSlider.minimumValue = 0
        loadSlider.maximumValue = 1
        loadSlider.addTarget(self, action: #selector(loadChanged), for: .valueChanged)
        preferWidth(loadSlider, 140, minimum: 80)

        // Ink dilution: 0 = straight ink, 1 = a very thin wash.
        waterTitle.text = "Water"
        waterSlider.minimumValue = 0
        waterSlider.maximumValue = 1
        waterSlider.addTarget(self, action: #selector(waterChanged), for: .valueChanged)
        preferWidth(waterSlider, 140, minimum: 80)
        waterValue.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        waterValue.widthAnchor.constraint(equalToConstant: 44).isActive = true

        // Ink: how strongly the hairs mark the stroke.
        presenceTitle.text = "Presence"
        presenceSlider.minimumValue = 0
        presenceSlider.maximumValue = 1
        presenceSlider.addTarget(self, action: #selector(presenceChanged), for: .valueChanged)
        preferWidth(presenceSlider, 120, minimum: 70)

        colorWell.supportsAlpha = false
        colorWell.title = "Colour"
        colorWell.addTarget(self, action: #selector(colorChanged), for: .valueChanged)

        var swatchViews: [UIView] = []
        for (i, c) in Self.swatches.enumerated() {
            let b = UIButton(type: .custom)
            b.backgroundColor = Self.srgb(c.0, c.1, c.2)
            b.layer.cornerRadius = 13
            b.layer.borderWidth = 1
            b.layer.borderColor = UIColor(white: 0.5, alpha: 0.6).cgColor
            b.tag = i
            b.widthAnchor.constraint(equalToConstant: 26).isActive = true
            b.heightAnchor.constraint(equalToConstant: 26).isActive = true
            b.addTarget(self, action: #selector(swatchTapped(_:)), for: .touchUpInside)
            swatchButtons.append(b)
            swatchViews.append(b)
        }

        let row2 = UIStackView(arrangedSubviews: [sizeTitle, sizeSlider, sizeValue, loadTitle, loadSlider,
                                                  waterTitle, waterSlider, waterValue,
                                                  presenceTitle, presenceSlider,
                                                  colorWell] + swatchViews + [UIView()])
        row2.axis = .horizontal
        row2.spacing = 10
        row2.alignment = .center
        row2.setCustomSpacing(20, after: sizeValue)
        row2.setCustomSpacing(20, after: loadSlider)
        row2.setCustomSpacing(20, after: waterValue)
        row2.setCustomSpacing(20, after: presenceSlider)

        let stack = UIStackView(arrangedSubviews: [row1, row2])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(stack)

        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: g.topAnchor, constant: 8),
            panel.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12),
            panel.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor, constant: -14),
        ])

        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.textColor = .systemRed
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        view.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
        ])
    }

    /// Preferred width that may shrink (to `minimum`) when the panel is narrow.
    private func preferWidth(_ v: UIView, _ width: CGFloat, minimum: CGFloat) {
        let c = v.widthAnchor.constraint(equalToConstant: width)
        c.priority = .defaultHigh
        c.isActive = true
        v.widthAnchor.constraint(greaterThanOrEqualToConstant: minimum).isActive = true
    }

    private func makeButton(_ title: String, _ action: Selector) -> UIButton {
        var config = UIButton.Configuration.gray()
        config.title = title
        let b = UIButton(configuration: config)
        b.addTarget(self, action: action, for: .touchUpInside)
        return b
    }

    private func showError(_ message: String) {
        if errorLabel.superview == nil {
            errorLabel.frame = view.bounds.insetBy(dx: 40, dy: 40)
            errorLabel.textColor = .systemRed
            errorLabel.numberOfLines = 0
            view.addSubview(errorLabel)
        }
        errorLabel.text = message
        errorLabel.isHidden = false
    }

    // MARK: - Tool state

    private func selectTool(_ kind: ToolKind) {
        currentTool = kind
        toolControl.selectedSegmentIndex = kind.rawValue
        guard let p = prefs[kind] else { return }
        sizeSlider.value = sliderValue(forRadius: p.radius, range: p.sizeRange)
        loadSlider.value = p.load
        waterSlider.value = p.water
        presenceSlider.value = p.presence
        colorWell.selectedColor = p.color
        loadTitle.text = kind == .oil ? "Paint" : "Load"
        loadTitle.isHidden = kind == .pencil
        loadSlider.isHidden = kind == .pencil
        let usesWater = kind == .ink
        waterTitle.isHidden = !usesWater
        waterSlider.isHidden = !usesWater
        waterValue.isHidden = !usesWater
        presenceTitle.isHidden = !usesWater
        presenceSlider.isHidden = !usesWater
        pushTool()
    }

    private func pushTool() {
        guard let p = prefs[currentTool] else { return }
        sizeValue.text = String(format: "%.0f px", p.radius * 2)
        waterValue.text = String(format: "%.0f%%", p.water * 100)
        renderer?.tool = ToolState(kind: currentTool, radius: p.radius, load: p.load, water: p.water,
                                   presence: p.presence, color: Self.linear(p.color))
    }

    private func sliderValue(forRadius r: Float, range: ClosedRange<Float>) -> Float {
        let lo = range.lowerBound, hi = range.upperBound
        return Float(log(Double(r / lo)) / log(Double(hi / lo)))
    }

    private func radius(forSlider v: Float, range: ClosedRange<Float>) -> Float {
        let lo = range.lowerBound, hi = range.upperBound
        return lo * Float(pow(Double(hi / lo), Double(v)))
    }

    /// UIColor (any colour space) -> linear sRGB, clamped to the sRGB gamut.
    private static func linear(_ c: UIColor) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        func lin(_ x: CGFloat) -> Float {
            let v = Float(min(max(x, 0), 1))
            return v <= 0.04045 ? v / 12.92 : Float(pow(Double((v + 0.055) / 1.055), 2.4))
        }
        return SIMD3<Float>(lin(r), lin(g), lin(b))
    }

    // MARK: - Actions

    @objc private func toolChanged() {
        selectTool(ToolKind(rawValue: toolControl.selectedSegmentIndex) ?? .ink)
    }

    // The paper changes under the existing marks.
    @objc private func surfaceChanged() {
        guard let next = SurfaceKind(rawValue: surfaceControl.selectedSegmentIndex), next != currentSurface else { return }
        currentSurface = next
        renderer?.setSurface(next)
    }

    @objc private func sizeChanged() {
        guard var p = prefs[currentTool] else { return }
        p.radius = radius(forSlider: sizeSlider.value, range: p.sizeRange)
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func loadChanged() {
        guard var p = prefs[currentTool] else { return }
        p.load = loadSlider.value
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func presenceChanged() {
        guard var p = prefs[currentTool] else { return }
        p.presence = presenceSlider.value
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func waterChanged() {
        guard var p = prefs[currentTool] else { return }
        p.water = waterSlider.value
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func colorChanged() {
        guard var p = prefs[currentTool], let c = colorWell.selectedColor else { return }
        p.color = c
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func swatchTapped(_ sender: UIButton) {
        guard let c = sender.backgroundColor else { return }
        colorWell.selectedColor = c
        colorChanged()
    }

    @objc private func undoTapped() { renderer?.undo() }
    @objc private func dryTapped() { renderer?.dryAll() }
    @objc private func clearTapped() { renderer?.clear() }

    // MARK: - Export

    @objc private func exportTapped() {
        let sheet = UIAlertController(title: "Export", message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "JPEG with paper", style: .default) { [weak self] _ in
            self?.export(transparent: false)
        })
        sheet.addAction(UIAlertAction(title: "PNG, transparent", style: .default) { [weak self] _ in
            self?.export(transparent: true)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = exportButton
        sheet.popoverPresentationController?.sourceRect = exportButton.bounds
        present(sheet, animated: true)
    }

    private func export(transparent: Bool) {
        exportButton.isEnabled = false
        renderer?.export(transparent: transparent) { [weak self] data in
            guard let self = self else { return }
            self.exportButton.isEnabled = true
            guard let data = data else {
                self.showExportFailure()
                return
            }
            let stamp = Self.fileStamp.string(from: Date())
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("Splat \(stamp).\(transparent ? "png" : "jpg")")
            do {
                try data.write(to: url)
            } catch {
                self.showExportFailure()
                return
            }
            let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            share.popoverPresentationController?.sourceView = self.exportButton
            share.popoverPresentationController?.sourceRect = self.exportButton.bounds
            self.present(share, animated: true)
        }
    }

    private func showExportFailure() {
        let alert = UIAlertController(title: "Export failed", message: "The image could not be written.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()
}
