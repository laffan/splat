// CanvasViewController.swift
//
// Full-screen canvas with a two-row control panel on top:
//   Canvas ▾ (tabs: background, scale) | options of the current tool (size,
//     load, water, brush presence, density, colour)  ·  undo, dry, clear (centre)  ·  export (right)
//   functions: replay resize, replay crop | documents | redraw progress
// and a brush palette on the left edge, centred: one icon per tool.
// Two fingers zoom and pan the view; a two-finger tap undoes.

import MetalKit
import UIKit
#if os(iOS)
import os
#endif

final class CanvasViewController: UIViewController {

    private struct ToolPrefs {
        var radius: Float
        var load: Float
        var water: Float = 0
        var presence: Float = 0.5
        var paintDensity: Float = 0.5
        var color: UIColor
        var sizeRange: ClosedRange<Float>
    }

    private var renderer: Renderer?
    private var canvasView: CanvasView?

    private static let toolNames: [ToolKind: String] = [.ink: "Ink brush", .pencil: "Pencil 4B", .oil: "Oil",
                                                        .sponge: "Sponge"]
    private static let toolCaptions: [ToolKind: String] = [.ink: "Ink", .pencil: "Pencil", .oil: "Oil",
                                                           .sponge: "Sponge"]
    private static let toolSymbols: [ToolKind: String] = [
        .ink: "paintbrush.pointed.fill", .pencil: "pencil", .oil: "paintbrush.fill", .sponge: "humidity.fill",
    ]
    /// The brush palette's buttons, one per tool.
    private var paletteButtons: [ToolKind: UIButton] = [:]
    private var canvasButton = UIButton()
    private var canvasSettings: CanvasSettingsViewController?
    private let surfaceControl = UISegmentedControl(items: ["Flat", "Graph", "Watercolor", "Dot"])
    private let toneControl = UISegmentedControl(items: ["Light", "Dark"])
    private let sizeSlider = UISlider()
    private let sizeValue = UILabel()
    private let loadTitle = UILabel()
    private let loadSlider = UISlider()
    private let waterTitle = UILabel()
    private let waterSlider = UISlider()
    private let waterValue = UILabel()
    private let presenceTitle = UILabel()
    private let presenceSlider = UISlider()
    private let densityTitle = UILabel()
    private let densitySlider = UISlider()
    private let colorWell = UIColorWell()
    private var exportButton = UIButton()
    private let errorLabel = UILabel()

    // Canvas resolution and documents.
    private static let scales: [Float] = [1, 1.5, 2, 2.5, 3, 4]
    private let scaleControl = UISegmentedControl(items: ["1×", "1.5×", "2×", "2.5×", "3×", "4×"])
    private let canvasLabel = UILabel()
    private let progressLabel = UILabel()
    private var editButtons: [UIButton] = []
    private var undoButton: UIButton?
    private var replayResizeButton = UIButton()
    private var replayCropButton = UIButton()
    private var docsButton = UIButton()
    /// Second panel row: functions that act on the whole document. Add new
    /// ones with `addFunction(_:)`.
    private let functionsRow = UIStackView(arrangedSubviews: [])
    private var documents: [StrokeDocument] = []
    private var replayCropOverlay: ReplayCropOverlayView?

    private var currentTool: ToolKind = .ink
    private var currentSurface: SurfaceKind = .flat

    private var prefs: [ToolKind: ToolPrefs] = [
        // Ink starts at 70% load, 50% water and a 30 px brush.
        .ink: ToolPrefs(radius: 15, load: 0.7, water: 0.5, color: CanvasViewController.srgb(12, 12, 14),
                        sizeRange: 2...160),
        // Graphite by default; any colour gives a coloured pencil.
        .pencil: ToolPrefs(radius: 3.5, load: 1.0, color: CanvasViewController.srgb(13, 14, 17), sizeRange: 1...24),
        .oil: ToolPrefs(radius: 40, load: 1.0, color: CanvasViewController.srgb(28, 52, 170), sizeRange: 8...400),
        // Load is how fast the sponge drinks (Absorb); it has no colour.
        .sponge: ToolPrefs(radius: 20, load: 0.8, color: CanvasViewController.srgb(255, 255, 255), sizeRange: 4...200),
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
        documents = [r.document]
        r.onRedrawProgress = { [weak self] p in self?.redrawProgress(p) }

        // Fingers navigate (the Pencil draws).
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.minimumNumberOfTouches = 2
        // Two-finger tap: undo, as soon as the fingers lift. It requires pinch
        // and pan to fail, so zooming or panning never undoes; both fail the
        // moment still fingers lift, so the tap does not wait.
        let undoTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped))
        undoTap.numberOfTouchesRequired = 2
        undoTap.require(toFail: pinch)
        undoTap.require(toFail: pan)
        for g in [pinch, pan, undoTap] as [UIGestureRecognizer] {
            g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            cv.addGestureRecognizer(g)
        }

        buildPanel()
        selectTool(.ink)
        if let e = r.setupError { showError(e) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateCanvasControls()
    }

    // MARK: - Panel

    private func buildPanel() {
        let panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.layer.cornerRadius = 14
        panel.clipsToBounds = true
        view.addSubview(panel)

        // Canvas settings: a dropdown (popover) with a tab per kind of setting.
        surfaceControl.selectedSegmentIndex = 0
        surfaceControl.addTarget(self, action: #selector(surfaceChanged), for: .valueChanged)
        // Light or dark stock, for any texture.
        toneControl.selectedSegmentIndex = 0
        toneControl.addTarget(self, action: #selector(surfaceChanged), for: .valueChanged)
        toneControl.setContentHuggingPriority(.required, for: .horizontal)
        let backgroundPage = UIStackView(arrangedSubviews: [surfaceControl, toneControl])
        backgroundPage.axis = .horizontal
        backgroundPage.spacing = 12
        // New canvas at a multiple of the screen's resolution.
        scaleControl.selectedSegmentIndex = 0
        scaleControl.addTarget(self, action: #selector(scaleChanged), for: .valueChanged)
        canvasLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let scalePage = UIStackView(arrangedSubviews: [scaleControl, canvasLabel])
        scalePage.axis = .vertical
        scalePage.spacing = 8
        canvasSettings = CanvasSettingsViewController(tabs: [("Background", backgroundPage), ("Scale", scalePage)])
        canvasButton = makeDropdown("Canvas")
        canvasButton.addTarget(self, action: #selector(canvasTapped), for: .touchUpInside)

        // The current tool's options; the tool itself is picked in the
        // brush palette on the left edge.
        let sizeTitle = UILabel()
        sizeTitle.text = "Size"
        sizeSlider.minimumValue = 0
        sizeSlider.maximumValue = 1
        sizeSlider.addTarget(self, action: #selector(sizeChanged), for: .valueChanged)
        preferWidth(sizeSlider, 150, minimum: 80)
        sizeValue.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        sizeValue.widthAnchor.constraint(equalToConstant: 56).isActive = true

        loadSlider.minimumValue = 0
        loadSlider.maximumValue = 1
        loadSlider.addTarget(self, action: #selector(loadChanged), for: .valueChanged)
        preferWidth(loadSlider, 100, minimum: 56)

        // Ink dilution: 0 = straight ink, 1 = a very thin wash.
        waterTitle.text = "Water"
        waterSlider.minimumValue = 0
        waterSlider.maximumValue = 1
        waterSlider.addTarget(self, action: #selector(waterChanged), for: .valueChanged)
        preferWidth(waterSlider, 100, minimum: 56)
        waterValue.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        waterValue.widthAnchor.constraint(equalToConstant: 44).isActive = true

        // Ink: how strongly the hairs mark the stroke.
        presenceTitle.text = "Brush Presence"
        presenceSlider.minimumValue = 0
        presenceSlider.maximumValue = 1
        presenceSlider.addTarget(self, action: #selector(presenceChanged), for: .valueChanged)
        preferWidth(presenceSlider, 90, minimum: 56)

        // Oil: how much of its brushed shape the paint keeps (relief).
        densityTitle.text = "Density"
        densitySlider.minimumValue = 0
        densitySlider.maximumValue = 1
        densitySlider.addTarget(self, action: #selector(densityChanged), for: .valueChanged)
        preferWidth(densitySlider, 90, minimum: 56)

        // The system colour picker (grid, spectrum and RGB sliders).
        colorWell.supportsAlpha = false
        colorWell.title = "Colour"
        colorWell.addTarget(self, action: #selector(colorChanged), for: .valueChanged)

        let toolOptions = UIStackView(arrangedSubviews: [sizeTitle, sizeSlider, sizeValue, loadTitle, loadSlider,
                                                         waterTitle, waterSlider, waterValue,
                                                         presenceTitle, presenceSlider,
                                                         densityTitle, densitySlider, colorWell])
        toolOptions.axis = .horizontal
        toolOptions.spacing = 8
        toolOptions.alignment = .center
        toolOptions.setCustomSpacing(16, after: sizeValue)
        toolOptions.setCustomSpacing(16, after: loadSlider)
        toolOptions.setCustomSpacing(16, after: waterValue)
        toolOptions.setCustomSpacing(16, after: presenceSlider)
        toolOptions.setCustomSpacing(16, after: densitySlider)

        let leftGroup = UIStackView(arrangedSubviews: [canvasButton, toolOptions])
        leftGroup.axis = .horizontal
        leftGroup.spacing = 16
        leftGroup.alignment = .center

        let undo = makeButton("Undo", #selector(undoTapped))
        let dry = makeButton("Dry", #selector(dryTapped))
        let clear = makeButton("Clear", #selector(clearTapped))
        let centerGroup = UIStackView(arrangedSubviews: [undo, dry, clear])
        centerGroup.axis = .horizontal
        centerGroup.spacing = 8
        centerGroup.alignment = .center

        exportButton = makeButton("Export", #selector(exportTapped))

        // Top row: left group, centre group (centred on the panel while the
        // tool options leave room, otherwise just after them), export right.
        let topRow = UIView(frame: .zero)
        var rowConstraints: [NSLayoutConstraint] = []
        for v in [leftGroup, centerGroup, exportButton] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            topRow.addSubview(v)
            rowConstraints += [
                v.centerYAnchor.constraint(equalTo: topRow.centerYAnchor),
                v.topAnchor.constraint(greaterThanOrEqualTo: topRow.topAnchor),
                v.bottomAnchor.constraint(lessThanOrEqualTo: topRow.bottomAnchor),
            ]
        }
        let centred = centerGroup.centerXAnchor.constraint(equalTo: topRow.centerXAnchor)
        centred.priority = .defaultLow
        let snug = topRow.heightAnchor.constraint(equalToConstant: 0)
        snug.priority = UILayoutPriority(1)
        rowConstraints += [
            leftGroup.leadingAnchor.constraint(equalTo: topRow.leadingAnchor),
            centerGroup.leadingAnchor.constraint(greaterThanOrEqualTo: leftGroup.trailingAnchor, constant: 24),
            exportButton.leadingAnchor.constraint(greaterThanOrEqualTo: centerGroup.trailingAnchor, constant: 24),
            exportButton.trailingAnchor.constraint(equalTo: topRow.trailingAnchor),
            centred, snug,
        ]
        NSLayoutConstraint.activate(rowConstraints)

        // Functions row: replay (redraw the recorded strokes) and documents.
        replayResizeButton = makeButton("Replay Resize", #selector(replayResizeTapped))
        replayCropButton = makeButton("Replay Crop", #selector(replayCropTapped))
        docsButton = makeDropdown("Documents")
        docsButton.showsMenuAsPrimaryAction = true
        progressLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        functionsRow.axis = .horizontal
        functionsRow.spacing = 10
        functionsRow.alignment = .center
        for v in [docsButton, progressLabel, UIView(frame: .zero)] as [UIView] { functionsRow.addArrangedSubview(v) }
        functionsRow.setCustomSpacing(24, after: docsButton)
        addFunction(replayResizeButton)
        addFunction(replayCropButton)
        undoButton = undo
        editButtons = [undo, dry, clear, replayResizeButton, replayCropButton, docsButton, exportButton]

        let stack = UIStackView(arrangedSubviews: [topRow, functionsRow])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(stack)

        let g = panelLayoutGuide()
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

        buildToolPalette()
    }

    /// Brush palette: a column of tool icons attached to the left edge of
    /// the screen, centred vertically. The current tool is filled.
    private func buildToolPalette() {
        let palette = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
        palette.translatesAutoresizingMaskIntoConstraints = false
        palette.layer.cornerRadius = 14
        palette.layer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        palette.clipsToBounds = true
        view.addSubview(palette)

        let column = UIStackView()
        column.axis = .vertical
        column.spacing = 6
        column.translatesAutoresizingMaskIntoConstraints = false
        for kind in ToolKind.allCases {
            var config = UIButton.Configuration.plain()
            config.image = UIImage(systemName: Self.toolSymbols[kind] ?? "circle")
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
            config.title = Self.toolCaptions[kind]
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
                var a = a
                a.font = UIFont.preferredFont(forTextStyle: .caption2)
                return a
            }
            config.imagePlacement = .top
            config.imagePadding = 4
            config.cornerStyle = .medium
            config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 2, bottom: 6, trailing: 2)
            let b = UIButton(configuration: config)
            b.accessibilityLabel = Self.toolNames[kind]
            b.addAction(UIAction { [weak self] _ in self?.selectTool(kind) }, for: .touchUpInside)
            b.widthAnchor.constraint(equalToConstant: 60).isActive = true
            b.heightAnchor.constraint(equalToConstant: 60).isActive = true
            column.addArrangedSubview(b)
            paletteButtons[kind] = b
        }
        palette.contentView.addSubview(column)

        NSLayoutConstraint.activate([
            palette.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            palette.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            column.topAnchor.constraint(equalTo: palette.contentView.topAnchor, constant: 8),
            column.bottomAnchor.constraint(equalTo: palette.contentView.bottomAnchor, constant: -8),
            column.leadingAnchor.constraint(equalTo: palette.contentView.leadingAnchor, constant: 6),
            column.trailingAnchor.constraint(equalTo: palette.contentView.trailingAnchor, constant: -6),
        ])
    }

    /// Preferred width that may shrink (to `minimum`) when the panel is
    /// narrow, and below it rather than break the layout when it must.
    /// The area the panel may use. On iPadOS 26 a resizable window puts its
    /// close, minimise and full-screen buttons in the top-left corner, over
    /// the app. The corner-adapted safe area is inset sideways around them,
    /// so the panel starts to their right instead of under them. Builds made
    /// with an older SDK run in compatibility mode, where the system keeps
    /// those buttons in a bar above the app and the plain safe area is enough.
    private func panelLayoutGuide() -> UILayoutGuide {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal))
        }
        #endif
        return view.safeAreaLayoutGuide
    }

    private func preferWidth(_ v: UIView, _ width: CGFloat, minimum: CGFloat) {
        let c = v.widthAnchor.constraint(equalToConstant: width)
        c.priority = .defaultHigh
        c.isActive = true
        let m = v.widthAnchor.constraint(greaterThanOrEqualToConstant: minimum)
        m.priority = UILayoutPriority(999)
        m.isActive = true
    }

    private func makeButton(_ title: String, _ action: Selector?) -> UIButton {
        var config = UIButton.Configuration.gray()
        config.title = title
        let b = UIButton(configuration: config)
        if let action = action { b.addTarget(self, action: action, for: .touchUpInside) }
        return b
    }

    /// A button that opens a menu or popover, marked with a chevron.
    private func makeDropdown(_ title: String) -> UIButton {
        var config = UIButton.Configuration.gray()
        config.title = title
        config.image = UIImage(systemName: "chevron.down")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(scale: .small)
        config.imagePlacement = .trailing
        config.imagePadding = 6
        return UIButton(configuration: config)
    }

    /// Adds a button to the functions row, after the existing functions.
    private func addFunction(_ button: UIButton) {
        let index = functionsRow.arrangedSubviews.firstIndex(where: { $0 === docsButton }) ?? functionsRow.arrangedSubviews.count
        functionsRow.insertArrangedSubview(button, at: index)
        if index > 0 { functionsRow.setCustomSpacing(10, after: functionsRow.arrangedSubviews[index - 1]) }
        functionsRow.setCustomSpacing(24, after: button)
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
        updateToolPalette()
        guard let p = prefs[kind] else { return }
        sizeSlider.value = sliderValue(forRadius: p.radius, range: p.sizeRange)
        loadSlider.value = p.load
        waterSlider.value = p.water
        presenceSlider.value = p.presence
        densitySlider.value = p.paintDensity
        colorWell.selectedColor = p.color
        loadTitle.text = kind == .oil ? "Paint" : kind == .sponge ? "Absorb" : "Load"
        loadTitle.isHidden = kind == .pencil
        loadSlider.isHidden = kind == .pencil
        let usesWater = kind == .ink
        waterTitle.isHidden = !usesWater
        waterSlider.isHidden = !usesWater
        waterValue.isHidden = !usesWater
        presenceTitle.isHidden = !usesWater
        presenceSlider.isHidden = !usesWater
        densityTitle.isHidden = kind != .oil
        densitySlider.isHidden = kind != .oil
        colorWell.isHidden = kind == .sponge
        pushTool()
    }

    private func pushTool() {
        guard let p = prefs[currentTool] else { return }
        sizeValue.text = String(format: "%.0f px", p.radius * 2)
        waterValue.text = String(format: "%.0f%%", p.water * 100)
        renderer?.tool = ToolState(kind: currentTool, radius: p.radius, load: p.load, water: p.water,
                                   presence: p.presence, paintDensity: p.paintDensity,
                                   color: Self.linear(p.color))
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

    /// The brush palette fills the current tool's button.
    private func updateToolPalette() {
        for (kind, b) in paletteButtons {
            let on = kind == currentTool
            var config = b.configuration
            config?.background.backgroundColor = on ? UIColor.tintColor : UIColor.clear
            config?.baseForegroundColor = on ? UIColor.white : UIColor.label
            b.configuration = config
            b.accessibilityTraits = on ? [.button, .selected] : .button
        }
    }

    @objc private func canvasTapped() {
        guard let settings = canvasSettings, presentedViewController == nil else { return }
        if let pop = settings.popoverPresentationController {
            pop.sourceView = canvasButton
            pop.sourceRect = canvasButton.bounds
            pop.permittedArrowDirections = .up
        }
        present(settings, animated: true)
    }

    // The paper changes under the existing marks.
    @objc private func surfaceChanged() {
        guard let texture = SurfaceKind.Texture(rawValue: surfaceControl.selectedSegmentIndex) else { return }
        let next = SurfaceKind(texture, dark: toneControl.selectedSegmentIndex == 1)
        guard next != currentSurface else { return }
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

    @objc private func densityChanged() {
        guard var p = prefs[currentTool] else { return }
        p.paintDensity = densitySlider.value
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

    // MARK: - Canvas resolution, redraw, documents

    /// Memory the app may still allocate (iPadOS reports it per process).
    private var availableMemory: Int {
        #if os(iOS)
        return Int(os_proc_available_memory())
        #else
        return Int.max
        #endif
    }

    /// Whether a canvas of this size fits the GPU and the app's memory.
    /// Allows a quarter extra for undo snapshots and export.
    private func canvasFits(width: Int, height: Int) -> Bool {
        guard let r = renderer, width <= r.maxTextureSide, height <= r.maxTextureSide else { return false }
        let need = Renderer.canvasBytes(width: width, height: height) * 5 / 4
        return need <= availableMemory + r.canvasBytes
    }

    private func updateCanvasControls() {
        guard let r = renderer else { return }
        let doc = r.document
        let size = doc.canvasSize
        canvasLabel.text = "Now \(size.width) × \(size.height) px. A scale starts a new, blank canvas."
        let base = r.baseSize.x > 0 ? r.baseSize : doc.size
        for (i, s) in Self.scales.enumerated() {
            let c = StrokeDocument.canvasSize(size: base, scale: s)
            scaleControl.setEnabled(canvasFits(width: c.width, height: c.height), forSegmentAt: i)
        }
        if let i = Self.scales.firstIndex(where: { abs($0 - doc.scale) < 0.001 }), doc.size == base {
            scaleControl.selectedSegmentIndex = i
        } else {
            scaleControl.selectedSegmentIndex = UISegmentedControl.noSegment
        }
        // Documents menu: switching redraws the chosen one from its strokes.
        let actions = documents.enumerated().map { i, d -> UIAction in
            let c = d.canvasSize
            return UIAction(title: "\(d.name) — \(c.width) × \(c.height)", state: d === doc ? .on : .off) { [weak self] _ in
                guard let self = self, let r = self.renderer, d !== r.document else { return }
                r.load(d)
                self.afterLoad()
            }
        }
        docsButton.menu = UIMenu(title: "Documents", children: actions)
    }

    private func afterLoad() {
        currentSurface = renderer.flatMap { SurfaceKind(rawValue: $0.document.surface) } ?? .flat
        surfaceControl.selectedSegmentIndex = currentSurface.texture.rawValue
        toneControl.selectedSegmentIndex = currentSurface.dark ? 1 : 0
        updateCanvasControls()
    }

    private func redrawProgress(_ p: Double?) {
        let busy = p != nil
        for b in editButtons { b.isEnabled = !busy }
        scaleControl.isEnabled = !busy
        surfaceControl.isEnabled = !busy
        toneControl.isEnabled = !busy
        progressLabel.text = p.map { String(format: "Redrawing %.0f%%", $0 * 100) }
        if !busy { updateCanvasControls() }
    }

    private func replaceCurrentDocument(with doc: StrokeDocument) {
        if let r = renderer, let i = documents.firstIndex(where: { $0 === r.document }) {
            documents[i] = doc
        } else {
            documents.append(doc)
        }
    }

    // A new, empty canvas at the chosen multiple of the screen resolution.
    @objc private func scaleChanged() {
        guard let r = renderer, scaleControl.selectedSegmentIndex >= 0 else { return }
        let scale = Self.scales[scaleControl.selectedSegmentIndex]
        let start = {
            let name = r.document.name
            let doc = r.newDocument(scale: scale, name: name)
            self.replaceCurrentDocument(with: doc)
            self.afterLoad()
        }
        if r.document.isEmpty { start(); return }
        let c = StrokeDocument.canvasSize(size: r.baseSize, scale: scale)
        let alert = UIAlertController(title: "New \(c.width) × \(c.height) canvas?",
                                      message: "Changing the canvas scale clears the drawing. Replay Resize redraws it instead.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in self?.updateCanvasControls() })
        alert.addAction(UIAlertAction(title: "Clear and resize", style: .destructive) { _ in start() })
        // The scale control lives in the canvas settings popover; close it first.
        if presentedViewController != nil {
            dismiss(animated: true) { [weak self] in self?.present(alert, animated: true) }
        } else {
            present(alert, animated: true)
        }
    }

    // Redraw every stroke at a new canvas size (aspect ratio kept).
    @objc private func replayResizeTapped() {
        guard let r = renderer else { return }
        let doc = r.document
        let size = doc.canvasSize
        let alert = UIAlertController(title: "Replay Resize",
                                      message: "Every stroke is redrawn at the new size, with brushes, paper and ink scaled to match. The aspect ratio is kept.",
                                      preferredStyle: .alert)
        alert.addTextField { f in f.text = "\(size.width)"; f.placeholder = "Width"; f.keyboardType = .numberPad }
        alert.addTextField { f in f.text = "\(size.height)"; f.placeholder = "Height"; f.keyboardType = .numberPad }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Redraw", style: .default) { [weak self, weak alert] _ in
            guard let self = self, let fields = alert?.textFields, fields.count == 2,
                  let w = Int(fields[0].text ?? ""), let h = Int(fields[1].text ?? ""), w > 0, h > 0 else { return }
            let scale = doc.scaleToFit(width: w, height: h)
            let c = StrokeDocument.canvasSize(size: doc.size, scale: scale)
            guard self.canvasFits(width: c.width, height: c.height) else {
                self.showMessage("Too large", "A \(c.width) × \(c.height) canvas does not fit this iPad's memory or GPU limits.")
                return
            }
            doc.setScale(scale)
            r.load(doc)
            self.afterLoad()
        })
        present(alert, animated: true)
    }

    @objc private func replayCropTapped() {
        guard let r = renderer, let cv = canvasView, replayCropOverlay == nil else { return }
        let scale = cv.contentScaleFactor
        let size = SIMD2<Float>(Float(r.document.canvasSize.width), Float(r.document.canvasSize.height))
        let topLeft = r.viewPoint(fromCanvasPoint: SIMD2<Float>(0, 0), scale: scale)
        let bottomRight = r.viewPoint(fromCanvasPoint: size, scale: scale)
        let canvasRect = CGRect(x: topLeft.x, y: topLeft.y, width: bottomRight.x - topLeft.x,
                                height: bottomRight.y - topLeft.y).intersection(cv.bounds)
        let overlay = ReplayCropOverlayView(frame: cv.bounds, limit: canvasRect)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.onCancel = { [weak self] in self?.endReplayCrop() }
        overlay.onCrop = { [weak self] rect, only in self?.finishReplayCrop(rect, asNew: false, onlyInside: only) }
        overlay.onNew = { [weak self] rect, only in self?.finishReplayCrop(rect, asNew: true, onlyInside: only) }
        cv.addSubview(overlay)
        replayCropOverlay = overlay
        for b in editButtons { b.isEnabled = false }
    }

    private func endReplayCrop() {
        replayCropOverlay?.removeFromSuperview()
        replayCropOverlay = nil
        for b in editButtons { b.isEnabled = true }
    }

    /// Replay Crop: the region becomes the document, its long edge drawn at the
    /// current canvas's long edge; the strokes are magnified, the paper is
    /// not. New: the same, as another document. `onlyInside` redraws only
    /// the parts of strokes near the region.
    private func finishReplayCrop(_ rect: CGRect, asNew: Bool, onlyInside: Bool) {
        guard let r = renderer, let cv = canvasView else { return }
        endReplayCrop()
        let scale = cv.contentScaleFactor
        let doc = r.document
        let a = r.canvasPoint(fromViewPoint: CGPoint(x: rect.minX, y: rect.minY), scale: scale) / doc.scale
        let b = r.canvasPoint(fromViewPoint: CGPoint(x: rect.maxX, y: rect.maxY), scale: scale) / doc.scale
        let lo = SIMD2<Float>(max(min(a.x, b.x), 0), max(min(a.y, b.y), 0))
        let hi = SIMD2<Float>(min(max(a.x, b.x), doc.size.x), min(max(a.y, b.y), doc.size.y))
        guard hi.x - lo.x >= 4, hi.y - lo.y >= 4 else { return }
        let size = doc.canvasSize
        let name = asNew ? "Document \(documents.count + 1)" : doc.name
        let cropped = doc.cropped(origin: lo, size: hi - lo, longEdge: max(size.width, size.height), name: name,
                                  onlyInside: onlyInside)
        let c = cropped.canvasSize
        guard canvasFits(width: c.width, height: c.height) else {
            showMessage("Too large", "A \(c.width) × \(c.height) canvas does not fit this iPad's memory or GPU limits.")
            return
        }
        cropped.elapsed = doc.elapsed
        if asNew { documents.append(cropped) } else { replaceCurrentDocument(with: cropped) }
        r.load(cropped)
        afterLoad()
    }

    private func showMessage(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    // MARK: - View navigation

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard let cv = canvasView else { return }
        renderer?.zoom(by: Float(g.scale), around: g.location(in: cv), scale: cv.contentScaleFactor)
        g.scale = 1
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        guard let cv = canvasView else { return }
        renderer?.pan(by: g.translation(in: cv), scale: cv.contentScaleFactor)
        g.setTranslation(.zero, in: cv)
    }

    @objc private func undoTapped() { renderer?.undo() }

    @objc private func twoFingerTapped() {
        // Fingers resting on the glass while the Pencil draws are not an undo.
        // Nor is a tap while the Undo button is off (a redraw or a crop).
        guard canvasView?.isDrawing != true, undoButton?.isEnabled != false else { return }
        undoTapped()
    }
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

/// Canvas settings, shown as a popover under the Canvas button: a tab per
/// kind of setting (background, scale), each with its own page of controls.
/// The controls belong to the canvas view controller; this only lays them
/// out. Add a tab by passing another (title, page).
private final class CanvasSettingsViewController: UIViewController {

    private let tabControl: UISegmentedControl
    private let pages: [UIView]

    init(tabs: [(String, UIView)]) {
        tabControl = UISegmentedControl(items: tabs.map { $0.0 })
        pages = tabs.map { $0.1 }
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .popover
        preferredContentSize = CGSize(width: 540, height: 132)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        tabControl.selectedSegmentIndex = 0
        tabControl.addTarget(self, action: #selector(tabChanged), for: .valueChanged)
        let stack = UIStackView(arrangedSubviews: [tabControl as UIView] + pages)
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: g.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -16),
        ])
        showSelectedTab()
    }

    @objc private func tabChanged() { showSelectedTab() }

    private func showSelectedTab() {
        for (i, page) in pages.enumerated() { page.isHidden = i != tabControl.selectedSegmentIndex }
    }
}
