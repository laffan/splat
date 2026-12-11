// CanvasViewController.swift
//
// Full-screen canvas with a bar on top:
//   ‹ (the drawings) | canvas settings | ☰ (Export, Clear, Replay), the
//   open/redraw progress and a notebook's pages (or a layered scrap's
//   layers, a dropdown: see LayersPanel.swift) on the left; the mixing
//   tray in the middle; the colour on the right (a dot that opens the wheel, a strip of hue and lightness,
//   the saturation), with the saved colours under it, tucked under the
//   page's top edge
// and a sidebar on the left edge: Move, one icon per tool with the
// selected tool's settings in a tray joined under it (hold one and slide
// up or down to change it; the ink brush's include the dry time and Dry),
// and below them the saved presets (+ saves the current tool). Hold a
// preset or a saved colour to put them in order or delete them.
// Two fingers slide the page on the screen (zoomed in, they move the
// view over it), or twist to turn the page (as a notebook turned on a
// desk); a two-finger tap undoes. Zoom, under Move, shows the page at 2x.
// Drawings save themselves a moment after each change (DocumentLibrary).

import ImageIO
import MetalKit
import simd
import UIKit
import UniformTypeIdentifiers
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
        /// Sponge outline: 0 = roughly round, 1 = roughly square, 2 = torn.
        var shape: Float = 0
        /// Sponge: the pattern kept from one press to the next, or nil.
        var keptSeed: Float?
        /// Pencil: a water-soluble lead.
        var soluble = false
        /// Pencil: its grade's hardness (PencilGrade), 0 = 8B ... 1 = 6H.
        var hardness: Float = PencilGrade.defaultHardness
        var color: UIColor
    }

    private static let spongeShapes: [(name: String, symbol: String)] = [
        ("Round", "circle.fill"), ("Square", "square.fill"), ("Torn", "seal.fill"),
    ]

    private var renderer: Renderer?
    private var canvasView: CanvasView?

    private static let toolNames: [ToolKind: String] = [.ink: "Ink brush", .pencil: "Pencil", .oil: "Oil",
                                                        .sponge: "Sponge"]
    /// The tools, top to bottom in the sidebar.
    private static let toolOrder: [ToolKind] = [.pencil, .ink, .oil, .sponge]
    /// The brush palette's buttons, one per tool.
    private var paletteButtons: [ToolKind: UIButton] = [:]
    /// The other end of the current tool, picked with a double tap on the
    /// Pencil's barrel: the pencil and the ink brush erase, the oil brush
    /// carries solvent. Choosing a tool goes back to its drawing end.
    private var erasing = false
    private var lastPencilTap: TimeInterval = 0
    private static let eraseSymbols: [ToolKind: String] = [.pencil: "eraser", .ink: "eraser.fill", .oil: "drop.fill"]
    private static let eraseNames: [ToolKind: String] = [.pencil: "Pencil eraser", .ink: "Brush eraser",
                                                         .oil: "Solvent"]
    private var canvasButton = UIButton()
    private var canvasSettings: CanvasSettingsViewController?
    /// The paper's tabs in the canvas settings, and its presets.
    private let paperControls = PaperControls()
    // The selected tool's settings, shown under its icon in the sidebar.
    private let sizeScrub = ScrubControl(title: "Size")
    private let loadScrub = ScrubControl(title: "Load")
    private let waterScrub = ScrubControl(title: "Water")
    private let presenceScrub = ScrubControl(title: "Presence")
    private let densityScrub = ScrubControl(title: "Density")
    /// Pencil: its grade, soft (8B) to hard (6H), in steps of one grade.
    private let gradeScrub = ScrubControl(title: "Grade")
    // Sponge: its outline, and whether each press keeps the same pattern.
    private let shapeButton = UIButton(type: .system)
    private let keepPatternButton = UIButton(type: .system)
    // Pencil: a water-soluble lead.
    private let solubleButton = UIButton(type: .system)
    // Ink: how long a typical stroke stays wet, and Dry (everything, now).
    private let dryTimeScrub = ScrubControl(title: "Dry time")
    private let dryButton = UIButton(type: .system)
    private static let dryTimeRange: ClosedRange<Float> = 1...120
    // The colour, at the right of the top bar: the dot (it opens the
    // wheel), a strip of hue and lightness, and the saturation.
    private let colorWell = ColorSwatchButton()
    private let colorStrip = HueLightnessStrip()
    private let saturationScrub = ScrubControl(title: "Sat")
    private let toolOptions = UIStackView()
    /// The tray under the selected tool's icon that holds its settings.
    private let toolTray = UIView()
    /// The sidebar's buttons (Move, Cut and the tools, in the order they
    /// were put in) with the tray under the selected tool; hold one to put
    /// them in order.
    private let toolList = JiggleList(axis: .vertical, inset: .zero)
    private var toolColumn: UIStackView { toolList.stack }
    /// Each sidebar button by its name in the saved order.
    private var sidebarButtons: [String: UIButton] = [:]
    /// The pictured buttons (the tools and Cut): each one's height, and
    /// what its picture was last drawn for.
    private var artHeights: [ObjectIdentifier: NSLayoutConstraint] = [:]
    private var artDrawn: [ObjectIdentifier: String] = [:]
    /// The selected tool's settings are folded away (by tapping the tool
    /// again, or by using a preset); its presets still show.
    private var optionsCollapsed = false
    /// Each brush's presets: their places in `presets`, top to bottom.
    private var shownPresets: [ToolKind: [Int]] = [:]
    /// Each brush's presets, in a tray of their own under its picture
    /// (under its settings while it is selected), whichever tool is in use.
    private var presetLists: [ToolKind: JiggleList] = [:]
    private var presetTrays: [ToolKind: UIView] = [:]
    private var presetStacks: [ToolKind: UIStackView] = [:]
    /// The settings tray's own stack (its margins change as presets join it).
    private let toolTrayStack = UIStackView()
    /// + at the foot of a brush's settings: saves it as a preset.
    private let addPresetButton = UIButton(type: .system)
    // The guide's tray, under the Ruler while a guide shows: its Type.
    private let guideTray = UIView()
    private let guideTypeButton = UIButton(type: .system)
    // The stamp (see Stampbox): the button, its settings (which stamp,
    // drawn as a small picture of it, and how much ink), and the stamp
    // floating over the page while it is selected.
    private var stampButton = UIButton()
    private let stampScrub = ScrubControl(title: "Stamp")
    private let inkScrub = ScrubControl(title: "Ink")
    private let stampOverlay = StampOverlay()
    /// The stamp tool: the Pencil and fingers move, turn and print the
    /// stamp instead of drawing. The brush stays selected underneath.
    private var stampMode = false
    /// A brush (not Move, Cut or the stamp) is in use.
    private var brushActive: Bool { !moveMode && !cutMode && !stampMode }
    /// The current paper, for the pencil and ink presets to lie on.
    // The sidebar runs on a rail of its own from the top bar's bottom edge
    // to the bottom of the screen, slid up and down by its handle (right of
    // the presets' +); nil offset: centred, as it starts. Nothing else is
    // laid out from it.
    private let sidebarClip = PassThroughView()
    private let sidebarHandle = UIView()
    private var sidebarArea: UILayoutGuide?
    private var sidebarOffset: CGFloat?
    private var sidebarTop: NSLayoutConstraint?
    private var handleDragStart: CGFloat = 0
    private static let sidebarOffsetKey = "SidebarTop"
    // Saved colours, under the colour: + saves the current one.
    private var colorPresets: [[Float]] = []
    private let addColorButton = UIButton(type: .system)
    /// Next to +: saved groups of colours, and Save Group.
    private let colorGroupButton = UIButton(type: .system)
    private var colorGroups: [ColorGroup] = []
    private let colorPresetScroll = UIScrollView()
    /// Holds the saved colours' scroll, cut to the part off the page.
    private let colorPresetHolder = UIView()
    private let chipMask = CAShapeLayer()
    // The five colours used last on the canvas, newest on the left,
    // peeking out under the mixing tray (cut where the page lies over
    // them, as the saved colours are); and the brushes used last, in a
    // list from the clock beside the presets' +.
    private var recentColors: [[Float]] = []
    private let recentColorHolder = UIView()
    private let recentColorStack = UIStackView()
    private let recentMask = CAShapeLayer()
    private var recentBrushes: [ToolPreset] = []
    private let recentBrushButton = UIButton(type: .system)
    private static let recentChip: CGFloat = 22
    /// How much of a recent colour the tray's edge hides.
    private static let recentTuck: CGFloat = 9
    private let colorPresetList = JiggleList(axis: .horizontal, inset: UIEdgeInsets(top: 6, left: 4, bottom: 0, right: 0))
    private static let maxColorPresets = 16
    // Presets: saved tools, below the tools.
    private var presets: [ToolPreset] = []
    /// Catches a touch outside a list of presets being put in order.
    private var reorderCatcher: UIControl?
    private let errorLabel = UILabel()

    // Canvas resolution and documents.
    private static let scales: [Float] = [1, 1.5, 2, 2.5, 3, 4]
    private let scaleControl = UISegmentedControl(items: ["1×", "1.5×", "2×", "2.5×", "3×", "4×"])
    private let canvasLabel = UILabel()
    /// In a notebook, the Scale tab shows the canvas and its page sizes
    /// in place of the scales (every page keeps the notebook's size).
    private let canvasDiagram = CanvasDiagramView()
    private let progressLabel = UILabel()
    private let progressBar = UIProgressView(progressViewStyle: .default)
    private var editButtons: [UIButton] = []
    /// Off while a drawing opens or a crop is being chosen: no undo then.
    private var editsEnabled = true
    /// The top bar's menu: Export, Clear, Replay.
    private var menuButton = UIButton()
    private var docsButton = UIButton()
    private var replayCropOverlay: ReplayCropOverlayView?
    // A notebook's pages, in the top bar while one of them is open: a
    // thumbnail per page and a + for a new one.
    private let pageStrip = UIScrollView()
    // The + after the pages shows only while a pointer or the Pencil
    // hovers over the strip, or for a few seconds after a touch on the
    // strip outside a page (a finger can't hover).
    private weak var pageAddButton: UIButton?
    private var pageHovering = false
    private var pagePlusTouched = false
    private var pagePlusTimer: Timer?
    // The top bar and sidebar: the canvas is fitted beside them, not under.
    private weak var topPanel: UIView?
    private weak var sidebarView: UIView?
    private weak var topRowView: UIView?
    // The mixing tray, between the buttons and the colour (see MixingTray).
    private var mixingTray: MixingTray?
    private weak var navView: UIView?
    private weak var colorRowView: UIView?
    /// Space between the canvas and the bars, and the screen's edges.
    private static let canvasMargin: CGFloat = 15
    /// Rounding at a notebook page's corners, in points.
    private static let pageCornerRadius: CGFloat = 12
    private let pageStack = UIStackView()
    private var pageThumbs: [UUID: UIImage] = [:]
    /// The page opened from its thumbnail: the progress shows under it
    /// (in place of the bar's), and how far it has got.
    private var stripOpening: UUID?
    private var stripProgress: Double = 0
    private var stripBars: [UUID: ThumbProgressView] = [:]
    private weak var progressStack: UIView?
    // A layered scrap's layers (a scrap made from a Photoshop file): a
    // dropdown in the top bar, where a notebook's pages sit.
    private let layersButton = UIButton(configuration: .gray())
    private weak var layersPanel: LayersPanelViewController?
    /// Counts the flattenings of the other layers, so only the latest shows.
    private var layersGeneration = 0
    // Saved drawings. Each is saved a moment after it changes; `savedAt`
    // is the edit time last written for each.
    private let library = DocumentLibrary()
    private var savedAt: [UUID: Date] = [:]
    // The canvas is saved too, a few seconds after the drawing settles, so
    // it opens without a redraw: the edit time it shows, and whether ink
    // was still wet (then it is saved again once dry).
    private var canvasSavedAt: [UUID: Date] = [:]
    private var canvasSavedWet: Set<UUID> = []
    /// Canvases read back from the GPU but not yet handed to the library,
    /// and what waits for them (opening another drawing waits, so the one
    /// left is on disk before anything reads it).
    private var canvasSaving = 0
    private var canvasRequestedAt: [UUID: Date] = [:]
    private var afterCanvasSaves: [() -> Void] = []
    private static let canvasSaveDelay: TimeInterval = 3
    private var autosaveTimer: Timer?
    /// The grid of drawings the app opens to (over the canvas).
    private var browser: DocumentBrowserViewController?
    /// Runs once the drawing being opened is on the canvas (Export from the grid).
    private var afterOpen: (() -> Void)?
    /// A document is being read from disk.
    private var opening = false
    /// A Photoshop file is being read and turned into a scrap.
    private var importing = false
    /// The drawing being opened was picked on the desk, which stays up
    /// (its cover and the progress over it) until the canvas is ready.
    private var revealOnOpen = false

    private var currentTool: ToolKind = .ink
    private var currentSurface: SurfaceKind = .flat
    /// The colour tool used last (the eyedropper sets its colour while the
    /// sponge, which has none, is selected).
    private var lastColorTool: ToolKind = .ink
    /// The move tool: the Pencil drags the marks instead of drawing. The
    /// brush selected before stays current underneath.
    private var moveMode = false
    private var moveButton = UIButton()
    /// Zoom, under Move: the page at 2x and back.
    private var zoomButton = UIButton()
    /// The page's angle, over the sidebar while it is turned; a tap puts
    /// the page back square at its whole size.
    private let turnLabel = UIButton(configuration: .plain())
    /// The scissors: an outline drawn on the canvas cuts out the marks in
    /// it, which then float to be moved, turned and scaled (as a pasted or
    /// dropped image does) until they are placed.
    private var cutMode = false
    private var cutButton = UIButton()
    private let pieceOverlay = PieceOverlay()
    private let guideOverlay = GuideOverlay()
    /// The ruler (the sidebar's Ruler shows and hides it).
    private let rulerOverlay = RulerOverlay()
    private var rulerButton = UIButton()
    /// Pan and turn: off while the ruler shows (two fingers move it).
    private var zoomGestures: [UIGestureRecognizer] = []
    /// A piece floats over the canvas with its frame shown.
    private var placing = false
    /// The canvas's own finger gestures (pan, turn, undo, eyedropper),
    /// paused while a piece is placed.
    private var canvasGestures: [UIGestureRecognizer] = []
    private weak var panGesture: UIPanGestureRecognizer?
    private weak var twistGesture: UIRotationGestureRecognizer?

    // Eyedropper: hold a finger still on the canvas. The ring shows the
    // colour under it (top) against the current one (bottom); lifting the
    // finger takes it.
    private let loupe = EyedropperLoupe()
    /// Beside the loupe: what is around the eyedropper, magnified.
    private let magnifier = EyedropperMagnifier()
    private var magnifyInFlight = false
    /// Where (in the picking view) the picked colour was read.
    private var pickedPoint: CGPoint?
    private var pendingMagnify: CGPoint?
    private var picking = false
    private var pickInFlight = false
    private var pendingPick: CGPoint?
    private var pickedColor: UIColor?
    private var applyPickWhenDone = false

    private var prefs: [ToolKind: ToolPrefs] = [
        // Ink starts at 70% load, 50% water and size S2 (see BrushSize).
        .ink: ToolPrefs(radius: BrushSize.radius(ofIndex: 1, .ink), load: 0.7, water: 0.5,
                        color: CanvasViewController.srgb(12, 12, 14)),
        // Graphite by default; any colour gives a coloured pencil.
        .pencil: ToolPrefs(radius: BrushSize.radius(ofIndex: 1, .pencil), load: 1.0, color: CanvasViewController.srgb(13, 14, 17)),
        .oil: ToolPrefs(radius: BrushSize.radius(ofIndex: 3, .oil), load: 1.0, color: CanvasViewController.srgb(28, 52, 170)),
        // Load is how fast the sponge drinks (Absorb); it has no colour.
        // Its paint density is its softness: 1 a soft kitchen sponge, 0 a
        // hard sea sponge.
        .sponge: ToolPrefs(radius: BrushSize.radius(ofIndex: 2, .sponge), load: 0.8, paintDensity: 0.7,
                           color: CanvasViewController.srgb(255, 255, 255)),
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
        // A double tap on the Pencil's barrel turns the tool around.
        let pencilTap = UIPencilInteraction()
        pencilTap.delegate = self
        cv.addInteraction(pencilTap)
        r.onRedrawProgress = { [weak self] p in self?.redrawProgress(p) }

        // Fingers navigate (the Pencil draws).
        // One or two fingers slide the page (no pinch: the Zoom button
        // zooms). With the move or cut tool one finger drags or cuts
        // instead (see gestureRecognizerShouldBegin).
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.minimumNumberOfTouches = moveMode || cutMode ? 2 : 1
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        panGesture = pan
        // Two-finger tap: undo, as soon as the fingers lift. It requires pan
        // and the twist to fail, so moving never undoes; they fail the
        // moment still fingers lift, so the tap does not wait.
        let undoTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped))
        undoTap.numberOfTouchesRequired = 2
        undoTap.require(toFail: pan)
        // Three-finger tap: redo.
        let redoTap = UITapGestureRecognizer(target: self, action: #selector(threeFingerTapped))
        redoTap.numberOfTouchesRequired = 3
        redoTap.require(toFail: pan)
        // One finger held still: the eyedropper.
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        hold.minimumPressDuration = 0.45
        hold.allowableMovement = 12
        hold.delegate = self
        // Two fingers twisting: the page turns, as a notebook on a desk
        // (it is not zoomed while it turns; see turned(_:)). It runs with
        // the slide, so two fingers turn and slide the page at once.
        let twist = UIRotationGestureRecognizer(target: self, action: #selector(turned(_:)))
        twist.delegate = self
        twistGesture = twist
        undoTap.require(toFail: twist)
        redoTap.require(toFail: twist)
        for g in [pan, twist, undoTap, redoTap, hold] as [UIGestureRecognizer] {
            g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            // A finger dragging with the move tool ends the move as it lifts,
            // not once these have given up on it.
            g.delaysTouchesEnded = false
            cv.addGestureRecognizer(g)
        }
        canvasGestures = [pan, twist, undoTap, redoTap, hold]
        zoomGestures = [pan, twist]
        cv.onCut = { [weak self] outline in self?.cut(outline) }
        cv.onStroke = { [weak self] in self?.strokeStarted() }
        pieceOverlay.renderer = r
        r.onPieceDone = { [weak self] in self?.pieceEnded() }
        pieceOverlay.frame = cv.bounds
        pieceOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pieceOverlay.isHidden = true
        pieceOverlay.onPlace = { [weak self] in self?.placeTapped() }
        pieceOverlay.onCancel = { [weak self] in self?.finishPlacing(apply: false) }
        pieceOverlay.onCopy = { [weak self] in self?.copyPiece() }
        pieceOverlay.onCut = { [weak self] in self?.cutPiece() }
        pieceOverlay.onRemove = { [weak self] in self?.removePiece() }
        pieceOverlay.onTear = { [weak self] in self?.toggleTearing() }
        pieceOverlay.onGuide = { [weak self] in self?.createGuide() }
        pieceOverlay.onUndo = { [weak self] in self?.undoTapped() }
        pieceOverlay.onRedo = { [weak self] in self?.redoTapped() }
        guideOverlay.renderer = r
        guideOverlay.frame = cv.bounds
        guideOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        guideOverlay.onEdit = { [weak self] in self?.editGuide() }
        guideOverlay.onRelease = { [weak self] in self?.renderer?.releaseGuide() }
        r.onGuideChanged = { [weak self] in self?.guideOverlay.refresh() }
        r.onViewChanged = { [weak self] in
            if Thread.isMainThread {
                self?.guideOverlay.refresh()
                self?.updateChipMask()
                self?.updateViewControls()
                self?.updateStampSide()
            } else {
                DispatchQueue.main.async {
                    self?.guideOverlay.refresh()
                    self?.updateChipMask()
                    self?.updateViewControls()
                    self?.updateStampSide()
                }
            }
        }
        rulerOverlay.frame = cv.bounds
        rulerOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        rulerOverlay.install(on: cv, undoTap: undoTap)
        rulerOverlay.onShownChanged = { [weak self] _ in
            self?.updateCanvasGestures()
            self?.placeTray()
            self?.updateToolPalette()
        }
        rulerOverlay.onKindChanged = { [weak self] _ in
            self?.updateGuideType()
            self?.updateToolPalette()
        }
        cv.strokeSnap = { [weak self] p in self?.rulerOverlay.snap(startingAt: p) }
        // Two fingers on the stamp turn the stamp, not the guide.
        rulerOverlay.yieldsTouch = { [weak self] t in self?.stampOverlay.claims(t) ?? false }
        stampOverlay.frame = cv.bounds
        stampOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stampOverlay.onPrint = { [weak self] p, angle in self?.printStamp(at: p, angle: angle) }
        // Under the piece's frame, which takes every touch while it is up.
        cv.addSubview(guideOverlay)
        cv.addSubview(rulerOverlay)
        cv.addSubview(stampOverlay)
        cv.addSubview(pieceOverlay)
        // Images dragged in from another app float to be placed.
        cv.addInteraction(UIDropInteraction(delegate: self))
        loupe.isHidden = true
        view.addSubview(loupe)
        magnifier.isHidden = true
        view.addSubview(magnifier)

        buildPanel()
        // The tools as they were last used.
        if let saved = ToolSettings.load() {
            for t in saved.tools { setPrefs(from: t) }
            savedToolSettings = saved
            selectTool(ToolKind(rawValue: saved.current).flatMap { prefs[$0] == nil ? nil : $0 } ?? .ink)
        } else {
            selectTool(.ink)
        }
        if let e = r.setupError { showError(e) }

        // Open to the grid of drawings; the canvas waits underneath.
        r.document.name = library.nextName()
        showBrowser(animated: false)
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.autosave() }
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            center.addObserver(self, selector: #selector(appWillPause), name: name, object: nil)
        }
        // Photoshop files sent from other apps, including one that
        // launched Splat.
        center.addObserver(self, selector: #selector(incomingFileArrived), name: IncomingFiles.arrived, object: nil)
        DispatchQueue.main.async { [weak self] in self?.incomingFileArrived() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The bar's buttons and colour first: the tray and the canvas are
        // placed from where they are now, not where they were last time
        // (a stale frame put the tray, shrunk, against the buttons).
        topPanel?.layoutIfNeeded()
        updateCanvasInsets()
        // Centred, or kept in sight after a turn or resize.
        layoutSidebar()
        layoutMixingTray()
    }

    /// Fits the canvas below the top bar's buttons and right of the
    /// sidebar's icons, as far from them as they are from the screen's
    /// top and left edges, and a margin from the bottom and right edges,
    /// so all four of its edges show. The top edge also meets the bottom
    /// of the saved colours' row, which cuts them off: they tuck under it.
    private func updateCanvasInsets() {
        guard let r = renderer, let cv = canvasView, let row = topRowView, toolColumn.window != nil else { return }
        let m = Self.canvasMargin
        let buttons = row.convert(row.bounds, to: cv)
        let chips = colorPresetHolder.convert(colorPresetHolder.bounds, to: cv)
        // The page starts at the sidebar column's right edge (the tools'
        // tips stop just short of it). A fixed figure: where the sidebar
        // has slid to changes nothing here. Its top edge leaves the
        // chips' tops showing, the rest tucked under it.
        let shows = Self.colorBadgeRoom + Self.colorChip - Self.colorTuck
        let top = max(buttons.maxY + buttons.minY, chips.minY + shows)
        let left: CGFloat = Self.sidebarWidth
        r.setDisplayInsets(top: max(top, m), left: max(left, m), bottom: m, right: m, scale: cv.contentScaleFactor)
        r.cornerRadius = currentNotebook != nil ? Float(Self.pageCornerRadius * cv.contentScaleFactor) : 0
        updateChipMask()
    }

    /// Cuts the saved colours where the page lies over them: they show
    /// in full off the page and tuck under its edge, wherever it lies
    /// (letterboxed lower, or turned).
    private func updateChipMask() {
        maskOffPage(colorPresetHolder, chipMask)
        maskOffPage(recentColorHolder, recentMask)
    }

    private func maskOffPage(_ holder: UIView, _ mask: CAShapeLayer) {
        guard let r = renderer, let cv = canvasView else { return }
        let chipMask = mask
        let bounds = holder.bounds
        guard bounds.width > 0, let page = r.pageOutline(scale: cv.contentScaleFactor) else {
            holder.layer.mask = nil
            return
        }
        let path = UIBezierPath(rect: bounds)
        let o = cv.convert(CGPoint.zero, to: holder)
        page.apply(CGAffineTransform(translationX: o.x, y: o.y))
        path.append(page)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chipMask.frame = bounds
        chipMask.fillRule = .evenOdd
        chipMask.path = path.cgPath
        CATransaction.commit()
        if holder.layer.mask !== chipMask { holder.layer.mask = chipMask }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateCanvasControls()
        // For Paste (Command-V) and the keys that place a piece.
        becomeFirstResponder()
    }

    // MARK: - Panel

    private func buildPanel() {
        let panel = BarView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.layer.cornerRadius = 14
        panel.clipsToBounds = true
        view.addSubview(panel)

        // Canvas settings: a dropdown (popover) with a tab per kind of
        // setting: the paper (its tint, texture and appearance), its
        // pattern, then the canvas's scale; the paper presets under them.
        paperControls.onChange = { [weak self] s in self?.surfaceChanged(s) }
        // New canvas at a multiple of the screen's resolution.
        scaleControl.selectedSegmentIndex = 0
        scaleControl.addTarget(self, action: #selector(scaleChanged), for: .valueChanged)
        canvasLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        canvasDiagram.isHidden = true
        let scalePage = UIStackView(arrangedSubviews: [scaleControl, canvasLabel, canvasDiagram])
        scalePage.axis = .vertical
        scalePage.spacing = 8
        let settings = CanvasSettingsViewController(tabs: [
            .init(title: "Paper", symbol: "doc", page: paperControls.paperPage),
            .init(title: "Pattern", symbol: "squareshape.split.3x3", page: paperControls.patternPage),
            .init(title: "Scale", symbol: "arrow.up.left.and.arrow.down.right", page: scalePage),
        ], footer: paperControls.presetsView)
        paperControls.host = settings
        paperControls.onResize = { [weak settings] in settings?.fitContent() }
        canvasSettings = settings

        // Back to the drawings, the canvas settings and a menu of Export,
        // Clear and Replay, joined in one piece.
        docsButton = makeSegment("chevron.backward", label: "Drawings")
        docsButton.addTarget(self, action: #selector(documentsTapped), for: .touchUpInside)
        canvasButton = makeSegment("photo.artframe", label: "Canvas")
        canvasButton.addTarget(self, action: #selector(canvasTapped), for: .touchUpInside)
        menuButton = makeSegment("line.3.horizontal", label: "Menu")
        menuButton.showsMenuAsPrimaryAction = true
        // Built as it opens, so Replay shows whether it can be used now.
        menuButton.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] done in done(self?.menuItems() ?? []) },
        ])
        let nav = UIStackView(arrangedSubviews: [docsButton, canvasButton, menuButton])
        nav.axis = .horizontal
        nav.spacing = 1
        // The hairlines between the pieces are the gutter showing through.
        nav.backgroundColor = UIColor(white: 0.17, alpha: 1)
        nav.layer.cornerRadius = 10
        nav.layer.cornerCurve = .continuous
        nav.clipsToBounds = true

        progressLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        // Opening a drawing (reading it, then redrawing its strokes).
        progressBar.isHidden = true
        preferWidth(progressBar, 120, minimum: 60)
        let progress = UIStackView(arrangedSubviews: [progressLabel, progressBar])
        progress.axis = .vertical
        progress.spacing = 3
        progress.alignment = .leading
        // The joined control at the left edge, then the progress, then a
        // notebook's pages (which run on under the mixing tray when there
        // are many of them).
        progressStack = progress
        // A layered scrap's layers: the open one's name, tap for the list.
        var layersConfig = UIButton.Configuration.gray()
        layersConfig.image = UIImage(systemName: "square.3.stack.3d")
        layersConfig.imagePadding = 6
        layersConfig.baseBackgroundColor = UIColor(white: 0.3, alpha: 1)
        layersConfig.baseForegroundColor = .white
        layersConfig.titleLineBreakMode = .byTruncatingTail
        layersConfig.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 12)
        layersButton.configuration = layersConfig
        layersButton.isHidden = true
        layersButton.addTarget(self, action: #selector(layersTapped), for: .touchUpInside)
        layersButton.heightAnchor.constraint(equalToConstant: 40).isActive = true
        layersButton.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        layersButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let leftGroup = UIStackView(arrangedSubviews: [nav, layersButton, progress, pageStrip])
        leftGroup.axis = .horizontal
        leftGroup.spacing = 16
        leftGroup.alignment = .center

        // The colour, on the right: the dot (which opens the wheel), a strip
        // of hues across and lightness down, and the saturation (hold it
        // and slide up or down, like a tool's settings).
        colorWell.accessibilityLabel = "Colour"
        colorWell.addTarget(self, action: #selector(colorChanged), for: .valueChanged)
        colorStrip.addTarget(self, action: #selector(stripChanged), for: .valueChanged)
        colorStrip.heightAnchor.constraint(equalToConstant: 32).isActive = true
        preferWidth(colorStrip, 400, minimum: 220)
        saturationScrub.format = { String(format: "%.0f%%", $0 * 100) }
        saturationScrub.value = 1
        saturationScrub.addTarget(self, action: #selector(saturationChanged), for: .valueChanged)
        // A double tap: full saturation, or none when it is full already
        // (so double taps go back and forth between 100% and 0%).
        saturationScrub.onDoubleTap = { [weak self] in
            guard let self = self else { return }
            self.saturationScrub.value = self.saturationScrub.value >= 0.995 ? 0 : 1
            self.saturationChanged()
        }
        saturationScrub.accessibilityHint = "Touch and slide up or down to change. Double tap for 100% or 0%."
        saturationScrub.widthAnchor.constraint(equalToConstant: 52).isActive = true
        let colorRow = UIStackView(arrangedSubviews: [colorWell, colorStrip, saturationScrub])
        colorRow.axis = .horizontal
        colorRow.spacing = 6
        colorRow.alignment = .center
        colorRow.backgroundColor = BarView.fill
        colorRow.layer.cornerRadius = 22
        colorRow.layer.cornerCurve = .continuous
        colorRow.isLayoutMarginsRelativeArrangement = true
        colorRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 6)

        // One row: the left group (a notebook's pages, then the joined
        // control) and the colour on the right.
        let topRow = LayoutReportingView(frame: .zero)
        topRowView = topRow
        // Anything in the row that moves (the progress, a notebook's
        // pages, the colour strip giving way) moves the tray with it, once
        // the whole row has been laid out.
        topRow.onLayout = { [weak self] in self?.scheduleTrayLayout() }
        var rowConstraints: [NSLayoutConstraint] = []
        // The pages from the left; they scroll when they don't fit. The
        // strip is as wide as its pages, up to 40% of the row, and gives
        // way before the colour strip does.
        pageStack.axis = .horizontal
        pageStack.spacing = 3
        pageStack.alignment = .top
        pageStrip.showsHorizontalScrollIndicator = false
        pageStrip.alwaysBounceHorizontal = false
        pageStrip.isHidden = true
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(pageStripHovered(_:)))
        pageStrip.addGestureRecognizer(hover)
        let touch = UITapGestureRecognizer(target: self, action: #selector(pageStripTouched))
        touch.cancelsTouchesInView = false
        pageStrip.addGestureRecognizer(touch)
        let pageContent = UIView()
        for v in [pageStrip, pageContent, pageStack] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false }
        pageStrip.addSubview(pageContent)
        pageContent.addSubview(pageStack)
        let snugPages = pageContent.widthAnchor.constraint(equalTo: pageStack.widthAnchor)
        snugPages.priority = .defaultHigh
        let snugStrip = pageStrip.widthAnchor.constraint(equalTo: pageStack.widthAnchor)
        snugStrip.priority = UILayoutPriority(740)
        rowConstraints += [
            pageStrip.heightAnchor.constraint(equalToConstant: Self.pageStripHeight),
            pageStrip.widthAnchor.constraint(lessThanOrEqualTo: topRow.widthAnchor, multiplier: 0.4),
            snugStrip,
            pageContent.topAnchor.constraint(equalTo: pageStrip.contentLayoutGuide.topAnchor),
            pageContent.bottomAnchor.constraint(equalTo: pageStrip.contentLayoutGuide.bottomAnchor),
            pageContent.leadingAnchor.constraint(equalTo: pageStrip.contentLayoutGuide.leadingAnchor),
            pageContent.trailingAnchor.constraint(equalTo: pageStrip.contentLayoutGuide.trailingAnchor),
            pageContent.heightAnchor.constraint(equalTo: pageStrip.frameLayoutGuide.heightAnchor),
            pageContent.widthAnchor.constraint(greaterThanOrEqualTo: pageStrip.frameLayoutGuide.widthAnchor),
            snugPages,
            pageStack.leadingAnchor.constraint(equalTo: pageContent.leadingAnchor),
            pageStack.centerYAnchor.constraint(equalTo: pageContent.centerYAnchor),
        ]
        for v in [leftGroup, colorRow] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            topRow.addSubview(v)
            rowConstraints += [
                v.centerYAnchor.constraint(equalTo: topRow.centerYAnchor),
                v.topAnchor.constraint(greaterThanOrEqualTo: topRow.topAnchor),
                v.bottomAnchor.constraint(lessThanOrEqualTo: topRow.bottomAnchor),
            ]
        }
        let snug = topRow.heightAnchor.constraint(equalToConstant: 0)
        snug.priority = UILayoutPriority(1)
        rowConstraints += [
            leftGroup.leadingAnchor.constraint(equalTo: topRow.leadingAnchor),
            colorRow.leadingAnchor.constraint(greaterThanOrEqualTo: leftGroup.trailingAnchor, constant: 16),
            colorRow.trailingAnchor.constraint(equalTo: topRow.trailingAnchor),
            snug,
        ]
        NSLayoutConstraint.activate(rowConstraints)
        editButtons = [dryButton, docsButton, menuButton]

        let stack = UIStackView(arrangedSubviews: [topRow])
        stack.axis = .vertical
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

        topPanel = panel
        buildToolPalette(below: panel)
        // Over the sidebar, so a touch on the sidebar ends putting the
        // colours in order.
        buildColorPresets(under: colorRow)
        navView = nav
        colorRowView = colorRow
        buildMixingTray()
        updateDryTimeControl()
    }

    /// The mixing tray, over the top bar between the buttons and the
    /// colour; laid out in layoutMixingTray.
    private func buildMixingTray() {
        guard let device = canvasView?.device, let tray = MixingTray(device: device) else { return }
        tray.onCollect = { [weak self] colors in self?.addCollectedColors(colors) }
        tray.onSampleTapped = { [weak self] c in self?.applyColor(c) }
        tray.onHold = { [weak self, weak tray] g in
            guard let self = self, let tray = tray else { return }
            self.eyedropper(g, on: tray.canvas, renderer: tray.renderer)
        }
        view.addSubview(tray)
        mixingTray = tray
        // The recent colours, under the tray (it hides their tops).
        recentColorStack.axis = .horizontal
        recentColorStack.spacing = 6
        recentColorStack.alignment = .center
        recentColorHolder.addSubview(recentColorStack)
        view.insertSubview(recentColorHolder, belowSubview: tray)
        tray.onFrameChanged = { [weak self] in self?.layoutRecentColors() }
        recentColors = Recents.loadColors()
        recentBrushes = Recents.loadBrushes()
        rebuildRecentColors()
    }

    /// A chip per recent colour; tap one to use it.
    private func rebuildRecentColors() {
        for v in recentColorStack.arrangedSubviews { v.removeFromSuperview() }
        for (i, rgb) in recentColors.enumerated() {
            let b = UIButton(type: .custom)
            b.backgroundColor = ColorPresets.uiColor(rgb)
            b.layer.cornerRadius = Self.recentChip / 2
            b.layer.borderWidth = 1
            b.layer.borderColor = UIColor(white: 1, alpha: 0.35).cgColor
            b.accessibilityLabel = i == 0 ? "Last colour used" : "Recent colour \(i + 1)"
            b.addAction(UIAction { [weak self] _ in self?.applyColorPreset(rgb) }, for: .touchUpInside)
            b.frame.size = CGSize(width: Self.recentChip, height: Self.recentChip)
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: Self.recentChip).isActive = true
            b.heightAnchor.constraint(equalToConstant: Self.recentChip).isActive = true
            recentColorStack.addArrangedSubview(b)
        }
        layoutRecentColors()
    }

    /// Centred under the tray's bottom edge as it sits in the bar, their
    /// tops tucked under it. They stay put while the tray is pulled down
    /// (it covers them) or pushed up.
    private func layoutRecentColors() {
        guard let tray = mixingTray else { return }
        let n = CGFloat(recentColors.count)
        let hidden = tray.isHidden || recentColors.isEmpty
        recentColorHolder.isHidden = hidden
        guard !hidden else { return }
        let w = n * Self.recentChip + max(n - 1, 0) * recentColorStack.spacing
        let frame = CGRect(x: (tray.frame.midX - w / 2).rounded(), y: tray.restingBottomEdge - Self.recentTuck,
                           width: w, height: Self.recentChip)
        if recentColorHolder.frame != frame {
            recentColorHolder.frame = frame
            recentColorStack.frame = recentColorHolder.bounds
            maskOffPage(recentColorHolder, recentMask)
        }
    }

    /// A stroke began on the canvas: its colour and brush are the most
    /// recent (not an eraser's or the solvent's; the sponge has no colour).
    private func strokeStarted() {
        guard !erasing, brushActive, let brush = preset(of: currentTool) else { return }
        if currentTool != .sponge {
            let colors = Recents.adding(brush.color, to: recentColors)
            if colors != recentColors {
                recentColors = colors
                Recents.saveColors(colors)
                rebuildRecentColors()
            }
        }
        let brushes = Recents.adding(brush, to: recentBrushes)
        if brushes != recentBrushes {
            recentBrushes = brushes
            Recents.saveBrushes(brushes)
        }
    }

    /// The recent brushes button's height, under the presets.
    private static let recentBrushRowHeight: CGFloat = 32

    /// The brushes used last, newest first, each its tool's picture with
    /// its settings under it; tap one to take it up again, or its + to
    /// keep it as a preset.
    @objc private func recentBrushesTapped() {
        guard !recentBrushes.isEmpty else {
            showMessage("No recent brushes", "The brushes you paint with show here, the last used first.")
            return
        }
        let reach: CGFloat = 120
        let rows: [RecentBrushesViewController.Row] = recentBrushes.map { b in
            let kind = b.kind
            let pick = ToolArt.pick(kind, width: markWidth(radius: b.radius))
            let c = b.color + [0, 0, 0]
            let image = ToolArt.strip(ToolArt.name(kind, index: pick.index), width: reach, tipInset: Self.tipIn,
                                      color: kind == .sponge ? nil : SIMD3<Float>(c[0], c[1], c[2]),
                                      flipped: false, scale: pick.scale)
            return RecentBrushesViewController.Row(image: image, title: Self.toolNames[kind] ?? "Tool",
                                                   summary: b.summary,
                                                   color: kind == .sponge ? nil : b.uiColor,
                                                   saved: presets.contains(b))
        }
        let list = RecentBrushesViewController(rows: rows)
        list.onPick = { [weak self] i in
            guard let self = self, i < self.recentBrushes.count else { return }
            self.applyPreset(self.recentBrushes[i])
        }
        list.onAdd = { [weak self] i in
            guard let self = self, i < self.recentBrushes.count else { return }
            let b = self.recentBrushes[i]
            guard !self.presets.contains(b) else { return }
            self.presets.append(b)
            ToolPreset.save(self.presets)
            self.rebuildPresets()
            self.placeTray()
        }
        list.modalPresentationStyle = .popover
        if let pop = list.popoverPresentationController {
            pop.sourceView = recentBrushButton
            pop.sourceRect = recentBrushButton.bounds
            pop.permittedArrowDirections = [.left]
        }
        present(list, animated: true)
    }

    private var trayLayoutPending = false

    private func scheduleTrayLayout() {
        guard !trayLayoutPending else { return }
        trayLayoutPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.trayLayoutPending = false
            self.layoutMixingTray()
        }
    }

    /// The tray takes the middle of the top bar: from the buttons to the
    /// colour, leaving room after the buttons for a few of a notebook's
    /// pages (more of them run on under the tray), narrowed to fit.
    private func layoutMixingTray() {
        guard let tray = mixingTray, let panel = topPanel, let nav = navView, let colors = colorRowView,
              panel.window != nil else { return }
        let bar = panel.frame
        // After the buttons, and a layered scrap's layers beside them.
        let lead = layersButton.isHidden ? nav : layersButton
        let lo = lead.convert(lead.bounds, to: view).maxX + 16
        let hi = colors.convert(colors.bounds, to: view).minX - 16
        let avail = hi - lo
        guard avail >= 140, bar.height > 0 else {
            tray.isHidden = true
            layoutRecentColors()
            return
        }
        tray.isHidden = false
        let reserve: CGFloat = pageStrip.isHidden ? 0 : min(180, avail * 0.3)
        let usable = avail - reserve
        // Its left edge and height as when it was square (half the
        // space's width, 200 to 280 points), and from there it runs on
        // to the colour strip.
        let full = min(max(usable, 200), 700, avail)
        let side = min(max(full / 2, 200), 280, avail).rounded(.down)
        let height = side
        let x = max(lo, min(lo + reserve + max(usable - side, 0) / 2, hi - side)).rounded()
        let right = colors.convert(colors.bounds, to: view).minX - 8
        let width = max(right - x, side).rounded(.down)
        tray.place(x: x, y: bar.minY, width: width, height: height, barHeight: bar.height,
                   maxHeight: view.bounds.height * 0.45)
        // The pages that run on under the tray can be scrolled out from it.
        let strip = pageStrip.convert(pageStrip.bounds, to: view)
        let under = pageStrip.isHidden ? 0 : max(strip.maxX - x + 8, 0)
        if pageStrip.contentInset.right != under { pageStrip.contentInset.right = under }
    }

    /// The colours Collect found on the tray join the saved colours (any
    /// already there are skipped; the oldest go past the limit).
    private func addCollectedColors(_ colors: [[Float]]) {
        var added = false
        for rgb in colors where !colorPresets.contains(where: { a in
            zip(a, rgb).allSatisfy { abs($0 - $1) < 3 / 255 }
        }) {
            colorPresets.append(rgb)
            added = true
        }
        guard added else { return }
        if colorPresets.count > Self.maxColorPresets { colorPresets.removeFirst(colorPresets.count - Self.maxColorPresets) }
        ColorPresets.save(colorPresets)
        rebuildColorPresets()
    }

    /// The saved colours, in a row under the colour, tucked a little under
    /// the page's top edge: the row is cut off where the page starts. +
    /// saves the colour; tap a saved colour to use it, hold one to put them
    /// in order or delete them.
    private func buildColorPresets(under colorRow: UIView) {
        var addConfig = UIButton.Configuration.filled()
        addConfig.image = UIImage(systemName: "plus",
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold))
        addConfig.baseBackgroundColor = BarView.fill
        addConfig.baseForegroundColor = .white
        addConfig.cornerStyle = .capsule
        addConfig.contentInsets = .zero
        addColorButton.configuration = addConfig
        addColorButton.accessibilityLabel = "Save colour"
        addColorButton.addAction(UIAction { [weak self] _ in self?.saveColorPreset() }, for: .touchUpInside)
        addColorButton.widthAnchor.constraint(equalToConstant: Self.colorChip).isActive = true
        addColorButton.heightAnchor.constraint(equalToConstant: Self.colorChip).isActive = true
        var groupConfig = addConfig
        groupConfig.image = UIImage(systemName: "swatchpalette",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold))
        colorGroupButton.configuration = groupConfig
        colorGroupButton.accessibilityLabel = "Colour groups"
        colorGroupButton.showsMenuAsPrimaryAction = true
        colorGroupButton.preferredMenuElementOrder = .fixed
        // Built as it opens, so it shows the groups saved since.
        colorGroupButton.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] done in done(self?.colorGroupItems() ?? []) },
        ])
        colorGroupButton.widthAnchor.constraint(equalToConstant: Self.colorChip).isActive = true
        colorGroupButton.heightAnchor.constraint(equalToConstant: Self.colorChip).isActive = true
        colorGroups = ColorGroups.load()
        colorPresetList.stack.spacing = 8
        colorPresetList.stack.alignment = .bottom
        colorPresetList.onMove = { [weak self] from, to in
            guard let self = self, from < self.colorPresets.count, to < self.colorPresets.count else { return }
            self.colorPresets.insert(self.colorPresets.remove(at: from), at: to)
            ColorPresets.save(self.colorPresets)
        }
        colorPresetList.onDelete = { [weak self] i in
            guard let self = self, i < self.colorPresets.count else { return }
            self.colorPresets.remove(at: i)
            ColorPresets.save(self.colorPresets)
        }
        colorPresetList.onEditingChanged = { [weak self] on in
            guard let self = self else { return }
            self.reorderChanged(self.colorPresetList, editing: on)
        }
        let row = UIStackView(arrangedSubviews: [colorPresetList, addColorButton, colorGroupButton])
        row.axis = .horizontal
        row.spacing = 8
        row.alignment = .bottom
        row.translatesAutoresizingMaskIntoConstraints = false
        let scroll = colorPresetScroll
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.addSubview(row)
        // The chips are whole; where the page lies over them they are cut
        // to its edge (see updateChipMask), so they tuck under it however
        // it lies, and show in full where it doesn't reach.
        let holder = colorPresetHolder
        holder.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(scroll)
        view.addSubview(holder)
        let hug = scroll.widthAnchor.constraint(equalTo: row.widthAnchor)
        hug.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: holder.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            holder.topAnchor.constraint(equalTo: colorRow.bottomAnchor, constant: 2),
            holder.heightAnchor.constraint(equalToConstant: Self.colorBadgeRoom + Self.colorChip),
            holder.trailingAnchor.constraint(equalTo: colorRow.trailingAnchor, constant: -14),
            holder.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 120),
            holder.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
            hug,
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            row.heightAnchor.constraint(equalToConstant: Self.colorBadgeRoom + Self.colorChip),
            scroll.contentLayoutGuide.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        colorPresets = ColorPresets.load()
        rebuildColorPresets()
    }

    /// A saved colour's chip, how much of it the page's edge hides, and
    /// the room above the chips for their delete badges.
    private static let colorChip: CGFloat = 24
    private static let colorTuck: CGFloat = 8
    private static let colorBadgeRoom: CGFloat = 6

    /// The menu: Export, Clear (which asks first: it can't be undone) and
    /// Replay (not for a notebook's pages, nor while a drawing opens).
    private func menuItems() -> [UIMenuElement] {
        let exportMenu = UIMenu(title: "Export", image: UIImage(systemName: "square.and.arrow.up"), children: [
            UIAction(title: "JPEG with paper") { [weak self] _ in
                guard let self = self else { return }
                self.export(.jpeg, from: self.menuButton)
            },
            UIAction(title: "PNG, transparent") { [weak self] _ in
                guard let self = self else { return }
                self.export(.png, from: self.menuButton)
            },
            UIAction(title: "Photoshop (PSD)") { [weak self] _ in
                guard let self = self else { return }
                self.export(.psd, from: self.menuButton)
            },
        ])
        let clearDrawing = UIAction(title: "Clear Drawing", image: UIImage(systemName: "trash"),
                                    attributes: .destructive) { [weak self] _ in self?.clearTapped() }
        clearDrawing.subtitle = "This can't be undone."
        let clear = UIMenu(title: "Clear", image: UIImage(systemName: "trash"), children: [clearDrawing])
        let replayOff: UIMenuElement.Attributes = replayAllowed ? [] : .disabled
        let replay = UIMenu(title: "Replay", image: UIImage(systemName: "play.circle"), children: [
            UIAction(title: "Resize", image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"),
                     attributes: replayOff) { [weak self] _ in self?.replayResizeTapped() },
            UIAction(title: "Crop", image: UIImage(systemName: "crop"), attributes: replayOff) { [weak self] _ in
                self?.replayCropTapped()
            },
        ])
        let paste = UIAction(title: "Paste Image", image: UIImage(systemName: "doc.on.clipboard"),
                             attributes: UIPasteboard.general.hasImages && editsEnabled ? [] : .disabled) { [weak self] _ in
            self?.placeImage()
        }
        var items: [UIMenuElement] = [paste, exportMenu, clear, replay]
        // Turned with two fingers: back square in one tap.
        if let r = renderer, r.viewTurn != 0 {
            items.insert(UIAction(title: "Straighten Page", image: UIImage(systemName: "rotate.left")) { [weak self] _ in
                guard let r = self?.renderer else { return }
                r.viewTurn = 0
            }, at: 0)
        }
        return items
    }

    /// Replay redraws the strokes at a new size or as a crop: not for a
    /// notebook's pages (they keep the notebook's size) or a layered
    /// scrap's layers (they keep the picture's), nor while busy.
    private var replayAllowed: Bool {
        progressBar.isHidden && currentNotebook == nil && currentStack == nil && replayCropOverlay == nil
    }

    /// One piece of the joined buttons at the top left: an icon.
    private func makeSegment(_ symbol: String, label: String) -> UIButton {
        var config = UIButton.Configuration.gray()
        config.image = UIImage(systemName: symbol) ?? UIImage(systemName: "square")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        config.baseBackgroundColor = UIColor(white: 0.3, alpha: 1)
        config.baseForegroundColor = .white
        config.cornerStyle = .fixed
        config.background.cornerRadius = 0
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)
        let b = UIButton(configuration: config)
        b.accessibilityLabel = label
        b.largeContentTitle = label
        b.showsLargeContentViewer = true
        b.widthAnchor.constraint(equalToConstant: 50).isActive = true
        b.heightAnchor.constraint(equalToConstant: 40).isActive = true
        return b
    }

    /// Sidebar on the left edge, centred below the panel: Move, then a
    /// column of tool icons with the selected tool's settings in a tray
    /// joined to the bottom of its icon, and the presets.
    private func buildToolPalette(below panel: UIView) {
        let palette = makeSidebarPanel()

        toolColumn.axis = .vertical
        toolColumn.spacing = 16
        toolColumn.alignment = .center
        toolList.translatesAutoresizingMaskIntoConstraints = false
        // The scissors and the ruler first, unless they were put elsewhere.
        // Move and Zoom sit under the presets' + (see below), not among them.
        let moveB = makeSidebarIcon("arrow.up.and.down.and.arrow.left.and.right", label: "Move")
        moveB.accessibilityHint = "Drag with the Pencil or a finger to move the drawing on the paper"
        moveB.addAction(UIAction { [weak self] _ in self?.selectMove() }, for: .touchUpInside)
        moveButton = moveB
        Self.squareOffCorners(moveB)
        let zoomB = makeSidebarIcon("plus.magnifyingglass", label: "Zoom")
        zoomB.accessibilityHint = "Shows the page at twice the size, or back to the whole page"
        zoomB.addAction(UIAction { [weak self] _ in self?.toggleZoom() }, for: .touchUpInside)
        zoomButton = zoomB
        Self.squareOffCorners(zoomB)
        let cutB = makeArtButton(label: "Cut")
        cutB.accessibilityHint = "Draw around marks to cut them out, then move, turn or scale them"
        cutB.addAction(UIAction { [weak self] _ in self?.selectCut() }, for: .touchUpInside)
        cutButton = cutB
        sidebarButtons["cut"] = cutB
        let rulerB = makeArtButton(label: "Ruler")
        rulerB.accessibilityHint = "Shows or hides the guide (a ruler, circle, square or curve): two fingers move and turn it"
        rulerB.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.rulerOverlay.setShown(!self.rulerOverlay.isShown)
        }, for: .touchUpInside)
        rulerButton = rulerB
        sidebarButtons["ruler"] = rulerB
        // The stamp: tap to take it up, and again (or with no stamps yet)
        // to open the Stampbox, where stamps are made.
        let stampB = makeArtButton(label: "Stamp")
        stampB.accessibilityHint = "Tap to stamp; tap again to make and choose stamps"
        stampB.addAction(UIAction { [weak self] _ in self?.stampButtonTapped() }, for: .touchUpInside)
        stampButton = stampB
        sidebarButtons["stamp"] = stampB
        // Icons only; the name is the button's accessibility label.
        for kind in Self.toolOrder {
            // A picture of the tool, at its size, its tip in its colour.
            let b = makeArtButton(label: Self.toolNames[kind] ?? "Tool")
            b.accessibilityHint = "Tap again to show or hide its settings; hold to put the tools in order."
            b.addAction(UIAction { [weak self] _ in self?.toolButtonTapped(kind) }, for: .touchUpInside)
            paletteButtons[kind] = b
            sidebarButtons[Self.sidebarID(kind)] = b
        }
        // In the saved order; any button it doesn't name goes at the end
        // (Move and Zoom, in orders saved while they were among the tools,
        // are left out).
        var order = ToolSettings.load()?.order ?? []
        order = order.filter { sidebarButtons[$0] != nil }
        // The ruler came later: under Cut in an order saved before it.
        if !order.isEmpty, !order.contains("ruler") {
            order.insert("ruler", at: order.firstIndex(of: "cut").map { $0 + 1 } ?? order.count)
        }
        let defaults = ["cut", "ruler"] + Self.toolOrder.map { Self.sidebarID($0) } + ["stamp"]
        for id in defaults where !order.contains(id) { order.append(id) }
        for id in Array(NSOrderedSet(array: order)) as? [String] ?? defaults {
            if let b = sidebarButtons[id] { toolColumn.addArrangedSubview(b) }
        }
        // Hold any of them to put them in order (no delete badges); the
        // tray is put away meanwhile and can't be picked up.
        toolList.deletable = false
        toolList.isMovable = { [weak self] v in
            guard let self = self else { return false }
            return v !== self.toolTray && v !== self.guideTray && !self.presetTrays.values.contains { $0 === v }
        }
        toolList.willBeginEditing = { [weak self] in
            guard let self = self else { return }
            self.toolTray.removeFromSuperview()
            self.guideTray.removeFromSuperview()
            for t in self.presetTrays.values { t.removeFromSuperview() }
            // Its tool's overlap goes with it.
            for b in self.sidebarButtons.values {
                self.toolColumn.setCustomSpacing(UIStackView.spacingUseDefault, after: b)
            }
        }
        toolList.onMove = { [weak self] _, _ in self?.saveToolSettings() }
        toolList.onEditingChanged = { [weak self] on in
            guard let self = self else { return }
            self.reorderChanged(self.toolList, editing: on)
            if !on {
                self.placeTray()
                self.updateToolPalette()
            }
        }

        // The selected tool's settings: hold one and slide up or down.
        sizeScrub.addTarget(self, action: #selector(sizeChanged), for: .valueChanged)
        loadScrub.addTarget(self, action: #selector(loadChanged), for: .valueChanged)
        waterScrub.addTarget(self, action: #selector(waterChanged), for: .valueChanged)
        presenceScrub.addTarget(self, action: #selector(presenceChanged), for: .valueChanged)
        densityScrub.addTarget(self, action: #selector(densityChanged), for: .valueChanged)
        gradeScrub.addTarget(self, action: #selector(gradeChanged), for: .valueChanged)
        // Slide up for harder, down for softer; one grade every 14 points.
        gradeScrub.format = { PencilGrade.name(of: $0) }
        gradeScrub.snap = { PencilGrade.snapped($0) }
        gradeScrub.step = 1 / Float(PencilGrade.names.count - 1)
        gradeScrub.travel = CGFloat(PencilGrade.names.count - 1) * 14
        gradeScrub.accessibilityLabel = "Pencil grade"
        gradeScrub.accessibilityHint = "Slide up for a harder, lighter lead, down for a softer, darker one."
        presenceScrub.accessibilityLabel = "Brush Presence"
        // Six sizes, S1 to L2, a step every 24 points of slide.
        sizeScrub.format = { BrushSize.names[BrushSize.index(ofValue: $0)] }
        sizeScrub.snap = { Float(BrushSize.index(ofValue: $0)) / Float(BrushSize.count - 1) }
        sizeScrub.step = 1 / Float(BrushSize.count - 1)
        sizeScrub.travel = CGFloat(BrushSize.count - 1) * 24
        sizeScrub.accessibilityHint = "Slide up for a larger brush, down for a smaller one: S1, S2, M1, M2, L1, L2."
        // Dry time: how long a typical ink stroke stays wet (1 s to 2 min,
        // on a log scale), set when the finger lifts. Dry dries everything
        // now, paint included.
        dryTimeScrub.format = { [weak self] v in self?.dryTimeText(self?.dryTime(forSlider: v) ?? 0) ?? "" }
        dryTimeScrub.addTarget(self, action: #selector(dryTimeChanged), for: .editingDidEnd)
        buildSpongeOptions()
        buildSmallButton(dryButton, title: "Dry", image: "sun.max.fill")
        dryButton.accessibilityLabel = "Dry"
        dryButton.accessibilityHint = "Dries all ink and paint now."
        dryButton.addTarget(self, action: #selector(dryTapped), for: .touchUpInside)
        buildSmallButton(solubleButton, title: "Soluble", image: nil)
        solubleButton.accessibilityLabel = "Water soluble"
        solubleButton.accessibilityHint = "Water dissolves the pencil's marks, like a watercolour pencil."
        solubleButton.addAction(UIAction { [weak self] _ in self?.toggleSoluble() }, for: .touchUpInside)
        buildStampOptions()
        // The tray is as wide as the tool's button, less a sliver each side.
        for v in [sizeScrub, gradeScrub, loadScrub, waterScrub, presenceScrub, densityScrub, shapeButton, keepPatternButton,
                  solubleButton, dryTimeScrub, dryButton, stampScrub, inkScrub] as [UIView] {
            v.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth - 4).isActive = true
            toolOptions.addArrangedSubview(v)
        }
        toolOptions.axis = .vertical
        toolOptions.spacing = 2
        toolOptions.alignment = .center
        // + at the foot of a brush's settings saves it as a preset.
        var addConfig = UIButton.Configuration.plain()
        addConfig.image = UIImage(systemName: "plus")
        addConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        addPresetButton.configuration = addConfig
        addPresetButton.accessibilityLabel = "Save preset"
        addPresetButton.accessibilityHint = "Saves the brush and its settings; its presets show under its picture."
        addPresetButton.addAction(UIAction { [weak self] _ in self?.savePreset() }, for: .touchUpInside)
        addPresetButton.translatesAutoresizingMaskIntoConstraints = false
        addPresetButton.heightAnchor.constraint(equalToConstant: 34).isActive = true
        addPresetButton.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth - 4).isActive = true
        toolOptions.addArrangedSubview(addPresetButton)
        // Each brush's presets, under its picture: tap one to use it (the
        // settings fold away), hold one to put them in order or delete them.
        for kind in Self.toolOrder { buildPresetTray(kind) }
        let trayStack = toolTrayStack
        trayStack.addArrangedSubview(toolOptions)
        trayStack.axis = .vertical
        trayStack.spacing = 2
        // The top tucks under the tool's picture (see placeTray).
        trayStack.layoutMargins = UIEdgeInsets(top: 6 + Self.trayTuck, left: 0, bottom: 6, right: 0)
        trayStack.isLayoutMarginsRelativeArrangement = true
        trayStack.translatesAutoresizingMaskIntoConstraints = false
        toolTray.backgroundColor = BarView.fill
        // A rounded box whose top tucks under the tool's picture.
        toolTray.layer.cornerRadius = Self.toolCorner
        toolTray.layer.cornerCurve = .continuous
        toolTray.overrideUserInterfaceStyle = .dark
        toolTray.clipsToBounds = true
        toolTray.addSubview(trayStack)
        NSLayoutConstraint.activate([
            toolTray.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth),
            trayStack.topAnchor.constraint(equalTo: toolTray.topAnchor),
            trayStack.bottomAnchor.constraint(equalTo: toolTray.bottomAnchor),
            trayStack.leadingAnchor.constraint(equalTo: toolTray.leadingAnchor, constant: 2),
            trayStack.trailingAnchor.constraint(equalTo: toolTray.trailingAnchor, constant: -2),
        ])
        buildGuideTray()

        // Under the tools: the handle that slides the sidebar, then Move,
        // Zoom and the brushes used last.
        let presetsPanel = makeSidebarPanel()
        // A grey handle, in the middle: drag it to slide the whole sidebar
        // up or down (tools can go out of sight under the top bar; the
        // handle always shows). A double tap centres the sidebar again.
        let grip = UIImageView(image: UIImage(systemName: "line.3.horizontal",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)))
        grip.tintColor = UIColor(white: 0.5, alpha: 1)
        grip.translatesAutoresizingMaskIntoConstraints = false
        sidebarHandle.addSubview(grip)
        sidebarHandle.isAccessibilityElement = true
        sidebarHandle.accessibilityLabel = "Sidebar handle"
        sidebarHandle.accessibilityHint = "Drag up or down to slide the sidebar. Double tap to centre it."
        sidebarHandle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(sidebarHandleDragged(_:))))
        let recentre = UITapGestureRecognizer(target: self, action: #selector(sidebarHandleDoubleTapped))
        recentre.numberOfTapsRequired = 2
        sidebarHandle.addGestureRecognizer(recentre)
        sidebarHandle.translatesAutoresizingMaskIntoConstraints = false
        let addRow = UIView()
        addRow.translatesAutoresizingMaskIntoConstraints = false
        addRow.addSubview(sidebarHandle)
        // Under Move and Zoom: the brushes used last.
        recentBrushButton.setImage(UIImage(systemName: "clock.arrow.circlepath",
                                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
                                   for: .normal)
        recentBrushButton.tintColor = UIColor(white: 0.62, alpha: 1)
        recentBrushButton.accessibilityLabel = "Recent brushes"
        recentBrushButton.addTarget(self, action: #selector(recentBrushesTapped), for: .touchUpInside)
        recentBrushButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            addRow.heightAnchor.constraint(equalToConstant: 28),
            sidebarHandle.centerXAnchor.constraint(equalTo: addRow.centerXAnchor),
            sidebarHandle.widthAnchor.constraint(equalToConstant: 44),
            sidebarHandle.topAnchor.constraint(equalTo: addRow.topAnchor),
            sidebarHandle.bottomAnchor.constraint(equalTo: addRow.bottomAnchor),
            grip.centerXAnchor.constraint(equalTo: sidebarHandle.centerXAnchor),
            grip.centerYAnchor.constraint(equalTo: sidebarHandle.centerYAnchor),
            recentBrushButton.widthAnchor.constraint(equalToConstant: 36),
            recentBrushButton.heightAnchor.constraint(equalToConstant: Self.recentBrushRowHeight),
            addRow.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
        ])
        let navStack = UIStackView(arrangedSubviews: [addRow, moveB, zoomB, recentBrushButton])
        navStack.axis = .vertical
        navStack.alignment = .center
        navStack.spacing = 8
        navStack.setCustomSpacing(10, after: addRow)
        navStack.translatesAutoresizingMaskIntoConstraints = false
        presetsPanel.contentView.addSubview(navStack)
        palette.contentView.addSubview(toolList)

        // The sections, one above the other, centred top to bottom in the
        // space between the top bar and the bottom of the screen. When they
        // are taller than that space, the handle slides them.
        let sidebar = UIStackView(arrangedSubviews: [palette, presetsPanel])
        sidebar.axis = .vertical
        sidebar.spacing = 8
        sidebar.alignment = .leading
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        // Clipped at the top bar's bottom edge, so what slides up goes out
        // of sight under it.
        sidebarClip.clipsToBounds = true
        sidebarClip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sidebarClip)
        sidebarClip.addSubview(sidebar)
        sidebarView = sidebar
        // The page's angle rides just above the sidebar's top, but never
        // under the top bar (over Move, if the sidebar has slid that high).
        var turnConfig = UIButton.Configuration.plain()
        turnConfig.baseForegroundColor = UIColor(white: 0.3, alpha: 1)
        turnConfig.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4)
        turnConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a
            a.font = UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
            return a
        }
        turnLabel.configuration = turnConfig
        turnLabel.accessibilityLabel = "Page angle"
        turnLabel.accessibilityHint = "Puts the page back square, at its whole size"
        turnLabel.addAction(UIAction { [weak self] _ in self?.squareUpView() }, for: .touchUpInside)
        turnLabel.isHidden = true
        turnLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(turnLabel)
        let area = UILayoutGuide()
        view.addLayoutGuide(area)
        sidebarArea = area

        // The sidebar's top: where the handle left it, or centred (see
        // layoutSidebar). Not required, so it can never pull on anything.
        let top = sidebar.topAnchor.constraint(equalTo: sidebarClip.topAnchor, constant: 12)
        top.priority = UILayoutPriority(999)
        sidebarTop = top
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            area.topAnchor.constraint(equalTo: panel.bottomAnchor, constant: 12),
            area.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -12),
            sidebarClip.topAnchor.constraint(equalTo: panel.bottomAnchor),
            sidebarClip.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            sidebarClip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            // Room for a tool picked up to grow a little.
            sidebarClip.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 12),
            sidebar.leadingAnchor.constraint(equalTo: sidebarClip.leadingAnchor),
            top,
            {
                let c = turnLabel.bottomAnchor.constraint(equalTo: palette.topAnchor, constant: -2)
                c.priority = .defaultHigh
                return c
            }(),
            turnLabel.topAnchor.constraint(greaterThanOrEqualTo: panel.bottomAnchor, constant: 2),
            turnLabel.centerXAnchor.constraint(equalTo: toolList.centerXAnchor),

            toolList.topAnchor.constraint(equalTo: palette.contentView.topAnchor, constant: 8),
            toolList.bottomAnchor.constraint(equalTo: palette.contentView.bottomAnchor, constant: -8),
            // From the screen's edge: the pictures run off it.
            toolList.leadingAnchor.constraint(equalTo: palette.contentView.leadingAnchor),
            toolList.trailingAnchor.constraint(equalTo: palette.contentView.trailingAnchor),
            toolList.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),

            presetsPanel.widthAnchor.constraint(equalTo: palette.widthAnchor),
            navStack.topAnchor.constraint(equalTo: presetsPanel.contentView.topAnchor, constant: 4),
            navStack.bottomAnchor.constraint(equalTo: presetsPanel.contentView.bottomAnchor, constant: -4),
            navStack.leadingAnchor.constraint(equalTo: presetsPanel.contentView.leadingAnchor),
            navStack.trailingAnchor.constraint(equalTo: presetsPanel.contentView.trailingAnchor),
        ])
        presets = ToolPreset.load()
        rebuildPresets()
        if let saved = UserDefaults.standard.object(forKey: Self.sidebarOffsetKey) as? Double {
            sidebarOffset = CGFloat(saved)
        }
    }

    private static func sidebarID(_ kind: ToolKind) -> String { "tool.\(kind.rawValue)" }

    /// The sidebar's buttons top to bottom, by name.
    private var sidebarOrder: [String] {
        toolColumn.arrangedSubviews.compactMap { v in sidebarButtons.first(where: { $0.value === v })?.key }
    }

    // MARK: - Sliding the sidebar

    /// Puts the sidebar's top where the handle left it (kept so the handle
    /// shows), or, before it was moved, where the tools and presets are
    /// centred in the space under the top bar.
    private func layoutSidebar() {
        guard let top = sidebarTop, let area = sidebarArea, let sidebar = sidebarView,
              sidebarClip.bounds.height > 0 else { return }
        let areaTop = area.layoutFrame.minY - sidebarClip.frame.minY
        let want: CGFloat
        if let o = sidebarOffset {
            want = clampedSidebarOffset(o)
        } else {
            // Centred; when taller than the space, from its top, but never
            // so low that the handle goes off the bottom.
            let content = sidebar.bounds.height
            want = clampedSidebarOffset(areaTop + max(0, (area.layoutFrame.height - content) / 2))
        }
        if abs(top.constant - want) > 0.5 { top.constant = want }
    }

    /// The handle stays in sight: no higher than the top bar's bottom edge
    /// (the tools above it go under the bar) and no lower than leaves it
    /// above the bottom of the presets' space.
    private func clampedSidebarOffset(_ offset: CGFloat) -> CGFloat {
        guard let sidebar = sidebarView, let area = sidebarArea, sidebarClip.bounds.height > 0 else { return offset }
        let handle = sidebarHandle.convert(sidebarHandle.bounds, to: sidebar)
        let areaBottom = area.layoutFrame.maxY - sidebarClip.frame.minY
        let lo = -handle.minY
        let hi = areaBottom - handle.maxY - 6
        return min(max(offset, lo), max(hi, lo))
    }

    @objc private func sidebarHandleDragged(_ g: UIPanGestureRecognizer) {
        guard let top = sidebarTop else { return }
        switch g.state {
        case .began:
            handleDragStart = top.constant
            endReorder()
        case .changed:
            sidebarOffset = clampedSidebarOffset(handleDragStart + g.translation(in: sidebarClip).y)
            layoutSidebar()
        case .ended, .cancelled:
            if let o = sidebarOffset { UserDefaults.standard.set(Double(o), forKey: Self.sidebarOffsetKey) }
        default:
            break
        }
    }

    @objc private func sidebarHandleDoubleTapped() {
        UserDefaults.standard.removeObject(forKey: Self.sidebarOffsetKey)
        sidebarOffset = nil
        UIView.animate(withDuration: 0.25) {
            self.layoutSidebar()
            self.view.layoutIfNeeded()
        }
    }

    /// A tool button's width; the settings tray under it is as wide.
    private static let toolButtonWidth: CGFloat = 56
    /// The sidebar's column, from the screen's edge (the page starts at
    /// twice its centre, see updateCanvasInsets).
    private static let sidebarWidth: CGFloat = 80
    /// Where a tool's tip sits from the column's right edge: the selected
    /// tool is pulled out a little further than the rest.
    private static let tipOut: CGFloat = 4
    private static let tipIn: CGFloat = 10
    /// How far the settings tray's top tucks under its tool's picture.
    private static let trayTuck: CGFloat = 12

    /// A button showing a picture (a tool, the knife), as wide as the
    /// column; its height follows the picture (see refreshToolArt).
    private func makeArtButton(label: String) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.contentInsets = .zero
        config.background.backgroundColor = .clear
        let b = UIButton(configuration: config)
        b.accessibilityLabel = label
        b.largeContentTitle = label
        b.showsLargeContentViewer = true
        b.widthAnchor.constraint(equalToConstant: Self.sidebarWidth).isActive = true
        let h = b.heightAnchor.constraint(equalToConstant: 30)
        h.isActive = true
        artHeights[ObjectIdentifier(b)] = h
        return b
    }

    /// Draws each pictured button for what it shows now: the tool's size
    /// picture whose tip is as wide as its mark (drawn a little larger or
    /// smaller to match, see ToolArt.pick), its tip in its colour (not the
    /// sponge's), turned round while its other end is in use, and pulled
    /// out when selected. Only the ones that changed are drawn again.
    private func refreshToolArt() {
        var items: [(UIButton, String, SIMD3<Float>?, Bool, Bool, CGFloat)] = []
        for kind in Self.toolOrder {
            guard let b = paletteButtons[kind], let p = prefs[kind] else { continue }
            let pick = ToolArt.pick(kind, width: markWidth(radius: p.radius))
            let on = brushActive && kind == currentTool
            let flipped = on && erasing && Self.eraseSymbols[kind] != nil
            items.append((b, ToolArt.name(kind, index: pick.index), kind == .sponge ? nil : Self.srgb(p.color),
                          flipped, on, pick.scale))
        }
        items.append((cutButton, "tool-cut", nil, false, cutMode, 1))
        items.append((rulerButton, rulerOverlay.kind.artName, nil, false, rulerOverlay.isShown, 1))
        items.append((stampButton, "tool-stamp", nil, false, stampMode, 1))
        for (b, name, color, flipped, on, scale) in items {
            let c = color.map { "\(Int(($0.x * 63).rounded())),\(Int(($0.y * 63).rounded())),\(Int(($0.z * 63).rounded()))" } ?? "-"
            let key = "\(name) \(c) \(flipped) \(on) \(Int((scale * 100).rounded()))"
            let id = ObjectIdentifier(b)
            guard artHeights[id] != nil, artDrawn[id] != key,
                  let image = ToolArt.strip(name, width: Self.sidebarWidth, tipInset: on ? Self.tipOut : Self.tipIn,
                                            color: color, flipped: flipped, scale: scale) else { continue }
            artDrawn[id] = key
            b.configuration?.image = image.withRenderingMode(.alwaysOriginal)
            artHeights[id]?.constant = image.size.height
        }
    }

    /// A brush's mark across, in points on screen (its radius is in screen
    /// pixels on an unzoomed canvas).
    private func markWidth(radius: Float) -> CGFloat {
        let scale = view.traitCollection.displayScale > 0 ? view.traitCollection.displayScale : 2
        return CGFloat(radius) * 2 / scale
    }

    /// UIColor (any colour space) -> sRGB components, 0...1.
    private static func srgb(_ c: UIColor) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD3<Float>(Float(min(max(r, 0), 1)), Float(min(max(g, 0), 1)), Float(min(max(b, 0), 1)))
    }
    private static let toolCorner: CGFloat = 10

    /// Rounds a sidebar button with a mask of its own (SidebarButton), so
    /// the corners that meet the settings tray can be squared off (see
    /// updateToolPalette); the button's own background stays square.
    private static func squareOffCorners(_ b: UIButton) {
        b.configuration?.cornerStyle = .fixed
        b.configuration?.background.cornerRadius = 0
        (b as? SidebarButton)?.corner = toolCorner
    }

    /// While one list of presets is being put in order, a touch anywhere
    /// outside it ends that: a clear layer just under the list's part of
    /// the screen catches it.
    private func reorderChanged(_ list: JiggleList, editing: Bool) {
        if editing {
            for other in allReorderLists where other !== list { other.setEditing(false) }
            var top: UIView = list
            while let s = top.superview, s !== view { top = s }
            guard top.superview === view else { return }
            let catcher = reorderCatcher ?? {
                let c = UIControl()
                c.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                c.addAction(UIAction { [weak self] _ in self?.endReorder() }, for: .touchDown)
                return c
            }()
            reorderCatcher = catcher
            catcher.frame = view.bounds
            view.insertSubview(catcher, belowSubview: top)
        } else if !allReorderLists.contains(where: { $0.isEditing }) {
            reorderCatcher?.removeFromSuperview()
        }
    }

    private func endReorder() {
        for list in allReorderLists { list.setEditing(false) }
    }

    private var allReorderLists: [JiggleList] {
        [colorPresetList, toolList] + Self.toolOrder.compactMap { presetLists[$0] }
    }

    /// One section of the left sidebar (no tray: its icons sit on the gutter).
    private func makeSidebarPanel() -> BarView {
        let p = BarView()
        p.translatesAutoresizingMaskIntoConstraints = false
        return p
    }

    /// An icon button in the sidebar, the size of a tool's.
    private func makeSidebarIcon(_ symbol: String, label: String) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol)
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 2, bottom: 6, trailing: 2)
        let b = SidebarButton(configuration: config)
        b.accessibilityLabel = label
        b.largeContentTitle = label
        b.showsLargeContentViewer = true
        b.widthAnchor.constraint(equalToConstant: 56).isActive = true
        b.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return b
    }

    // MARK: - The stamp

    /// The stamp's settings: which stamp (a small picture of it; slide to
    /// go through them) and how much ink the pad gives it.
    private func buildStampOptions() {
        stampScrub.picture = { [weak self] v in self?.stampThumbnail(forValue: v) }
        stampScrub.format = { [weak self] v in
            guard let self = self else { return "" }
            let n = StampStore.shared.ids.count
            return n == 0 ? "None" : "\(self.stampIndex(forValue: v) + 1) of \(n)"
        }
        // The picture alone, a little larger; a tap opens the Stampbox.
        stampScrub.showsTitle = false
        stampScrub.pictureSide = 44
        stampScrub.onTap = { [weak self] in self?.openStampbox() }
        stampScrub.accessibilityHint = "Slide up or down to choose a stamp. Tap to make and edit stamps."
        stampScrub.addTarget(self, action: #selector(stampScrubChanged), for: .valueChanged)
        inkScrub.value = StampStore.shared.ink
        inkScrub.accessibilityLabel = "Stamp ink"
        inkScrub.accessibilityHint = "Slide up for more ink on the stamp, down for less."
        inkScrub.addTarget(self, action: #selector(stampInkChanged), for: .valueChanged)
        NotificationCenter.default.addObserver(self, selector: #selector(stampsChanged),
                                               name: StampStore.didChange, object: nil)
        refreshStampScrub()
    }

    @objc private func stampsChanged() { refreshStampScrub() }

    private func refreshStampScrub() {
        let ids = StampStore.shared.ids
        let n = ids.count
        if n > 1 {
            let last = Float(n - 1)
            stampScrub.snap = { ($0 * last).rounded() / last }
            stampScrub.step = 1 / last
        } else {
            stampScrub.snap = { _ in 0 }
            stampScrub.step = 1
        }
        stampScrub.travel = CGFloat(max(n - 1, 1)) * 24
        let i = StampStore.shared.selected.flatMap { ids.firstIndex(of: $0) } ?? 0
        stampScrub.value = n > 1 ? Float(i) / Float(n - 1) : 0
    }

    private func stampIndex(forValue v: Float) -> Int {
        let n = StampStore.shared.ids.count
        return n > 1 ? min(max(Int((v * Float(n - 1)).rounded()), 0), n - 1) : 0
    }

    private func stampThumbnail(forValue v: Float) -> UIImage? {
        let ids = StampStore.shared.ids
        guard !ids.isEmpty else { return UIImage(systemName: "square.dashed") }
        return StampStore.shared.thumbnail(ids[stampIndex(forValue: v)])
    }

    @objc private func stampScrubChanged() {
        let ids = StampStore.shared.ids
        guard !ids.isEmpty else { return }
        let id = ids[stampIndex(forValue: stampScrub.value)]
        if id != StampStore.shared.selected { StampStore.shared.selected = id }
    }

    @objc private func stampInkChanged() {
        StampStore.shared.ink = inkScrub.value
    }

    /// The stamp's button: the first tap takes the stamp up (with no stamps
    /// yet, the Stampbox opens to make one); a tap while it is in hand
    /// folds its settings away or brings them back. A tap on the stamp's
    /// picture in its settings opens the Stampbox.
    private func stampButtonTapped() {
        if StampStore.shared.ids.isEmpty {
            openStampbox()
        } else if stampMode {
            // As a brush: its settings fold away and come back.
            optionsCollapsed.toggle()
            placeTray()
        } else {
            selectStamp()
        }
    }

    private func openStampbox() {
        let box = StampboxViewController()
        box.onUse = { [weak self] _ in self?.selectStamp() }
        present(box, animated: true)
    }

    private func selectStamp() {
        setMode(move: false, cut: false, stamp: true)
        optionsCollapsed = false
        refreshStampScrub()
        inkScrub.value = StampStore.shared.ink
        showOptions(for: nil)
        if let c = prefs[colorTarget]?.color { showColor(c) }
        updateStampSide()
        placeTray()
        updateToolPalette()
    }

    /// The stamp shows on screen as wide as it prints on the page.
    private func updateStampSide() {
        guard stampMode, let r = renderer, let cv = canvasView else { return }
        let s = cv.contentScaleFactor
        let c = CGPoint(x: cv.bounds.midX, y: cv.bounds.midY)
        let a = r.canvasPoint(fromViewPoint: c, scale: s)
        let b = r.canvasPoint(fromViewPoint: CGPoint(x: c.x + 100, y: c.y), scale: s)
        let perPoint = CGFloat(simd_length(b - a)) / 100
        guard perPoint > 0 else { return }
        stampOverlay.side = CGFloat(StampStore.printSide * r.document.scale) / perPoint
    }

    /// A tap on the stamp: it prints there, in the current colour.
    private func printStamp(at p: CGPoint, angle: CGFloat) {
        guard let r = renderer, let cv = canvasView, editsEnabled, canvasShowing, !placing,
              let id = StampStore.shared.selected, let face = StampStore.shared.face(id) else { return }
        guard r.isInsideFrame(viewPoint: p, scale: cv.contentScaleFactor) else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        let k = r.document.scale
        let c = r.canvasPoint(fromViewPoint: p, scale: cv.contentScaleFactor)
        // The screen's turn on the page.
        let x = r.canvasDirection(fromViewVector: SIMD2<Float>(1, 0))
        let color = Self.linear(prefs[colorTarget]?.color ?? .black)
        r.printStamp(StampPrint(face: face, center: c / k, side: StampStore.printSide,
                                rotation: Float(angle) + atan2(x.y, x.x), color: color,
                                ink: StampStore.shared.ink, seed: Float.random(in: 0.001..<1)))
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    /// The guide's tray, under the Ruler while a guide shows: its Type, a
    /// menu of the ruler, circle, square and curve.
    private func buildGuideTray() {
        buildSmallButton(guideTypeButton, title: nil, image: nil)
        guideTypeButton.showsMenuAsPrimaryAction = true
        guideTypeButton.accessibilityLabel = "Guide Type"
        guideTypeButton.translatesAutoresizingMaskIntoConstraints = false
        guideTray.backgroundColor = BarView.fill
        guideTray.layer.cornerRadius = Self.toolCorner
        guideTray.layer.cornerCurve = .continuous
        guideTray.overrideUserInterfaceStyle = .dark
        guideTray.addSubview(guideTypeButton)
        NSLayoutConstraint.activate([
            guideTray.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth),
            guideTypeButton.topAnchor.constraint(equalTo: guideTray.topAnchor, constant: 6 + Self.trayTuck),
            guideTypeButton.bottomAnchor.constraint(equalTo: guideTray.bottomAnchor, constant: -6),
            guideTypeButton.leadingAnchor.constraint(equalTo: guideTray.leadingAnchor, constant: 2),
            guideTypeButton.trailingAnchor.constraint(equalTo: guideTray.trailingAnchor, constant: -2),
        ])
        updateGuideType()
    }

    private func updateGuideType() {
        let kind = rulerOverlay.kind
        guideTypeButton.configuration?.title = kind.name
        guideTypeButton.configuration?.image = UIImage(systemName: kind.symbol)
        guideTypeButton.accessibilityValue = kind.name
        rulerButton.accessibilityLabel = kind.name
        guideTypeButton.menu = UIMenu(title: "Guide Type", children: GuideKind.allCases.map { k in
            UIAction(title: k.name, image: UIImage(systemName: k.symbol), state: k == kind ? .on : .off) { [weak self] _ in
                self?.rulerOverlay.setKind(k)
            }
        })
    }

    /// The sponge's own settings: a menu of outlines, and a toggle that
    /// keeps the pattern of the last press for every press after it. Each
    /// press otherwise forms a new sponge face and outline.
    private func buildSpongeOptions() {
        for b in [shapeButton, keepPatternButton] { buildSmallButton(b, title: nil, image: nil) }
        shapeButton.showsMenuAsPrimaryAction = true
        shapeButton.accessibilityLabel = "Sponge Shape"
        keepPatternButton.accessibilityLabel = "Keep Pattern"
        keepPatternButton.addAction(UIAction { [weak self] _ in self?.toggleKeepPattern() }, for: .touchUpInside)
    }

    /// A settings button: a small icon over a caption.
    private func buildSmallButton(_ b: UIButton, title: String?, image: String?) {
        var config = UIButton.Configuration.plain()
        config.imagePlacement = .top
        config.imagePadding = 2
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a
            a.font = UIFont.preferredFont(forTextStyle: .caption2)
            return a
        }
        config.titleAlignment = .center
        config.title = title
        config.image = image.flatMap { UIImage(systemName: $0) }
        b.configuration = config
    }

    /// The pencil's water-soluble toggle: a drop, checked when on.
    private func updateSolubleOption() {
        let on = prefs[.pencil]?.soluble ?? false
        solubleButton.configuration?.image = SidebarIcons.soluble(on: on)
        solubleButton.configuration?.baseForegroundColor = on ? UIColor.tintColor : UIColor.secondaryLabel
        solubleButton.accessibilityValue = on ? "On" : "Off"
    }

    private func toggleSoluble() {
        guard var p = prefs[.pencil] else { return }
        p.soluble.toggle()
        prefs[.pencil] = p
        updateSolubleOption()
        pushTool()
    }

    private func updateSpongeOptions() {
        guard let p = prefs[.sponge] else { return }
        let i = min(max(Int(p.shape.rounded()), 0), Self.spongeShapes.count - 1)
        shapeButton.configuration?.title = Self.spongeShapes[i].name
        shapeButton.configuration?.image = UIImage(systemName: Self.spongeShapes[i].symbol)
        shapeButton.accessibilityValue = Self.spongeShapes[i].name
        shapeButton.menu = UIMenu(title: "Sponge Shape", children: Self.spongeShapes.enumerated().map { j, s in
            UIAction(title: s.name, image: UIImage(systemName: s.symbol), state: j == i ? .on : .off) { [weak self] _ in
                self?.setSpongeShape(Float(j))
            }
        })
        let kept = p.keptSeed != nil
        keepPatternButton.configuration?.title = "Keep pattern"
        keepPatternButton.configuration?.image = UIImage(systemName: kept ? "pin.fill" : "pin")
        keepPatternButton.configuration?.baseForegroundColor = kept ? UIColor.tintColor : UIColor.secondaryLabel
        keepPatternButton.accessibilityValue = kept ? "On" : "Off"
    }

    private func setSpongeShape(_ shape: Float) {
        guard var p = prefs[.sponge] else { return }
        p.shape = shape
        prefs[.sponge] = p
        updateSpongeOptions()
        pushTool()
    }

    /// On: every press after this one has the last press's face and outline
    /// (a fresh one if the sponge has not been used yet). Off: new each press.
    private func toggleKeepPattern() {
        guard var p = prefs[.sponge] else { return }
        p.keptSeed = p.keptSeed == nil ? (renderer?.lastSpongeSeed ?? Float.random(in: 0..<1)) : nil
        prefs[.sponge] = p
        updateSpongeOptions()
        pushTool()
    }

    // MARK: - Presets

    /// A tool's current settings as a preset.
    private func preset(of kind: ToolKind) -> ToolPreset? {
        guard let p = prefs[kind] else { return nil }
        let sponge = kind == .sponge
        return ToolPreset(tool: kind.rawValue, radius: p.radius, load: p.load, water: p.water,
                          presence: p.presence, paintDensity: p.paintDensity,
                          color: ToolPreset.components(of: p.color),
                          shape: sponge ? p.shape : nil, patternSeed: sponge ? p.keptSeed : nil,
                          soluble: kind == .pencil ? p.soluble : nil,
                          hardness: kind == .pencil ? p.hardness : nil)
    }

    private func savePreset() {
        guard brushActive, let preset = preset(of: currentTool) else { return }
        guard !presets.contains(preset) else { return }
        presets.append(preset)
        ToolPreset.save(presets)
        rebuildPresets()
        placeTray()
    }

    /// Takes up a preset (or a recent brush): its brush with its settings,
    /// which fold away under the brush's picture, leaving its presets.
    private func applyPreset(_ preset: ToolPreset) {
        setPrefs(from: preset)
        optionsCollapsed = true
        selectTool(preset.kind)
    }

    private func setPrefs(from preset: ToolPreset) {
        let kind = preset.kind
        guard var p = prefs[kind] else { return }
        // One of the six sizes (an older preset takes the nearest).
        p.radius = BrushSize.snapped(preset.radius, kind)
        p.load = preset.load
        p.water = preset.water
        p.presence = preset.presence
        p.paintDensity = preset.paintDensity
        if kind == .sponge {
            p.shape = preset.shape ?? 0
            p.keptSeed = preset.patternSeed
        }
        if kind == .pencil {
            p.soluble = preset.soluble ?? false
            p.hardness = PencilGrade.snapped(preset.hardness ?? PencilGrade.defaultHardness)
        }
        p.color = preset.uiColor
        prefs[kind] = p
    }

    // Each tool's settings and the selected tool, kept across drawings and
    // launches; written when they have changed (checked with the autosave).
    private var savedToolSettings: ToolSettings?

    private func saveToolSettings() {
        let settings = ToolSettings(current: currentTool.rawValue,
                                    tools: Self.toolOrder.compactMap { preset(of: $0) },
                                    order: sidebarOrder)
        guard settings != savedToolSettings else { return }
        settings.save()
        savedToolSettings = settings
    }

    /// A brush's tray of presets, under its picture (see placeTray).
    private func buildPresetTray(_ kind: ToolKind) {
        let list = JiggleList(axis: .vertical, inset: UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0))
        list.stack.spacing = 4
        list.stack.alignment = .fill
        // A preset's badge goes on its picture.
        list.badgeAnchor = { $0.subviews.first ?? $0 }
        list.onMove = { [weak self] from, to in
            guard let self = self, let shown = self.shownPresets[kind], from < shown.count, to < shown.count else { return }
            self.presets.insert(self.presets.remove(at: shown[from]), at: shown[to])
            ToolPreset.save(self.presets)
            self.rebuildPresets()
        }
        list.onDelete = { [weak self] i in
            guard let self = self, let shown = self.shownPresets[kind], i < shown.count else { return }
            self.presets.remove(at: shown[i])
            ToolPreset.save(self.presets)
            self.rebuildPresets()
            self.placeTray()
        }
        list.onEditingChanged = { [weak self, weak list] on in
            guard let self = self, let list = list else { return }
            self.reorderChanged(list, editing: on)
        }
        let stack = UIStackView(arrangedSubviews: [list])
        stack.axis = .vertical
        stack.layoutMargins = UIEdgeInsets(top: 2 + Self.trayTuck, left: 0, bottom: 4, right: 0)
        stack.isLayoutMarginsRelativeArrangement = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        let tray = UIView()
        tray.backgroundColor = BarView.fill
        tray.layer.cornerRadius = Self.toolCorner
        tray.layer.cornerCurve = .continuous
        tray.overrideUserInterfaceStyle = .dark
        // The presets' pictures run off its left edge, cut by it.
        tray.clipsToBounds = true
        tray.addSubview(stack)
        NSLayoutConstraint.activate([
            tray.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth),
            stack.topAnchor.constraint(equalTo: tray.topAnchor),
            stack.bottomAnchor.constraint(equalTo: tray.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: tray.leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: tray.trailingAnchor, constant: -2),
        ])
        presetLists[kind] = list
        presetTrays[kind] = tray
        presetStacks[kind] = stack
    }

    /// Each brush's presets, in its tray under its picture: each is the
    /// brush's picture as it would look with those settings (the size
    /// whose tip is as wide as its mark, the tip in its colour), its tip
    /// at the tray's right and the rest cut by the tray's left edge.
    private func rebuildPresets() {
        let width = Self.toolButtonWidth - 4
        for kind in Self.toolOrder {
            let shown = presets.indices.filter { presets[$0].kind == kind }
            shownPresets[kind] = shown
            let rows: [UIView] = shown.map { i in
                let preset = presets[i]
                var config = UIButton.Configuration.plain()
                let pick = ToolArt.pick(kind, width: markWidth(radius: preset.radius), reach: width)
                let c = preset.color + [0, 0, 0]
                config.image = ToolArt.strip(ToolArt.name(kind, index: pick.index), width: width, tipInset: 3,
                                             color: kind == .sponge ? nil : SIMD3<Float>(c[0], c[1], c[2]),
                                             flipped: false, scale: pick.scale)?
                    .withRenderingMode(.alwaysOriginal)
                config.contentInsets = .zero
                config.background.backgroundColor = .clear
                let height = min(config.image?.size.height ?? 30, 44)
                let b = UIButton(configuration: config)
                b.clipsToBounds = true
                b.accessibilityLabel = "\(Self.toolNames[kind] ?? "Tool") preset, size \(BrushSize.name(ofRadius: preset.radius, kind))"
                b.accessibilityHint = "Hold to put the presets in order or delete them."
                b.addAction(UIAction { [weak self] _ in self?.applyPreset(preset) }, for: .touchUpInside)
                let row = UIView()
                b.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(b)
                NSLayoutConstraint.activate([
                    b.topAnchor.constraint(equalTo: row.topAnchor),
                    b.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                    b.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                    b.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                    b.heightAnchor.constraint(equalToConstant: height),
                ])
                return row
            }
            presetLists[kind]?.setItems(rows)
        }
        // Centred anew for the trays' heights (see layoutSidebar).
        view.setNeedsLayout()
    }

    // MARK: - Saved colours

    /// Saves the colour now in the well (the eyedropper's target tool's
    /// colour while the sponge is selected), once.
    private func saveColorPreset() {
        guard let c = prefs[colorTarget]?.color else { return }
        let rgb = ToolPreset.components(of: c)
        guard !colorPresets.contains(where: { Self.sameColor($0, rgb) }) else { return }
        colorPresets.append(rgb)
        if colorPresets.count > Self.maxColorPresets { colorPresets.removeFirst(colorPresets.count - Self.maxColorPresets) }
        ColorPresets.save(colorPresets)
        rebuildColorPresets()
    }

    /// The groups menu: a row per saved group (choosing one puts its
    /// colours in place of the saved colours), Delete Group, and Save
    /// Group at the bottom.
    private func colorGroupItems() -> [UIMenuElement] {
        var items: [UIMenuElement] = []
        let groups = colorGroups.enumerated().map { i, g in
            UIAction(title: g.name, image: ColorGroups.swatch(g.colors)) { [weak self] _ in
                self?.useColorGroup(at: i)
            }
        }
        if !groups.isEmpty {
            items.append(UIMenu(title: "", options: .displayInline, children: groups))
            let deletes = colorGroups.enumerated().map { i, g in
                UIAction(title: g.name, image: ColorGroups.swatch(g.colors), attributes: .destructive) { [weak self] _ in
                    guard let self = self, i < self.colorGroups.count else { return }
                    self.colorGroups.remove(at: i)
                    ColorGroups.save(self.colorGroups)
                }
            }
            items.append(UIMenu(title: "Delete Group", image: UIImage(systemName: "trash"), children: deletes))
        }
        let save = UIAction(title: "Save Group", image: UIImage(systemName: "plus"),
                            attributes: colorPresets.isEmpty ? .disabled : []) { [weak self] _ in
            self?.askSaveColorGroup()
        }
        let clear = UIAction(title: "Clear Palette", image: UIImage(systemName: "xmark.circle"),
                             attributes: colorPresets.isEmpty ? [.disabled, .destructive] : .destructive) { [weak self] _ in
            self?.askClearPalette()
        }
        items.append(UIMenu(title: "", options: .displayInline, children: [save, clear]))
        return items
    }

    /// Clear Palette: after asking, the saved colours all go (saved groups
    /// stay, and one can bring them back).
    private func askClearPalette() {
        guard !colorPresets.isEmpty, presentedViewController == nil else { return }
        let n = colorPresets.count
        let alert = UIAlertController(title: "Clear Palette?",
                                      message: "Removes the \(n) saved colour\(n == 1 ? "" : "s"). Saved groups are kept.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Clear", style: .destructive) { [weak self] _ in
            guard let self = self else { return }
            self.endReorder()
            self.colorPresets = []
            ColorPresets.save(self.colorPresets)
            self.rebuildColorPresets()
        })
        present(alert, animated: true)
    }

    private func useColorGroup(at i: Int) {
        guard i < colorGroups.count else { return }
        endReorder()
        colorPresets = Array(colorGroups[i].colors.prefix(Self.maxColorPresets))
        ColorPresets.save(colorPresets)
        rebuildColorPresets()
    }

    /// Save Group: names the saved colours as they are now and keeps them
    /// as a group (a name already in use is replaced).
    private func askSaveColorGroup() {
        guard !colorPresets.isEmpty, presentedViewController == nil else { return }
        let alert = UIAlertController(title: "Save Group", message: "Saves the colours as they are now.",
                                      preferredStyle: .alert)
        let fallback = "Group \(colorGroups.count + 1)"
        alert.addTextField { field in
            field.placeholder = fallback
            field.text = fallback
            field.clearButtonMode = .whileEditing
            field.autocapitalizationType = .words
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
            guard let self = self else { return }
            let typed = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = typed.isEmpty ? fallback : typed
            let group = ColorGroup(name: name, colors: self.colorPresets)
            if let at = self.colorGroups.firstIndex(where: { $0.name == name }) {
                self.colorGroups[at] = group
            } else {
                self.colorGroups.append(group)
            }
            ColorGroups.save(self.colorGroups)
        })
        present(alert, animated: true)
    }

    private static func sameColor(_ a: [Float], _ b: [Float]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 0.5 / 255 }
    }

    private func applyColorPreset(_ rgb: [Float]) {
        applyColor(ColorPresets.uiColor(rgb))
    }

    /// The colour for the current tool (the last colour tool's, for the
    /// sponge), as a saved colour gives it.
    private func applyColor(_ c: UIColor) {
        let target = colorTarget
        guard var p = prefs[target] else { return }
        p.color = c
        prefs[target] = p
        if target == currentTool { showColor(c) }
        pushTool()
    }

    /// A chip per saved colour, oldest first.
    private func rebuildColorPresets() {
        let chips: [UIView] = colorPresets.enumerated().map { i, rgb in
            let b = UIButton(type: .custom)
            b.backgroundColor = ColorPresets.uiColor(rgb)
            b.layer.cornerRadius = Self.colorChip / 2
            b.layer.borderWidth = 1
            b.layer.borderColor = UIColor(white: 1, alpha: 0.35).cgColor
            b.accessibilityLabel = "Saved colour \(i + 1)"
            b.accessibilityHint = "Hold to put the colours in order or delete them."
            b.addAction(UIAction { [weak self] _ in self?.applyColorPreset(rgb) }, for: .touchUpInside)
            b.widthAnchor.constraint(equalToConstant: Self.colorChip).isActive = true
            b.heightAnchor.constraint(equalToConstant: Self.colorChip).isActive = true
            return b
        }
        colorPresetList.setItems(chips)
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
        erasing = false
        if kind != .sponge { lastColorTool = kind }
        setMode(move: false, cut: false)
        rebuildPresets()
        placeTray()
        updateToolPalette()
        guard let p = prefs[kind] else { return }
        sizeScrub.value = BrushSize.value(ofRadius: p.radius, kind)
        loadScrub.title = kind == .oil ? "Paint" : kind == .sponge ? "Absorb" : "Load"
        loadScrub.value = p.load
        waterScrub.value = p.water
        presenceScrub.value = p.presence
        densityScrub.value = p.paintDensity
        gradeScrub.value = p.hardness
        showColor(p.color)
        showOptions(for: kind)
        pushTool()
    }

    /// The settings the tray shows: the brush's (nil: the stamp's).
    private func showOptions(for kind: ToolKind?) {
        let brush = kind != nil
        sizeScrub.isHidden = !brush
        gradeScrub.isHidden = kind != .pencil
        loadScrub.isHidden = !brush || kind == .pencil
        waterScrub.isHidden = kind != .ink
        presenceScrub.isHidden = kind != .ink
        densityScrub.title = kind == .sponge ? "Softness" : "Density"
        densityScrub.isHidden = kind != .oil && kind != .sponge
        shapeButton.isHidden = kind != .sponge
        keepPatternButton.isHidden = kind != .sponge
        updateSpongeOptions()
        solubleButton.isHidden = kind != .pencil
        updateSolubleOption()
        dryTimeScrub.isHidden = kind != .ink
        dryButton.isHidden = kind != .ink
        stampScrub.isHidden = brush
        inkScrub.isHidden = brush
        addPresetButton.isHidden = !brush
        // The sponge has no colour; the colour stays in place, dimmed.
        let colourless = kind == .sponge
        for c in [colorWell, colorStrip, saturationScrub] as [UIControl] {
            c.isEnabled = !colourless
            c.alpha = colourless ? 0.35 : 1
        }
    }

    /// The move tool: the brush stays selected underneath, its settings
    /// put away until a brush is chosen again.
    private func selectMove() {
        setMode(move: true, cut: false)
        placeTray()
        updateToolPalette()
    }

    /// The scissors: as Move, the brush stays selected underneath.
    private func selectCut() {
        setMode(move: false, cut: true)
        placeTray()
        updateToolPalette()
    }

    /// A tool's button: another tool is selected with its settings showing;
    /// the selected one folds its settings away or brings them back (its
    /// presets stay).
    private func toolButtonTapped(_ kind: ToolKind) {
        if kind == currentTool && brushActive {
            optionsCollapsed.toggle()
            placeTray()
            updateToolPalette()
            return
        }
        optionsCollapsed = false
        selectTool(kind)
    }

    /// The selected tool's settings sit in a tray joined to its picture
    /// (unless they are folded away, Move or Cut is in use, or the tools
    /// are being put in order). Each brush's presets sit in a tray of their
    /// own under its picture, whatever tool is in use; the selected
    /// brush's join the foot of its settings. The guide's tray (its Type)
    /// sits under the Ruler while a guide shows. (The trays come out first:
    /// they may sit above their buttons.)
    private func placeTray() {
        view.setNeedsLayout()
        toolTray.removeFromSuperview()
        guideTray.removeFromSuperview()
        for t in presetTrays.values { t.removeFromSuperview() }
        for b in sidebarButtons.values { toolColumn.setCustomSpacing(UIStackView.spacingUseDefault, after: b) }
        let allCorners: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        toolTray.layer.maskedCorners = allCorners
        toolTrayStack.layoutMargins.bottom = 6
        addPresetButton.isEnabled = brushActive
        guard !toolList.isEditing else { return }
        if rulerOverlay.isShown, let at = toolColumn.arrangedSubviews.firstIndex(of: rulerButton) {
            toolColumn.insertArrangedSubview(guideTray, at: at + 1)
            toolColumn.setCustomSpacing(-Self.trayTuck, after: rulerButton)
            toolColumn.sendSubviewToBack(guideTray)
        }
        let owner: UIButton?
        if stampMode {
            owner = optionsCollapsed ? nil : stampButton
        } else if brushActive && !optionsCollapsed {
            owner = paletteButtons[currentTool]
        } else {
            owner = nil
        }
        if let b = owner, let at = toolColumn.arrangedSubviews.firstIndex(of: b) {
            toolColumn.insertArrangedSubview(toolTray, at: at + 1)
            // Its top behind the tool's picture.
            toolColumn.setCustomSpacing(-Self.trayTuck, after: b)
            toolColumn.setCustomSpacing(UIStackView.spacingUseDefault, after: toolTray)
            toolColumn.sendSubviewToBack(toolTray)
        }
        for kind in Self.toolOrder {
            guard let tray = presetTrays[kind], let stack = presetStacks[kind], let b = paletteButtons[kind],
                  !(shownPresets[kind] ?? []).isEmpty else { continue }
            if owner === b, let at = toolColumn.arrangedSubviews.firstIndex(of: toolTray) {
                // At the foot of the settings, as one tray.
                toolColumn.insertArrangedSubview(tray, at: at + 1)
                toolColumn.setCustomSpacing(0, after: toolTray)
                toolTray.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
                tray.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
                toolTrayStack.layoutMargins.bottom = 0
                stack.layoutMargins.top = 2
            } else if let at = toolColumn.arrangedSubviews.firstIndex(of: b) {
                // Its top behind the tool's picture.
                toolColumn.insertArrangedSubview(tray, at: at + 1)
                toolColumn.setCustomSpacing(-Self.trayTuck, after: b)
                tray.layer.maskedCorners = allCorners
                stack.layoutMargins.top = 2 + Self.trayTuck
                toolColumn.sendSubviewToBack(tray)
            }
        }
    }

    /// A piece still floating is placed before the tool changes.
    private func setMode(move: Bool, cut: Bool, stamp: Bool = false) {
        finishPlacing(apply: true)
        moveMode = move
        cutMode = cut
        stampMode = stamp
        canvasView?.moveMode = move
        canvasView?.cutMode = cut
        // The stamp takes the Pencil: it moves and prints the stamp.
        canvasView?.stampMode = stamp
        stampOverlay.setActive(stamp)
        // With the move or cut tool one finger drags or cuts, so only two
        // slide the page.
        panGesture?.minimumNumberOfTouches = move || cut ? 2 : 1
    }

    // MARK: - Pieces (the scissors, pasted and dropped images)

    /// The scissors' outline lifted: cut out what it holds and float it.
    private func cut(_ outline: [CGPoint]) {
        guard let r = renderer, let cv = canvasView, editsEnabled, canvasShowing, !placing else {
            canvasView?.clearLasso()
            return
        }
        r.beginLift(viewOutline: outline, scale: cv.contentScaleFactor) { [weak self] found in
            guard let self = self else { return }
            self.canvasView?.clearLasso()
            if found {
                self.startPlacing()
            } else {
                // Nothing there to cut.
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        }
    }

    /// Floats an image (the clipboard's when nil) to be placed, centred on
    /// `point` (canvas view points) when given.
    private func placeImage(_ image: UIImage? = nil, at point: CGPoint? = nil) {
        guard let r = renderer, let cv = canvasView, editsEnabled, canvasShowing, presentedViewController == nil,
              !cv.isDrawing, !r.isRedrawing else { return }
        guard let picture = image ?? UIPasteboard.general.image, let cg = Self.uprightImage(picture) else { return }
        finishPlacing(apply: true)
        guard r.beginImage(cg, atViewPoint: point, scale: cv.contentScaleFactor) else {
            showMessage("Can't Place Image", "This image could not be read.")
            return
        }
        startPlacing()
    }

    private func startPlacing() {
        guard let r = renderer, r.isPlacing, r.pieceIsReady else { return }
        placing = true
        updateCanvasGestures()
        guideOverlay.closePanel()
        pieceOverlay.reset()
        pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: false, guide: r.pieceIsGuide)
        pieceOverlay.isHidden = false
        pieceOverlay.refresh()
    }

    /// The canvas's finger gestures: none while a piece floats (its frame
    /// takes the touches), and no pan or turn while the ruler shows.
    private func updateCanvasGestures() {
        for g in canvasGestures {
            g.isEnabled = !placing && !(rulerOverlay.isShown && zoomGestures.contains(where: { $0 === g }))
        }
        rulerOverlay.gesturesAllowed = !placing
    }

    /// Copy: the cut marks go back and a copy floats in the frame.
    private func copyPiece() {
        guard let r = renderer, placing, !r.isTearing else { return }
        r.copyPiece()
        pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: false, guide: r.pieceIsGuide)
    }

    /// Cut: a picture of the cut marks as they float (torn and recoloured,
    /// without their copies) goes on the clipboard, where Paste Image
    /// finds it, and the marks come off the page (one step Undo takes
    /// back; after Copy, the copy goes and the original stays).
    private func cutPiece() {
        guard let r = renderer, placing, !r.isTearing, r.pieceIsCut, !r.pieceIsGuide else { return }
        pieceOverlay.isUserInteractionEnabled = false
        r.cutPiece { [weak self] picture in
            guard let self = self else { return }
            self.pieceOverlay.isUserInteractionEnabled = true
            guard let picture = picture else {
                self.showMessage("Can't Cut", "A picture of these marks could not be made.")
                return
            }
            UIPasteboard.general.image = UIImage(cgImage: picture)
            self.pieceEnded()
        }
    }

    /// Tear: the handles go and the Pencil (or a finger) tears the piece;
    /// Finish Tearing brings them back, the piece torn.
    private func toggleTearing() {
        guard let r = renderer, placing else { return }
        if r.isTearing { r.endTearing() } else { r.beginTearing() }
        pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: r.isTearing, guide: r.pieceIsGuide)
    }

    /// Remove: the cut marks come off the page (after Copy, the copy goes).
    /// For the guide taken up to be moved, Delete Guide, once confirmed.
    private func removePiece() {
        guard let r = renderer, placing else { return }
        if r.pieceIsGuide {
            let alert = UIAlertController(title: "Delete Guide?",
                                          message: "The guide goes without being placed on the drawing.",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
                guard let self = self, let r = self.renderer, self.placing, r.pieceIsGuide else { return }
                r.cancelPiece()
                self.pieceEnded()
            })
            present(alert, animated: true)
            return
        }
        r.removePiece()
        pieceEnded()
    }

    /// Place, or for the guide taken up to be moved, Release Guide.
    private func placeTapped() {
        guard let r = renderer, placing, !r.isTearing else { return }
        if r.pieceIsGuide {
            r.releaseFloatingGuide()
            pieceEnded()
        } else {
            finishPlacing(apply: true)
        }
    }

    /// Places the floating piece (`apply`) or drops it. The guide, taken up
    /// to be moved, is held as the guide again either way.
    private func finishPlacing(apply: Bool) {
        if let r = renderer, r.isPlacing {
            if r.pieceIsGuide {
                r.makeGuide { _ in }
            } else if apply {
                r.commitPiece()
            } else {
                r.cancelPiece()
            }
        }
        pieceEnded()
    }

    /// Create Guide (Done, for the guide taken up to be moved): the floating
    /// piece becomes the guide. Cut marks go back and a picture of them is
    /// made first, so the frame waits for it.
    private func createGuide() {
        guard let r = renderer, placing, !r.isTearing else { return }
        pieceOverlay.isUserInteractionEnabled = false
        r.makeGuide { [weak self] made in
            guard let self = self else { return }
            self.pieceOverlay.isUserInteractionEnabled = true
            if made {
                self.pieceEnded()
                self.guideOverlay.refresh()
            } else if self.renderer?.isPlacing == true {
                self.showMessage("Can't Make Guide", "These marks could not be made into a guide.")
            } else {
                self.pieceEnded()
            }
        }
    }

    /// Edit Guide: the guide floats in the frame again, to be moved, turned,
    /// scaled or torn.
    private func editGuide() {
        guard let r = renderer, let cv = canvasView, editsEnabled, canvasShowing, presentedViewController == nil,
              !cv.isDrawing, !r.isRedrawing else { return }
        finishPlacing(apply: true)
        guard r.editGuide() else { return }
        startPlacing()
    }

    /// The piece is down (or dropped): the frame goes and the canvas's
    /// gestures come back.
    private func pieceEnded() {
        guard placing else { return }
        placing = false
        updateCanvasGestures()
        pieceOverlay.update(cut: false, copied: false, tearing: false)
        pieceOverlay.isHidden = true
        pieceOverlay.isUserInteractionEnabled = true
    }

    /// The canvas is on screen (the grid of drawings is not over it).
    private var canvasShowing: Bool { browser.map { $0.view.isHidden } ?? true }

    /// The image as its pixels stand upright, at most 4096 pixels across
    /// (the renderer scales it down further to suit the canvas).
    private static func uprightImage(_ image: UIImage) -> CGImage? {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        guard w >= 1, h >= 1 else { return nil }
        if image.imageOrientation == .up, let cg = image.cgImage { return cg }
        let k = min(1, 4096 / max(w, h))
        let size = CGSize(width: (w * k).rounded(), height: (h * k).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    override var canBecomeFirstResponder: Bool { true }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return editsEnabled && canvasShowing && UIPasteboard.general.hasImages
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        placeImage()
    }

    override var keyCommands: [UIKeyCommand]? {
        // Command-Z undoes and Command-Shift-Z redoes, on the canvas and
        // while a piece floats.
        let undo = UIKeyCommand(input: "z", modifierFlags: .command, action: #selector(undoKey))
        undo.discoverabilityTitle = "Undo"
        let redo = UIKeyCommand(input: "z", modifierFlags: [.command, .shift], action: #selector(redoKey))
        redo.discoverabilityTitle = "Redo"
        guard placing else {
            guard canvasShowing, presentedViewController == nil else { return super.keyCommands }
            return (super.keyCommands ?? []) + [undo, redo]
        }
        let place = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(placeKey))
        place.discoverabilityTitle = "Place"
        let cancel = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(cancelKey))
        cancel.discoverabilityTitle = "Cancel"
        guard renderer?.pieceIsCut == true else { return [place, cancel, undo, redo] }
        // Cut marks: Delete removes them, Command-D copies them.
        let remove = UIKeyCommand(input: "\u{8}", modifierFlags: [], action: #selector(removeKey))
        remove.discoverabilityTitle = "Remove"
        let copy = UIKeyCommand(input: "d", modifierFlags: .command, action: #selector(copyKey))
        copy.discoverabilityTitle = "Copy"
        let cut = UIKeyCommand(input: "x", modifierFlags: .command, action: #selector(cutKey))
        cut.discoverabilityTitle = "Cut"
        return [place, cancel, undo, redo, copy, cut, remove]
    }

    @objc private func undoKey() {
        guard placing || (editsEnabled && canvasView?.isDrawing != true) else { return }
        undoTapped()
    }
    @objc private func redoKey() {
        guard placing || (editsEnabled && canvasView?.isDrawing != true) else { return }
        redoTapped()
    }

    @objc private func placeKey() { finishPlacing(apply: true) }
    @objc private func cancelKey() { finishPlacing(apply: false) }
    @objc private func removeKey() { removePiece() }
    @objc private func copyKey() { copyPiece() }
    @objc private func cutKey() { cutPiece() }

    private func pushTool() {
        guard let p = prefs[currentTool] else { return }
        var t = ToolState(kind: currentTool, radius: p.radius, load: p.load, water: p.water,
                          presence: p.presence, paintDensity: p.paintDensity,
                          color: Self.linear(p.color), shape: p.shape,
                          soluble: currentTool == .pencil && p.soluble,
                          erase: erasing && Self.eraseSymbols[currentTool] != nil,
                          hardness: currentTool == .pencil ? p.hardness : nil)
        t.keptSeed = currentTool == .sponge ? p.keptSeed : nil
        renderer?.tool = t
        // The mixing tray takes ink, oil and the sponge, always at the same
        // size and load; not the pencil or a tool's other end.
        if currentTool == .pencil || t.erase {
            mixingTray?.setTool(nil)
        } else {
            // 120 px across on the tray's canvas.
            var tray = t
            tray.radius = 60
            tray.load = 0.4
            if currentTool == .ink {
                // Ink at full load and as liquid as the most water gives,
                // still full strength there (the tray's ink is neat).
                tray.load = 1
                tray.water = 1
            }
            mixingTray?.setTool(tray)
        }
        mixingTray?.renderer.mixes = (currentTool == .ink || currentTool == .oil) && !t.erase
        // The tool's picture follows its size and colour.
        refreshToolArt()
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
        let buttons: [(ToolKind?, UIButton)] = paletteButtons.map { ($0.key, $0.value) } +
            [(nil, moveButton), (nil, cutButton), (nil, stampButton)]
        rulerButton.accessibilityTraits = rulerOverlay.isShown ? [.button, .selected] : .button
        for (kind, b) in buttons {
            let on = b === moveButton ? moveMode : b === cutButton ? cutMode : b === stampButton ? stampMode
                : (brushActive && kind == currentTool)
            b.accessibilityTraits = on ? [.button, .selected] : .button
            if b === moveButton {
                // Move has no picture: its icon on a blue fill, rounded by
                // its mask (SidebarButton).
                var config = b.configuration
                config?.background.backgroundColor = .clear
                config?.baseForegroundColor = on ? UIColor.white : UIColor.label
                b.configuration = config
                b.backgroundColor = on ? UIColor.tintColor : UIColor.clear
            }
            if let kind {
                // The selected tool's picture turns round while its other
                // end is in use (see refreshToolArt).
                let reversed = erasing && kind == currentTool && Self.eraseSymbols[kind] != nil
                b.accessibilityLabel = reversed ? Self.eraseNames[kind] : Self.toolNames[kind]
                b.largeContentTitle = b.accessibilityLabel
            }
        }
        refreshToolArt()
    }

    /// The double tap on the Pencil: switch the current tool between its
    /// drawing end and its eraser (or solvent). Taps while drawing, in the
    /// move tool or with a tool that has no other end are ignored, as is
    /// the double tap when the system setting says to ignore it.
    fileprivate func pencilDoubleTapped() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPencilTap > 0.2 else { return }   // one tap, reported twice
        lastPencilTap = now
        guard UIPencilInteraction.preferredTapAction != .ignore,
              brushActive, Self.eraseSymbols[currentTool] != nil else { return }
        erasing.toggle()
        updateToolPalette()
        pushTool()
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
    private func surfaceChanged(_ next: SurfaceKind) {
        guard next != currentSurface else { return }
        currentSurface = next
        renderer?.setSurface(next)
        updateDryTimeControl()
    }

    @objc private func sizeChanged() {
        guard var p = prefs[currentTool] else { return }
        p.radius = BrushSize.radius(ofIndex: BrushSize.index(ofValue: sizeScrub.value), currentTool)
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func loadChanged() {
        guard var p = prefs[currentTool] else { return }
        p.load = loadScrub.value
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func presenceChanged() {
        guard var p = prefs[currentTool] else { return }
        p.presence = presenceScrub.value
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func densityChanged() {
        guard var p = prefs[currentTool] else { return }
        p.paintDensity = densityScrub.value
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func gradeChanged() {
        guard var p = prefs[currentTool], currentTool == .pencil else { return }
        p.hardness = PencilGrade.snapped(gradeScrub.value)
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func waterChanged() {
        guard var p = prefs[currentTool] else { return }
        p.water = waterScrub.value
        prefs[currentTool] = p
        pushTool()
    }

    /// The wheel (from the dot) picked a colour.
    @objc private func colorChanged() {
        guard var p = prefs[currentTool], let c = colorWell.selectedColor else { return }
        p.color = c
        prefs[currentTool] = p
        showColor(c)
        pushTool()
    }

    /// Shows a colour in the dot, the strip and the saturation. A grey
    /// (or black or white) keeps the strip's hue, and black or white its
    /// saturation, so sliding back out of them returns to the same hue.
    private func showColor(_ c: UIColor) {
        colorWell.selectedColor = c
        let hsl = HueLightnessStrip.hsl(of: c)
        if hsl.l > 0.002 && hsl.l < 0.998 {
            if hsl.s > 0.002 { colorStrip.hue = hsl.h }
            saturationScrub.value = Float(hsl.s)
        }
        colorStrip.lightness = hsl.l
        colorStrip.saturation = CGFloat(saturationScrub.value)
    }

    /// The strip's hue and lightness at the saturation beside it.
    private var stripColor: UIColor {
        HueLightnessStrip.color(h: colorStrip.hue, s: CGFloat(saturationScrub.value), l: colorStrip.lightness)
    }

    @objc private func stripChanged() { setToolColor(stripColor) }

    @objc private func saturationChanged() {
        colorStrip.saturation = CGFloat(saturationScrub.value)
        setToolColor(stripColor)
    }

    private func setToolColor(_ c: UIColor) {
        guard currentTool != .sponge, var p = prefs[currentTool] else { return }
        p.color = c
        prefs[currentTool] = p
        colorWell.selectedColor = c
        pushTool()
    }

    // MARK: - Dry time

    private func dryTime(forSlider v: Float) -> Float {
        let lo = Self.dryTimeRange.lowerBound, hi = Self.dryTimeRange.upperBound
        let s = lo * Float(pow(Double(hi / lo), Double(v)))
        return s < 10 ? (s * 2).rounded() / 2 : s.rounded()
    }

    private func sliderValue(forDryTime s: Float) -> Float {
        let lo = Self.dryTimeRange.lowerBound, hi = Self.dryTimeRange.upperBound
        return Float(log(Double(min(max(s, lo), hi) / lo)) / log(Double(hi / lo)))
    }

    private func dryTimeText(_ s: Float) -> String {
        if s < 10 { return String(format: "%g s", (s * 2).rounded() / 2) }
        if s < 60 { return String(format: "%.0f s", s) }
        let whole = Int(s.rounded())
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    /// Shows the document's dry time (the paper's natural one until set).
    private func updateDryTimeControl() {
        let s = renderer?.latestDocument.currentDryTime ?? Renderer.naturalDryTime(paper: currentSurface.texture)
        dryTimeScrub.value = sliderValue(forDryTime: s)
    }

    /// The new dry time applies once the finger lifts.
    @objc private func dryTimeChanged() {
        guard let r = renderer else { return }
        let s = dryTime(forSlider: dryTimeScrub.value)
        let now = r.document.currentDryTime ?? Renderer.naturalDryTime(paper: currentSurface.texture)
        if abs(s - now) > 0.01 { r.setDryTime(s) }
        updateDryTimeControl()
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
        let doc = r.latestDocument
        let size = doc.canvasSize
        let notebook = currentNotebook
        let page = notebook != nil
        canvasLabel.text = "Now \(size.width) × \(size.height) px. A scale starts a new, blank canvas."
        if page {
            canvasDiagram.dpi = notebook?.dpi
            canvasDiagram.canvas = size
        }
        if scaleControl.isHidden != page || canvasDiagram.isHidden == page {
            scaleControl.isHidden = page
            canvasLabel.isHidden = page
            canvasDiagram.isHidden = !page
            canvasSettings?.fitContent()
        }
        let base = doc.size
        for (i, s) in Self.scales.enumerated() {
            let c = StrokeDocument.canvasSize(size: base, scale: s)
            scaleControl.setEnabled(canvasFits(width: c.width, height: c.height), forSegmentAt: i)
        }
        if let i = Self.scales.firstIndex(where: { abs($0 - doc.scale) < 0.001 }), doc.size == base {
            scaleControl.selectedSegmentIndex = i
        } else {
            scaleControl.selectedSegmentIndex = UISegmentedControl.noSegment
        }
        let busy = !progressBar.isHidden
        scaleControl.isEnabled = !busy && !page && currentStack == nil
        browser?.refresh()
    }

    private func afterLoad() {
        squareUpIfNewItem()
        currentSurface = renderer.flatMap { SurfaceKind(rawValue: $0.latestDocument.currentSurface) } ?? .flat
        paperControls.show(currentSurface)
        updateCanvasControls()
        updateDryTimeControl()
        renderer?.showsFold = currentNotebook != nil
        updateCanvasInsets()
        refreshPageStrip()
        refreshLayersButton()
        applyLayers()
    }

    /// Redraw progress from the renderer. While a drawing opens, reading
    /// it is the first tenth of the bar and redrawing its strokes the rest.
    private func redrawProgress(_ p: Double?) {
        showBusy(p.map { opening ? 0.1 + 0.9 * $0 : $0 }, opening ? "Opening" : "Redrawing")
        if let p = p, afterOpen != nil { browser?.setBusy(String(format: "Preparing export %.0f%%", (0.1 + 0.9 * p) * 100)) }
        if p == nil {
            let wasOpening = opening
            opening = false
            updateCanvasControls()
            if wasOpening { finishOpen() }
        }
    }

    private func showBusy(_ p: Double?, _ verb: String) {
        let busy = p != nil
        if busy { finishPlacing(apply: true) }
        for b in editButtons { b.isEnabled = !busy }
        editsEnabled = !busy
        dryTimeScrub.isEnabled = !busy
        scaleControl.isEnabled = !busy
        paperControls.isEnabled = !busy
        progressLabel.text = p.map { String(format: "\(verb) %.0f%%", $0 * 100) }
        progressBar.isHidden = !busy
        if let p = p { progressBar.setProgress(Float(p), animated: false) }
        // A page opened from its thumbnail shows its progress under it.
        if !busy { stripOpening = nil }
        if let id = stripOpening, let p = p {
            stripProgress = p
            stripBars[id]?.isHidden = false
            stripBars[id]?.progress = CGFloat(p)
        } else {
            for b in stripBars.values { b.isHidden = true }
        }
        progressStack?.isHidden = stripOpening != nil
        layersButton.isEnabled = !busy
        if revealOnOpen, let p = p { browser?.setLoadingProgress(p) }
        pageStrip.isUserInteractionEnabled = !busy
        applyPageLimits()
    }

    /// A document that takes the current one's place (a new scale or a
    /// crop) keeps its file.
    private func replaceCurrentDocument(with doc: StrokeDocument) {
        guard let r = renderer else { return }
        doc.id = r.document.id
        doc.name = r.document.name
    }

    // MARK: - Documents

    @objc private func documentsTapped() {
        guard presentedViewController == nil, !opening else { return }
        finishPlacing(apply: true)
        showBrowser(animated: true)
    }

    /// Shows the grid of drawings over the canvas, with the current one as
    /// it is now.
    private func showBrowser(animated: Bool) {
        endReorder()
        mixingTray?.putAway()
        finishPlacing(apply: true)
        autosave(force: true)
        // A layer's picture is brought up to date, for the desk's exports.
        refreshLayerPicture { [weak self] in self?.browser?.refresh() }
        let b: DocumentBrowserViewController
        if let existing = browser {
            b = existing
        } else {
            b = DocumentBrowserViewController(library: library) { [weak self] in
                guard let self = self, let r = self.renderer, self.library.contains(r.latestDocument.id) else { return nil }
                // A layer stands for its scrap on the desk.
                return self.library.stack(ofLayer: r.latestDocument.id)?.id ?? r.latestDocument.id
            }
            b.onOpen = { [weak self] id in self?.browserOpen(id) }
            b.onOpenNotebook = { [weak self] id in self?.openNotebook(id) }
            b.onNew = { [weak self] notebook in self?.askNew(notebook: notebook) }
            b.onDeleteNotebook = { [weak self] id in self?.deleteNotebook(id) }
            b.onDecorate = { [weak self] id in self?.decorateNotebook(id) }
            b.onRename = { [weak self] id, name in
                if let doc = self?.renderer?.document, doc.id == id { doc.name = name }
            }
            b.onDelete = { [weak self] id in self?.deleteDocument(id) }
            b.onExport = { [weak self] id, format, source in
                self?.exportDocument(id, format: format, from: source)
            }
            b.onImport = { [weak self] in self?.askImportPhotoshop() }
            addChild(b)
            b.view.frame = view.bounds
            b.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(b.view)
            b.didMove(toParent: self)
            browser = b
        }
        view.bringSubviewToFront(b.view)
        b.endLoading()
        b.refresh()
        b.view.isHidden = false
        b.view.alpha = animated ? 0 : 1
        if animated { UIView.animate(withDuration: 0.2) { b.view.alpha = 1 } }
    }

    /// Decorate: the notebook's cover to paint on, with the oil brush as
    /// it is on the canvas; the brush comes back as it was left.
    private func decorateNotebook(_ id: UUID) {
        guard let r = renderer, let n = library.notebook(id), let p = prefs[.oil], presentedViewController == nil else {
            return
        }
        let start = CoverDecoratorViewController.Oil(radius: p.radius, load: p.load, density: p.paintDensity, color: p.color)
        // The cover's canvas sits beside the open drawing's.
        let vc = CoverDecoratorViewController(library: library, notebook: n, device: r.device, oil: start) { [weak self] w, h in
            guard let self = self, let r = self.renderer, w <= r.maxTextureSide, h <= r.maxTextureSide else { return false }
            return Renderer.canvasBytes(width: w, height: h) * 5 / 4 <= self.availableMemory
        }
        vc.onBrushChanged = { [weak self] oil in
            guard let self = self, var p = self.prefs[.oil] else { return }
            p.radius = oil.radius
            p.load = oil.load
            p.paintDensity = oil.density
            p.color = oil.color
            self.prefs[.oil] = p
        }
        vc.onDone = { [weak self] in
            self?.browser?.refresh()
            if let self = self, self.currentTool == .oil, self.brushActive { self.selectTool(.oil) }
        }
        present(vc, animated: true)
    }

    private func hideBrowser() {
        guard let b = browser else { return }
        b.endArranging()
        guard !b.view.isHidden else { b.endLoading(); return }
        b.setBusy(nil)
        UIView.animate(withDuration: 0.2, animations: { b.view.alpha = 0 }) { _ in
            if b.view.alpha == 0 {
                b.view.isHidden = true
                b.endLoading()
            }
        }
    }

    /// Opens a drawing picked on the desk. The desk stays up, covered by
    /// the drawing's cover or picture and the progress, until the canvas
    /// shows it, so the drawing left is never seen in the meantime.
    private func browserOpen(_ id: UUID) {
        guard let r = renderer, !opening else { return }
        afterOpen = nil
        // A layered scrap opens at the layer it was left at.
        guard layerToOpen(id) != r.latestDocument.id else { hideBrowser(); return }
        revealOnOpen = true
        browser?.beginLoading(id)
        openDocument(id)
        if !opening {
            // It did not start.
            revealOnOpen = false
            browser?.endLoading()
        }
    }

    /// Deletes a drawing; the open one gives way to a blank canvas.
    private func deleteDocument(_ id: UUID) {
        guard let r = renderer else { return }
        // A layered scrap is open when one of its layers is.
        let openScrap = library.stack(ofLayer: r.latestDocument.id)?.id
        library.delete(id)
        savedAt[id] = nil
        canvasSavedAt[id] = nil
        canvasSavedWet.remove(id)
        pageThumbs[id] = nil
        if (id == r.latestDocument.id || id == openScrap) && !opening {
            _ = r.newDocument(scale: 1, name: library.nextName())
            afterLoad()
        }
        browser?.refresh()
    }

    /// Deletes a notebook and its pages; an open page gives way to a blank
    /// canvas.
    private func deleteNotebook(_ id: UUID) {
        guard let r = renderer, let n = library.notebook(id) else { return }
        let wasOpen = n.pages.contains(r.latestDocument.id)
        library.deleteNotebook(id)
        for page in n.pages {
            savedAt[page] = nil
            canvasSavedAt[page] = nil
            canvasSavedWet.remove(page)
            pageThumbs[page] = nil
        }
        if wasOpen && !opening {
            _ = r.newDocument(scale: 1, name: library.nextName())
            afterLoad()
        }
        browser?.refresh()
    }

    /// Opens a notebook at the page it was last open at.
    private func openNotebook(_ id: UUID) {
        guard renderer != nil, !opening, let n = library.notebook(id) else { return }
        if let page = n.openPage {
            browserOpen(page)
        } else {
            // Its pages are gone: start it again with a blank one.
            hideBrowser()
            addPage(to: n)
        }
    }

    /// Exports a drawing from the grid: the open one directly, any other
    /// once it has been opened under the grid.
    private func exportDocument(_ id: UUID, format: ExportFormat, from source: UIView) {
        guard let r = renderer, !opening else { return }
        // A layered scrap's PNG and PSD are made from its layers' pictures,
        // without opening it.
        if format != .jpeg, library.stack(id) != nil {
            exportLayered(id, format: format, from: source)
            return
        }
        if layerToOpen(id) == r.document.id && !r.isRedrawing && !r.hasPendingLoad {
            export(format, from: source)
            return
        }
        browser?.setBusy("Preparing export")
        afterOpen = { [weak self, weak source] in
            guard let self = self else { return }
            self.browser?.setBusy(nil)
            self.export(format, from: source ?? self.view)
        }
        openDocument(id)
    }

    /// A drawing has finished opening.
    private func finishOpen() {
        let next = afterOpen
        afterOpen = nil
        let reveal = revealOnOpen
        revealOnOpen = false
        next?()
        browser?.refresh()
        if reveal { hideBrowser() }
    }

    /// Saves the current drawing, then reads the chosen one and redraws it.
    private func openDocument(_ id: UUID) {
        guard renderer != nil, !opening else { return }
        let id = layerToOpen(id)
        finishPlacing(apply: true)
        autosave(force: true)
        opening = true
        showBusy(0, "Opening")
        // The drawing left is read back and written before this one is read
        // (it may be this one, opened again straight away); a layer left
        // has its picture written first, to show under or over the next.
        refreshLayerPicture { [weak self] in
            self?.whenCanvasSaved { [weak self] in self?.readAndOpen(id) }
        }
    }

    /// The drawing to open for `id`: a layered scrap's layer it was left
    /// at (or its top layer); any other drawing itself.
    private func layerToOpen(_ id: UUID) -> UUID {
        guard let s = library.stack(id) else { return id }
        if let c = s.current, s.layerIDs.contains(c) { return c }
        return s.layerIDs.first ?? id
    }

    private func readAndOpen(_ id: UUID) {
        guard let r = renderer else { return }
        library.open(id, progress: { [weak self] p in
            guard let self = self, self.opening, !(self.renderer?.isRedrawing ?? false) else { return }
            self.showBusy(0.1 * p, "Opening")
        }, completion: { [weak self] doc, canvas in
            guard let self = self else { return }
            guard let doc = doc else {
                self.opening = false
                self.afterOpen = nil
                self.revealOnOpen = false
                self.browser?.setBusy(nil)
                self.browser?.endLoading()
                self.showBusy(nil, "")
                self.showMessage("Could not open", "The drawing could not be read.")
                return
            }
            // Its strokes as saved: nothing new to write until it changes.
            self.savedAt[doc.id] = doc.modified
            if let canvas = canvas {
                self.canvasSavedAt[doc.id] = Date(timeIntervalSince1970: canvas.modified)
                if canvas.wet { self.canvasSavedWet.insert(doc.id) } else { self.canvasSavedWet.remove(doc.id) }
            }
            let c = doc.canvasSize
            if !self.canvasFits(width: c.width, height: c.height) {
                // Too large for this iPad now: fit it to the largest canvas that fits.
                var scale = doc.scale
                while scale > 0.25 {
                    scale *= 0.8
                    let t = StrokeDocument.canvasSize(size: doc.size, scale: scale)
                    if self.canvasFits(width: t.width, height: t.height) { break }
                }
                doc.setScale(scale)
            }
            // The canvas as it was left when it is of these strokes;
            // otherwise the strokes are redrawn.
            r.open(doc, snapshot: canvas)
            self.library.setCurrentPage(doc.id)
            self.library.setCurrentLayer(doc.id)
            self.afterLoad()
            // An empty drawing has nothing to redraw (no progress follows).
            if doc.isEmpty {
                self.opening = false
                self.showBusy(nil, "")
                self.finishOpen()
            }
        })
    }

    // MARK: - Notebooks and scraps

    private static let pageThumbHeight: CGFloat = 30
    /// The strip's height: a page, the ring round the open one, and the
    /// progress under a page being opened.
    private static let pageStripHeight: CGFloat = 40
    /// The gap and ring round the open page.
    private static let pageRing: CGFloat = 3

    /// The notebook the open drawing is a page of (nil for a scrap).
    private var currentNotebook: DocumentLibrary.Notebook? {
        renderer.flatMap { library.notebook(ofPage: $0.latestDocument.id) }
    }

    /// New Notebook or New Scrap: a name and a size, typed in pixels or a
    /// multiple of the screen's, with a preview of the shape.
    private func askNew(notebook: Bool) {
        guard let r = renderer, !opening else { return }
        let base = r.baseSize.x > 0 ? r.baseSize : r.document.size
        let sheet = NewCanvasViewController(notebook: notebook, name: library.nextName(notebook ? "Notebook" : "Scrap"),
                                            base: base) { [weak self] w, h in
            self?.canvasFits(width: w, height: h) ?? false
        }
        sheet.onCreate = { [weak self] name, size, scale, dpi in
            self?.create(notebook: notebook, name: name, size: size, scale: scale, dpi: dpi)
        }
        let nav = UINavigationController(rootViewController: sheet)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }

    private func create(notebook: Bool, name: String, size: SIMD2<Float>, scale: Float, dpi: Float?) {
        guard let r = renderer, !opening else { return }
        hideBrowser()
        finishPlacing(apply: true)
        autosave(force: true)
        if notebook {
            let n = library.createNotebook(name: name.isEmpty ? library.nextName("Notebook") : name,
                                           size: size, scale: scale, dpi: dpi)
            addPage(to: n)
        } else {
            let doc = r.newDocument(scale: scale, name: name.isEmpty ? library.nextName() : name, size: size)
            library.save(doc)
            afterLoad()
        }
    }

    /// A blank page at the end of a notebook, opened.
    private func addPage(to n: DocumentLibrary.Notebook) {
        guard let r = renderer, !opening else { return }
        finishPlacing(apply: true)
        autosave(force: true)
        var scale = n.scale
        while scale > 0.25 {
            let c = StrokeDocument.canvasSize(size: n.size, scale: scale)
            if canvasFits(width: c.width, height: c.height) { break }
            scale *= 0.8
        }
        let doc = r.newDocument(scale: scale, name: "Page \(n.pages.count + 1)", size: n.size)
        library.addPage(doc.id, to: n.id)
        library.save(doc)
        afterLoad()
    }

    @objc private func addPageTapped() {
        guard let n = currentNotebook else { return }
        addPage(to: n)
    }

    @objc private func pageStripHovered(_ g: UIHoverGestureRecognizer) {
        switch g.state {
        case .began, .changed: pageHovering = true
        default: pageHovering = false
        }
        showPagePlus()
    }

    /// A touch on the strip outside a page (a page's button keeps its own
    /// taps) shows the + for three seconds.
    @objc private func pageStripTouched() {
        pagePlusTouched = true
        pagePlusTimer?.invalidate()
        pagePlusTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            self?.pagePlusTouched = false
            self?.showPagePlus()
        }
        showPagePlus()
    }

    /// Fades the + in or out; it keeps its place, so the pages don't move.
    private func showPagePlus(animated: Bool = true) {
        guard let add = pageAddButton else { return }
        let shown = pageHovering || pagePlusTouched || UIAccessibility.isVoiceOverRunning
        // Hidden, a touch on it goes to the strip and shows it.
        add.isUserInteractionEnabled = shown
        add.accessibilityElementsHidden = !shown
        let alpha: CGFloat = shown ? 1 : 0
        guard add.alpha != alpha else { return }
        if animated {
            UIView.animate(withDuration: 0.15) { add.alpha = alpha }
        } else {
            add.alpha = alpha
        }
    }

    private func openPage(_ id: UUID) {
        guard let r = renderer, !opening, id != r.latestDocument.id else { return }
        // Its progress shows under its thumbnail.
        stripOpening = id
        stripProgress = 0
        openDocument(id)
        if !opening { stripOpening = nil }
    }

    /// A copy of a page, put after it; the open page is saved first and
    /// stays open.
    private func duplicatePage(_ id: UUID) {
        guard let r = renderer, !opening else { return }
        if id == r.latestDocument.id {
            finishPlacing(apply: true)
            autosave(force: true)
        }
        library.duplicatePage(id) { [weak self] copy in
            guard let self = self else { return }
            if copy == nil {
                self.showMessage("Can't Duplicate", "The page could not be read.")
            }
            self.refreshPageStrip()
        }
    }

    /// Clears a page after asking: all its strokes go (Undo can't bring
    /// them back). The open page is cleared as Clear Drawing clears it.
    private func confirmClearPage(_ id: UUID) {
        guard let n = library.notebook(ofPage: id), let i = n.pages.firstIndex(of: id) else { return }
        let alert = UIAlertController(title: "Clear page \(i + 1)?",
                                      message: "Its strokes are removed. This can't be undone.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Clear", style: .destructive) { [weak self] _ in
            guard let self = self, let r = self.renderer, !self.opening else { return }
            if id == r.latestDocument.id {
                self.clearTapped()
                return
            }
            self.library.clearPage(id) { [weak self] cleared in
                guard let self = self else { return }
                self.canvasSavedAt[id] = nil
                self.canvasSavedWet.remove(id)
                self.pageThumbs[id] = nil
                if !cleared { self.showMessage("Can't Clear", "The page could not be read.") }
                self.refreshPageStrip()
            }
        })
        present(alert, animated: true)
    }

    /// Deletes a page after asking; an open page gives way to its neighbour.
    private func confirmDeletePage(_ id: UUID) {
        guard let n = library.notebook(ofPage: id), n.pages.count > 1,
              let i = n.pages.firstIndex(of: id) else { return }
        let alert = UIAlertController(title: "Delete page \(i + 1)?", message: "Its strokes are removed.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            guard let self = self, let r = self.renderer, !self.opening else { return }
            let wasOpen = id == r.latestDocument.id
            self.library.deletePage(id)
            self.canvasSavedAt[id] = nil
            self.canvasSavedWet.remove(id)
            self.pageThumbs[id] = nil
            if wasOpen {
                // Not written again on the way to the next page.
                self.savedAt[id] = .distantFuture
                let next = i + 1 < n.pages.count ? n.pages[i + 1] : n.pages[i - 1]
                self.openDocument(next)
            } else {
                self.savedAt[id] = nil
                self.refreshPageStrip()
            }
        })
        present(alert, animated: true)
    }

    /// The page thumbnails and + in the top bar; hidden for a scrap.
    private func refreshPageStrip() {
        for v in pageStack.arrangedSubviews { v.removeFromSuperview() }
        // The mixing tray makes room for the pages, or takes it back.
        defer { view.setNeedsLayout() }
        guard let r = renderer, let n = library.notebook(ofPage: r.latestDocument.id) else {
            pageStrip.isHidden = true
            stripBars.removeAll()
            return
        }
        pageStrip.isHidden = false
        let h = Self.pageThumbHeight
        let w = min(max(h * CGFloat(n.width / max(n.height, 1)), 20), 3 * h)
        let ring = Self.pageRing
        var current: UIView?
        stripBars.removeAll()
        for (i, id) in n.pages.enumerated() {
            // Each page: its thumbnail, a thin ring round it when it is the
            // open one, and under it the progress while it opens.
            let cell = UIView()
            cell.translatesAutoresizingMaskIntoConstraints = false
            let b = UIButton(type: .custom)
            b.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(b)
            NSLayoutConstraint.activate([
                cell.widthAnchor.constraint(equalToConstant: w + 2 * ring),
                cell.heightAnchor.constraint(equalToConstant: Self.pageStripHeight),
                b.widthAnchor.constraint(equalToConstant: w),
                b.heightAnchor.constraint(equalToConstant: h),
                b.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: ring),
                b.topAnchor.constraint(equalTo: cell.topAnchor, constant: ring),
            ])
            b.backgroundColor = UIColor(white: 0.92, alpha: 1)
            b.layer.cornerRadius = 3
            b.clipsToBounds = true
            let isCurrent = id == r.latestDocument.id
            b.layer.borderWidth = 0.5
            b.layer.borderColor = UIColor(white: 0.5, alpha: 1).cgColor
            if isCurrent {
                let outline = UIView()
                outline.translatesAutoresizingMaskIntoConstraints = false
                outline.isUserInteractionEnabled = false
                outline.layer.borderWidth = 1.5
                outline.layer.borderColor = UIColor(white: 0.95, alpha: 1).cgColor
                outline.layer.cornerRadius = 3 + ring
                outline.layer.cornerCurve = .continuous
                cell.insertSubview(outline, belowSubview: b)
                NSLayoutConstraint.activate([
                    outline.leadingAnchor.constraint(equalTo: b.leadingAnchor, constant: -ring),
                    outline.trailingAnchor.constraint(equalTo: b.trailingAnchor, constant: ring),
                    outline.topAnchor.constraint(equalTo: b.topAnchor, constant: -ring),
                    outline.bottomAnchor.constraint(equalTo: b.bottomAnchor, constant: ring),
                ])
            }
            let bar = ThumbProgressView()
            bar.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: b.leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: b.trailingAnchor),
                bar.heightAnchor.constraint(equalToConstant: 3),
                bar.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -1),
            ])
            bar.isHidden = id != stripOpening
            bar.progress = CGFloat(stripProgress)
            stripBars[id] = bar
            if pageThumbs[id] == nil { pageThumbs[id] = library.thumbnail(id) }
            if let image = pageThumbs[id] {
                b.setImage(image, for: .normal)
                b.imageView?.contentMode = .scaleAspectFill
                b.contentHorizontalAlignment = .fill
                b.contentVerticalAlignment = .fill
            } else {
                b.setTitle("\(i + 1)", for: .normal)
                b.setTitleColor(.darkGray, for: .normal)
                b.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
            }
            b.accessibilityLabel = "Page \(i + 1)" + (isCurrent ? ", open" : "")
            b.addAction(UIAction { [weak self] _ in self?.openPage(id) }, for: .touchUpInside)
            // Hold a page for Duplicate, Clear and Delete (not the last one).
            var actions: [UIMenuElement] = [
                UIAction(title: "Duplicate Page", image: UIImage(systemName: "plus.square.on.square")) {
                    [weak self] _ in self?.duplicatePage(id)
                },
                UIAction(title: "Clear Page", image: UIImage(systemName: "eraser"), attributes: .destructive) {
                    [weak self] _ in self?.confirmClearPage(id)
                },
            ]
            if n.pages.count > 1 {
                actions.append(UIAction(title: "Delete Page", image: UIImage(systemName: "trash"),
                                        attributes: .destructive) { [weak self] _ in self?.confirmDeletePage(id) })
            }
            b.menu = UIMenu(children: actions)
            pageStack.addArrangedSubview(cell)
            if isCurrent { current = cell }
        }
        var plus = UIButton.Configuration.gray()
        plus.image = UIImage(systemName: "plus")
        let add = UIButton(configuration: plus)
        add.translatesAutoresizingMaskIntoConstraints = false
        let addCell = UIView()
        addCell.translatesAutoresizingMaskIntoConstraints = false
        addCell.addSubview(add)
        NSLayoutConstraint.activate([
            addCell.widthAnchor.constraint(equalToConstant: h + 2 * ring),
            addCell.heightAnchor.constraint(equalToConstant: Self.pageStripHeight),
            add.widthAnchor.constraint(equalToConstant: h),
            add.heightAnchor.constraint(equalToConstant: h),
            add.leadingAnchor.constraint(equalTo: addCell.leadingAnchor, constant: ring),
            add.topAnchor.constraint(equalTo: addCell.topAnchor, constant: ring),
        ])
        add.accessibilityLabel = "New page"
        add.addTarget(self, action: #selector(addPageTapped), for: .touchUpInside)
        pageStack.addArrangedSubview(addCell)
        pageAddButton = add
        add.alpha = 0
        showPagePlus(animated: false)
        let busy = !progressBar.isHidden
        pageStrip.isUserInteractionEnabled = !busy
        if let current = current {
            pageStrip.layoutIfNeeded()
            pageStrip.scrollRectToVisible(current.convert(current.bounds, to: pageStrip).insetBy(dx: -40, dy: 0),
                                          animated: false)
        }
    }

    /// Pages of a notebook keep its size, and a layered scrap's layers the
    /// picture's: no new scale.
    private func applyPageLimits() {
        guard currentNotebook != nil || currentStack != nil else { return }
        scaleControl.isEnabled = false
    }

    /// Writes the drawing if it changed since it was last written. Skipped
    /// mid-stroke and while a drawing opens or redraws (its canvas is not
    /// the drawing yet). A blank drawing is only written once it has a file.
    private func autosave(force: Bool = false) {
        saveToolSettings()
        guard let r = renderer, !opening, !r.isRedrawing, !r.hasPendingLoad else { return }
        if !force && canvasView?.isDrawing == true { return }
        let doc = r.document
        let settled = Date().timeIntervalSince(doc.modified) > Self.canvasSaveDelay
        if force || settled { saveCanvas(force: force) }
        guard doc.size.x > 0, doc.modified > (savedAt[doc.id] ?? .distantPast) else { return }
        guard !doc.isEmpty || library.contains(doc.id) else { return }
        savedAt[doc.id] = doc.modified
        library.save(doc)
        // A layer's canvas shows every layer: it is its scrap's thumbnail.
        let id = library.stack(ofLayer: doc.id)?.id ?? doc.id
        r.thumbnail(maxSide: 512) { [weak self] bytes, w, h in
            guard let self = self, let bytes = bytes else { return }
            self.library.saveThumbnail(id, bgra: bytes, width: w, height: h) { [weak self] in
                self?.browser?.refresh()
                self?.pageThumbs[id] = nil
                if self?.currentNotebook?.pages.contains(id) == true { self?.refreshPageStrip() }
            }
        }
        browser?.refresh()
    }

    /// Saves the canvas beside the drawing if it changed since it was last
    /// saved, or was saved wet and the ink has dried. `done` runs on the
    /// main queue once it is written (or nothing needed writing). `force`
    /// (leaving the drawing) saves even while an earlier save is under way
    /// or edits are still queued: the snapshot is taken after them, before
    /// the next drawing replaces the canvas.
    private func saveCanvas(force: Bool = false, done: (() -> Void)? = nil) {
        guard let r = renderer, !opening, !r.isRedrawing, !r.hasPendingLoad,
              force || (canvasSaving == 0 && r.isQuiet && canvasView?.isDrawing != true) else { done?(); return }
        let doc = r.document
        let id = doc.id
        // A save of this version already under way counts as saved.
        let requested = canvasRequestedAt[id]
        let changed = doc.modified != (requested ?? canvasSavedAt[id])
        let dried = canvasSavedWet.contains(id) && !r.isWet && requested == nil
        guard !doc.isEmpty, library.contains(id), changed || dried else { done?(); return }
        canvasSaving += 1
        let version = doc.modified
        canvasRequestedAt[id] = version
        r.snapshot { [weak self] id, snap in
            guard let self = self else { return }
            defer { self.canvasSaveFinished() }
            if self.canvasRequestedAt[id] == version { self.canvasRequestedAt[id] = nil }
            guard let snap = snap, self.library.contains(id) else { done?(); return }
            self.library.saveCanvas(id, snap)
            self.canvasSavedAt[id] = Date(timeIntervalSince1970: snap.modified)
            if snap.wet { self.canvasSavedWet.insert(id) } else { self.canvasSavedWet.remove(id) }
            if let done = done { self.library.afterCanvasWrites(done) }
        }
    }

    private func canvasSaveFinished() {
        canvasSaving = max(canvasSaving - 1, 0)
        guard canvasSaving == 0, !afterCanvasSaves.isEmpty else { return }
        let waiting = afterCanvasSaves
        afterCanvasSaves.removeAll()
        waiting.forEach { $0() }
    }

    /// Runs `f` once every canvas being saved has been handed to the
    /// library (whose reads wait for its writes).
    private func whenCanvasSaved(_ f: @escaping () -> Void) {
        if canvasSaving == 0 { f() } else { afterCanvasSaves.append(f) }
    }

    @objc private func appWillPause() {
        autosave(force: true)
        library.flush()
        // The canvas is read back from the GPU first; finish in the background.
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        task = app.beginBackgroundTask(withName: "Save canvas") {
            app.endBackgroundTask(task)
            task = .invalid
        }
        let end = {
            guard task != .invalid else { return }
            app.endBackgroundTask(task)
            task = .invalid
        }
        // A layer's picture too, so the desk can export its scrap.
        refreshLayerPicture { [weak self] in
            guard let self = self else { end(); return }
            self.whenCanvasSaved { [weak self] in
                guard let self = self else { end(); return }
                self.library.afterCanvasWrites(end)
            }
        }
    }

    // A new, empty canvas at the chosen multiple of the screen resolution.
    @objc private func scaleChanged() {
        guard let r = renderer, scaleControl.selectedSegmentIndex >= 0 else { return }
        let scale = Self.scales[scaleControl.selectedSegmentIndex]
        let start = {
            let name = r.document.name
            let doc = r.newDocument(scale: scale, name: name, size: r.document.size)
            self.replaceCurrentDocument(with: doc)
            self.afterLoad()
        }
        if r.document.isEmpty { start(); return }
        let c = StrokeDocument.canvasSize(size: r.document.size, scale: scale)
        let alert = UIAlertController(title: "New \(c.width) × \(c.height) canvas?",
                                      message: "Changing the canvas scale clears the drawing. Replay > Resize redraws it instead.",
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
    private func replayResizeTapped() {
        guard let r = renderer else { return }
        finishPlacing(apply: true)
        let doc = r.document
        let size = doc.canvasSize
        let alert = UIAlertController(title: "Replay: Resize",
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

    private func replayCropTapped() {
        guard let r = renderer, let cv = canvasView, replayCropOverlay == nil else { return }
        finishPlacing(apply: true)
        // The crop's box is square to the screen: so is the page.
        r.viewTurn = 0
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
        finishPlacing(apply: true)
        for b in editButtons { b.isEnabled = false }
        editsEnabled = false
        dryTimeScrub.isEnabled = false
    }

    private func endReplayCrop() {
        replayCropOverlay?.removeFromSuperview()
        replayCropOverlay = nil
        for b in editButtons { b.isEnabled = true }
        editsEnabled = true
        dryTimeScrub.isEnabled = true
        applyPageLimits()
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
        let name = asNew ? library.nextName() : doc.name
        let cropped = doc.cropped(origin: lo, size: hi - lo, longEdge: max(size.width, size.height), name: name,
                                  onlyInside: onlyInside)
        let c = cropped.canvasSize
        guard canvasFits(width: c.width, height: c.height) else {
            showMessage("Too large", "A \(c.width) × \(c.height) canvas does not fit this iPad's memory or GPU limits.")
            return
        }
        cropped.elapsed = doc.elapsed
        if asNew {
            autosave(force: true)
            library.save(cropped)
        } else {
            replaceCurrentDocument(with: cropped)
        }
        r.load(cropped)
        afterLoad()
    }

    private func showMessage(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    // MARK: - View navigation

    /// The Zoom button: 2x about the middle of the screen, or back.
    private func toggleZoom() {
        guard let cv = canvasView, let r = renderer else { return }
        r.toggleZoom(scale: cv.contentScaleFactor)
        updateViewControls()
    }

    /// The angle at the top of the sidebar: back to the page square, at
    /// its whole size, between the bars.
    private func squareUpView() {
        guard let r = renderer else { return }
        r.resetView()
        r.viewTurn = 0
        updateViewControls()
    }

    /// Zoom lit while zoomed in; the page's angle shown while it is turned.
    private func updateViewControls() {
        updateZoomButton()
        let t = renderer?.viewTurn ?? 0
        turnLabel.isHidden = t == 0
        if t != 0 {
            let degrees = Int((atan2(sin(t), cos(t)) * 180 / .pi).rounded())
            var config = turnLabel.configuration
            config?.title = "\(degrees)°"
            turnLabel.configuration = config
            turnLabel.accessibilityValue = "\(degrees) degrees"
        }
    }

    /// Zoom lit (and its icon a minus) while the page is zoomed in.
    private func updateZoomButton() {
        let on = renderer?.isZoomedIn ?? false
        let b = zoomButton
        var config = b.configuration
        config?.image = UIImage(systemName: on ? "minus.magnifyingglass" : "plus.magnifyingglass")
        config?.background.backgroundColor = .clear
        config?.baseForegroundColor = on ? UIColor.white : UIColor.label
        b.configuration = config
        b.backgroundColor = on ? UIColor.tintColor : UIColor.clear
        b.accessibilityTraits = on ? [.button, .selected] : .button
        b.accessibilityValue = on ? "2x" : nil
    }

    /// The page turns about the point between the two fingers, a step at
    /// a time, while the slide moves it with them.
    @objc private func turned(_ g: UIRotationGestureRecognizer) {
        guard let cv = canvasView, let r = renderer else { return }
        switch g.state {
        case .began, .changed:
            guard canvasView?.isDrawing != true else { g.rotation = 0; return }
            r.turn(by: Float(g.rotation), around: g.location(in: cv), scale: cv.contentScaleFactor)
            g.rotation = 0
        default:
            // Kept between -pi and pi (the same turn, so nothing moves).
            var t = r.viewTurn
            t = atan2(sin(t), cos(t))
            if abs(t) < 1e-4 { t = 0 }
            r.viewTurn = t
        }
    }

    /// Opening another notebook or scrap squares the page up again
    /// (another page of the same notebook stays turned).
    private var turnedItem: UUID?

    private func squareUpIfNewItem() {
        guard let r = renderer else { return }
        let id = r.latestDocument.id
        let item = library.notebook(ofPage: id)?.id ?? id
        if item != turnedItem { r.viewTurn = 0 }
        turnedItem = item
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        guard let cv = canvasView else { return }
        // Not while the Pencil draws (a resting hand would drag the page
        // under the stroke).
        if !cv.isDrawing {
            renderer?.pan(by: g.translation(in: cv), scale: cv.contentScaleFactor)
        }
        g.setTranslation(.zero, in: cv)
    }

    /// Undo. While a piece floats, its own latest change goes back (a
    /// move, a tear, its colour or copies); with none left, it is dropped
    /// as Cancel drops it.
    @objc private func undoTapped() {
        guard let r = renderer else { return }
        r.undo()
        if placing {
            if r.isPlacing {
                pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: r.isTearing,
                                    guide: r.pieceIsGuide)
                pieceOverlay.pieceChanged()
            } else {
                pieceEnded()
            }
        }
    }

    @objc private func twoFingerTapped() {
        // Fingers resting on the glass while the Pencil draws are not an undo.
        // Nor is a tap while a drawing opens or redraws, or a crop is chosen.
        guard canvasView?.isDrawing != true, editsEnabled else { return }
        undoTapped()
    }

    /// Redo: what the latest Undo took back comes back (while a piece
    /// floats, its own latest undone change).
    @objc private func redoTapped() {
        guard let r = renderer else { return }
        r.redo()
        if placing, r.isPlacing {
            pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: r.isTearing,
                                guide: r.pieceIsGuide)
            pieceOverlay.pieceChanged()
        }
    }

    @objc private func threeFingerTapped() {
        guard canvasView?.isDrawing != true, editsEnabled else { return }
        redoTapped()
    }

    // The system's own three-finger undo and redo (and its menu) would
    // answer the same touches as the canvas's three-finger tap.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    @objc private func dryTapped() { renderer?.dryAll() }

    // MARK: - Eyedropper

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        guard let cv = canvasView, let r = renderer else { return }
        // Not while the Pencil draws or drags.
        if g.state == .began, cv.isDrawing || r.isMoving { return }
        eyedropper(g, on: cv, renderer: r)
    }

    /// Where the eyedropper reads: the canvas or the mixing tray.
    private weak var pickView: CanvasView?
    private weak var pickRenderer: Renderer?

    /// A finger (or, on the tray, the Pencil) held still picks the colour
    /// under it, shown in the loupe, for the current tool when it lifts.
    private func eyedropper(_ g: UILongPressGestureRecognizer, on cv: CanvasView, renderer r: Renderer) {
        if g.state != .began, pickView !== cv { return }
        let p = g.location(in: cv)
        switch g.state {
        case .began:
            guard !picking else { return }
            pickView = cv
            pickRenderer = r
            picking = true
            pickedColor = nil
            applyPickWhenDone = false
            let current = prefs[colorTarget]?.color ?? .black
            loupe.show(new: current, old: current)
            magnifier.clear()
            placeLoupe(at: cv.convert(p, to: view))
            loupe.isHidden = false
            magnifier.isHidden = false
            view.bringSubviewToFront(loupe)
            view.bringSubviewToFront(magnifier)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            requestPick(at: p)
        case .changed:
            guard picking else { return }
            placeLoupe(at: cv.convert(p, to: view))
            requestPick(at: p)
        case .ended:
            guard picking else { return }
            applyPickWhenDone = true
            requestPick(at: p)
        default:
            // Cancelled (a second finger, the Pencil): nothing changes.
            picking = false
            applyPickWhenDone = false
            pendingPick = nil
            loupe.isHidden = true
            magnifier.isHidden = true
        }
    }

    /// The tool the eyedropper's colour goes to.
    private var colorTarget: ToolKind { currentTool == .sponge ? lastColorTool : currentTool }

    /// The loupe around the point, the magnifier to its left (to its right
    /// near the screen's left edge).
    private func placeLoupe(at p: CGPoint) {
        loupe.center = p
        let gap = loupe.bounds.width / 2 + magnifier.bounds.width / 2 + 10
        let left = p.x - gap
        let x = left - magnifier.bounds.width / 2 < view.safeAreaInsets.left + 4 ? p.x + gap : left
        let half = magnifier.bounds.height / 2
        let y = min(max(p.y, view.safeAreaInsets.top + half + 4), view.bounds.height - view.safeAreaInsets.bottom - half - 4)
        magnifier.center = CGPoint(x: x, y: y)
        requestMagnify(at: p)
    }

    /// The magnifier's picture of the canvas (or tray) around `viewPoint`
    /// (in the controller's view); one read at a time, the newest waiting.
    private func requestMagnify(at viewPoint: CGPoint) {
        if magnifyInFlight {
            pendingMagnify = viewPoint
            return
        }
        guard picking, let cv = pickView, let r = pickRenderer else { return }
        magnifyInFlight = true
        let p = view.convert(viewPoint, to: cv)
        r.magnified(atViewPoint: p, scale: cv.contentScaleFactor, diameter: magnifier.bounds.width,
                    zoom: EyedropperMagnifier.zoom) { [weak self] image in
            guard let self = self else { return }
            self.magnifyInFlight = false
            if self.picking, let image = image { self.magnifier.show(image) }
            if let next = self.pendingMagnify {
                self.pendingMagnify = nil
                self.requestMagnify(at: next)
            }
        }
    }

    /// One read at a time; the newest place waits for the one in flight.
    private func requestPick(at p: CGPoint) {
        if pickInFlight {
            pendingPick = p
            return
        }
        guard let cv = pickView, let r = pickRenderer else {
            if applyPickWhenDone { finishPick() }
            return
        }
        pickInFlight = true
        let read = r === renderer ? r.pickColor : r.pickPaint
        read(p, cv.contentScaleFactor) { [weak self] c in
            guard let self = self else { return }
            self.pickInFlight = false
            guard self.picking else { return }
            if let c = c {
                let colour = UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
                self.pickedColor = colour
                self.pickedPoint = p
                self.loupe.show(new: colour, old: self.prefs[self.colorTarget]?.color ?? .black)
            }
            if let next = self.pendingPick {
                self.pendingPick = nil
                self.requestPick(at: next)
            } else if self.applyPickWhenDone {
                self.finishPick()
            }
        }
    }

    private func finishPick() {
        picking = false
        applyPickWhenDone = false
        loupe.isHidden = true
        magnifier.isHidden = true
        let target = colorTarget
        guard let c = pickedColor, var p = prefs[target] else { return }
        // On the tray, a faint ring stays where it was taken from.
        if let tray = mixingTray, pickView === tray.canvas, let at = pickedPoint { tray.markSample(at: at, color: c) }
        p.color = c
        prefs[target] = p
        if target == currentTool { showColor(c) }
        pushTool()
    }
    @objc private func clearTapped() { renderer?.clear() }

    // MARK: - Layered scraps

    /// The layered scrap the open drawing is a layer of (nil otherwise).
    private var currentStack: LayerStack? {
        renderer.flatMap { library.stack(ofLayer: $0.latestDocument.id) }
    }

    /// Shows the layers button for a layered scrap (with the open layer's
    /// name), and the list again if it is up.
    private func refreshLayersButton() {
        guard let r = renderer, let s = library.stack(ofLayer: r.latestDocument.id) else {
            if !layersButton.isHidden {
                layersButton.isHidden = true
                view.setNeedsLayout()
            }
            if let panel = layersPanel, panel.presentingViewController != nil { panel.dismiss(animated: true) }
            return
        }
        let name = s.node(r.latestDocument.id)?.name ?? ""
        var c = layersButton.configuration
        c?.title = name.isEmpty ? "Layer" : name
        layersButton.configuration = c
        layersButton.accessibilityLabel = "Layers"
        layersButton.accessibilityValue = name
        if layersButton.isHidden {
            layersButton.isHidden = false
            view.setNeedsLayout()
        }
        layersPanel?.reload()
    }

    @objc private func layersTapped() {
        guard presentedViewController == nil, !opening, currentStack != nil else { return }
        finishPlacing(apply: true)
        let panel = LayersPanelViewController(stack: { [weak self] in self?.currentStack },
                                              current: { [weak self] in self?.renderer?.latestDocument.id })
        panel.thumbnail = { [weak self] id, done in
            guard let self = self else { return }
            self.library.layerThumbnail(id, maxSide: 96, then: done)
        }
        panel.onAction = { [weak self] action in self?.layerAction(action) }
        panel.modalPresentationStyle = .popover
        panel.preferredContentSize = CGSize(width: 340, height: 320)
        if let pop = panel.popoverPresentationController {
            pop.sourceView = layersButton
            pop.sourceRect = layersButton.bounds
            pop.permittedArrowDirections = .up
            pop.backgroundColor = BarView.fill
        }
        layersPanel = panel
        present(panel, animated: true)
    }

    /// Lays the other layers of a layered scrap under and over the canvas
    /// (or none for any other drawing). Their pictures are flattened in
    /// the background; `thenThumbnail` saves the scrap's thumbnail once
    /// they show.
    private func applyLayers(thenThumbnail: Bool = false) {
        guard let r = renderer else { return }
        let doc = r.latestDocument
        layersGeneration += 1
        let generation = layersGeneration
        guard let s = library.stack(ofLayer: doc.id) else {
            r.setLayers(under: nil, over: nil, width: 0, height: 0)
            return
        }
        let order = s.paintOrder
        guard let at = order.firstIndex(where: { $0.id == doc.id }) else { return }
        let below = order[..<at].filter { $0.shown }
        let above = order[(at + 1)...].filter { $0.shown }
        let opacity = order[at].shown ? order[at].opacity : 0
        let size = doc.canvasSize
        library.readLayerPictures((below + above).map { $0.id }) { [weak self] pictures in
            func flat(_ layers: [(id: UUID, shown: Bool, opacity: Float)]) -> [UInt8] {
                LayerPictures.flatten(layers.compactMap { l in pictures[l.id].map { (image: $0, opacity: l.opacity) } },
                                      width: size.width, height: size.height)
            }
            let under = flat(below), over = flat(above)
            DispatchQueue.main.async {
                guard let self = self, let r = self.renderer, generation == self.layersGeneration,
                      r.latestDocument.id == doc.id else { return }
                r.setLayers(under: under, over: over, width: size.width, height: size.height, opacity: opacity)
                if thenThumbnail { self.saveScrapThumbnail() }
            }
        }
    }

    /// The desk's picture of a layered scrap, as the canvas shows it now
    /// (a few frames on, once the layers are laid down again).
    private func saveScrapThumbnail() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self, let r = self.renderer, !r.hasPendingLoad,
                  let s = self.library.stack(ofLayer: r.document.id) else { return }
            let id = s.id
            r.thumbnail(maxSide: 512) { [weak self] bytes, w, h in
                guard let self = self, let bytes = bytes else { return }
                self.library.saveThumbnail(id, bgra: bytes, width: w, height: h) { [weak self] in
                    self?.browser?.refresh()
                }
            }
        }
    }

    /// Writes the open layer's picture (its transparent export) if its
    /// strokes changed since it was last written; then `done` (main queue).
    private func refreshLayerPicture(then done: @escaping () -> Void) {
        guard let r = renderer, !r.isRedrawing, !r.hasPendingLoad else { done(); return }
        let doc = r.document
        guard let s = library.stack(ofLayer: doc.id), library.contains(doc.id) else { done(); return }
        let version = doc.modified
        if let at = s.pictureOf[doc.id], at >= version { done(); return }
        r.export(transparent: true) { [weak self] data in
            guard let self = self, let data = data, self.library.stack(ofLayer: doc.id) != nil else { done(); return }
            self.library.saveLayerPicture(doc.id, png: data, of: version) { [weak self] in
                self?.layersPanel?.forgetThumbnails()
                done()
            }
        }
    }

    private func layerAction(_ action: LayerAction) {
        guard let r = renderer, var s = currentStack else { return }
        let open = r.latestDocument.id
        switch action {
        case .open(let id):
            guard id != open, !opening else { return }
            openDocument(id)
        case .newLayer:
            addLayer()
        case .newFolder:
            // Above the open layer, beside it.
            let slot = s.slot(of: open) ?? LayerSlot(folder: nil, index: 0)
            s.insert(LayerNode(id: UUID(), name: Self.unusedName("Folder", in: s), isFolder: true), at: slot)
            commitStack(s, relayer: false)
        case .rename(let id, let name):
            library.renameRow(id, of: s.id, to: name)
            if r.latestDocument.id == id { r.latestDocument.name = name }
            refreshLayersButton()
        case .toggleHidden(let id):
            s.update(id) { $0.hidden.toggle() }
            commitStack(s, relayer: true)
        case .toggleExpanded(let id):
            s.update(id) { $0.expanded.toggle() }
            commitStack(s, relayer: false)
        case .shift(let id, let up):
            s.shift(id, up: up)
            commitStack(s, relayer: true)
        case .moveOut(let id):
            s.moveOut(id)
            commitStack(s, relayer: true)
        case .moveInto(let id, let folder):
            s.moveInto(id, folder: folder)
            s.update(folder) { $0.expanded = true }
            commitStack(s, relayer: true)
        case .move(let id, let slot):
            s.move(id, to: slot)
            commitStack(s, relayer: true)
        case .delete(let id):
            deleteLayerRow(id, of: s)
        }
    }

    /// Keeps a changed list of layers; `relayer` when what shows under or
    /// over the canvas may have changed.
    private func commitStack(_ changed: LayerStack, relayer: Bool) {
        var s = changed
        s.modified = Date()
        library.writeStack(s)
        refreshLayersButton()
        if relayer { applyLayers(thenThumbnail: true) }
    }

    /// "Layer 4", "Folder 2": the first number no row has.
    private static func unusedName(_ base: String, in s: LayerStack) -> String {
        var names = Set<String>()
        func walk(_ rows: [LayerNode]) { for r in rows { names.insert(r.name); walk(r.children) } }
        walk(s.rows)
        var n = 1
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    /// A new, empty layer above the open one, opened.
    private func addLayer() {
        guard let r = renderer, !opening, let s = currentStack else { return }
        finishPlacing(apply: true)
        autosave(force: true)
        let open = r.latestDocument
        let slot = s.slot(of: open.id) ?? LayerSlot(folder: nil, index: 0)
        let size = open.size, scale = open.scale
        let name = Self.unusedName("Layer", in: s)
        // The layer left is shown under the new one as its picture.
        refreshLayerPicture { [weak self] in
            guard let self = self, let r = self.renderer, !self.opening, self.currentStack?.id == s.id else { return }
            let doc = r.newDocument(scale: scale, name: name, size: size)
            self.library.addLayer(doc, to: s.id, at: slot)
            self.savedAt[doc.id] = doc.modified
            self.afterLoad()
        }
    }

    /// Deletes a layer or a folder (and all in it). The scrap keeps a
    /// layer; when the open one goes, its neighbour opens.
    private func deleteLayerRow(_ id: UUID, of s: LayerStack) {
        guard let r = renderer, !opening, let node = s.node(id) else { return }
        let open = r.latestDocument.id
        let gone = Set(s.layerIDs.filter { $0 == id || (node.isFolder && s.isInside($0, id)) })
        let all = s.layerIDs
        let left = all.filter { !gone.contains($0) }
        guard !left.isEmpty else { return }
        for g in gone {
            canvasSavedAt[g] = nil
            canvasSavedWet.remove(g)
        }
        guard gone.contains(open) else {
            library.deleteRow(id, of: s.id)
            refreshLayersButton()
            applyLayers(thenThumbnail: true)
            return
        }
        // The layer below the open one, or else the one above.
        let i = all.firstIndex(of: open) ?? 0
        let next = all[(i + 1)...].first { !gone.contains($0) } ?? all[..<i].last { !gone.contains($0) } ?? left[0]
        // Not written again on the way to the next layer.
        savedAt[open] = .distantFuture
        library.deleteRow(id, of: s.id)
        openDocument(next)
    }

    // MARK: - Importing Photoshop files

    private func askImportPhotoshop() {
        guard presentedViewController == nil, !opening else { return }
        var types = [UTType("com.adobe.photoshop-image"), UTType(filenameExtension: "psd"),
                     UTType(filenameExtension: "psb")].compactMap { $0 }
        if types.isEmpty { types = [.image] }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    /// Imports the files other apps have sent, one at a time, once
    /// nothing else is opening or importing.
    @objc private func incomingFileArrived() {
        guard IncomingFiles.pending.first != nil else { return }
        // (Nor while a message is up: the next file waits for it to be read.)
        guard renderer != nil, !opening, !importing, !(presentedViewController is UIAlertController) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.incomingFileArrived() }
            return
        }
        guard let item = IncomingFiles.take() else { return }
        Self.removeInboxCopy(item.original)
        let shown = item.ext.isEmpty ? item.name : "\(item.name).\(item.ext)"
        // A menu or sheet left open would stand in the way of a message or
        // of opening it.
        if presentedViewController != nil { dismiss(animated: false) }
        guard let copy = item.copy else {
            showMessage("Could not import", "Splat could not read “\(shown)”."
                        + (item.failure.map { " \($0)" } ?? ""))
            incomingFileArrived()
            return
        }
        // Known by its first bytes, not its name.
        guard IncomingFiles.isPhotoshop(copy) else {
            try? FileManager.default.removeItem(at: copy)
            showMessage("Could not import", "“\(shown)” is not a Photoshop file. Splat opens Photoshop files (.psd) from other apps.")
            incomingFileArrived()
            return
        }
        importPhotoshop(at: copy, name: item.name, removeAfter: true)
    }

    /// iPadOS hands Splat a copy of a shared file in Documents/Inbox;
    /// once read, the copy is not needed.
    private static func removeInboxCopy(_ url: URL) {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        // Resolved, so /private/var and /var compare alike.
        let inbox = docs.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().path
        guard url.resolvingSymlinksInPath().path.hasPrefix(inbox + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Reads a Photoshop file and makes a layered scrap of it, then opens it.
    /// `name`: the scrap's name (the file's own, by default); `removeAfter`:
    /// the file is Splat's own copy, deleted once read.
    fileprivate func importPhotoshop(at url: URL, name: String? = nil, removeAfter: Bool = false) {
        guard renderer != nil, !opening, !importing else {
            if removeAfter { try? FileManager.default.removeItem(at: url) }
            return
        }
        importing = true
        let name = name ?? url.deletingPathExtension().lastPathComponent
        browser?.setBusy("Reading \(name)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let access = url.startAccessingSecurityScopedResource()
            let result = Result { try PSDFile.read(try Data(contentsOf: url, options: .mappedIfSafe)) }
            if access { url.stopAccessingSecurityScopedResource() }
            if removeAfter { try? FileManager.default.removeItem(at: url) }
            Self.removeInboxCopy(url)
            DispatchQueue.main.async { self?.finishImport(result, name: name) }
        }
    }

    private func finishImport(_ result: Result<PSDPicture, Error>, name: String) {
        let picture: PSDPicture
        switch result {
        case .success(let p):
            picture = p
        case .failure(let error):
            importing = false
            browser?.setBusy(nil)
            var reason = "The file could not be read."
            if case PSDFile.Failure.unreadable(let why)? = error as? PSDFile.Failure, !why.isEmpty { reason = why }
            if case PSDFile.Failure.tooLarge? = error as? PSDFile.Failure {
                reason = "The picture is larger than Splat can open."
            }
            showMessage("Could not import", reason)
            return
        }
        // At its own size when it fits this iPad; smaller when it doesn't.
        let size = SIMD2<Float>(Float(picture.width), Float(picture.height))
        var scale: Float = 1
        while scale > 0.25 {
            let c = StrokeDocument.canvasSize(size: size, scale: scale)
            if canvasFits(width: c.width, height: c.height) { break }
            scale *= 0.8
        }
        library.importPicture(picture, name: name.isEmpty ? library.nextName() : name, scale: scale,
                              surface: SurfaceKind.flat.rawValue, progress: { [weak self] p in
            self?.browser?.setBusy(String(format: "Importing %.0f%%", p * 100))
        }, completion: { [weak self] id in
            guard let self = self else { return }
            self.importing = false
            self.browser?.setBusy(nil)
            self.browser?.refresh()
            guard let id = id else {
                self.showMessage("Could not import", "The file holds no layers Splat can read.")
                return
            }
            self.browserOpen(id)
            if picture.hadBlendModes {
                self.showMessage("Blend modes shown as Normal",
                                 "Some layers in this file use a blend mode other than Normal. Splat shows them as Normal, and writes them as Normal when it exports.")
            }
        })
    }

    // MARK: - Export

    /// Exports the open drawing: JPEG with the paper (a layered scrap's
    /// every layer shown), a transparent PNG, or a Photoshop file of the
    /// transparent picture as one layer (a layered scrap's, its layers).
    private func export(_ format: ExportFormat, from source: UIView) {
        finishPlacing(apply: true)
        guard let r = renderer else { return }
        if format != .jpeg, let s = library.stack(ofLayer: r.document.id) {
            exportLayered(s.id, format: format, from: source)
            return
        }
        let name = r.document.name
        menuButton.isEnabled = false
        r.export(transparent: format != .jpeg) { [weak self] data in
            guard let self = self else { return }
            guard let data = data else {
                self.menuButton.isEnabled = true
                self.showExportFailure()
                return
            }
            guard format == .psd else {
                self.menuButton.isEnabled = true
                self.share(data, format: format, from: source)
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let psd = Self.psd(fromPNG: data, layerName: name)
                DispatchQueue.main.async {
                    self.menuButton.isEnabled = true
                    guard let psd = psd else { self.showExportFailure(); return }
                    self.share(psd, format: format, from: source)
                }
            }
        }
    }

    /// A Photoshop file of a transparent PNG: one layer, and the same
    /// picture as its merged image.
    private static func psd(fromPNG data: Data, layerName: String) -> Data? {
        guard let image = LayerPictures.read(data) else { return nil }
        let w = image.width, h = image.height
        let row = PSDFile.OutRow(name: layerName.isEmpty ? "Layer 1" : layerName, hidden: false, opacity: 1,
                                 expanded: true, picture: image, rows: nil)
        return PSDFile.write(width: w, height: h, rows: [row],
                             composite: LayerPictures.pixels(image, width: w, height: h))
    }

    /// A layered scrap's PNG (its shown layers flattened) or PSD (its
    /// layers and folders), at the picture's size, from the layers'
    /// pictures (the open layer's brought up to date first).
    private func exportLayered(_ id: UUID, format: ExportFormat, from source: UIView) {
        guard format != .jpeg else { return }
        menuButton.isEnabled = false
        browser?.setBusy("Preparing export")
        let done: (Data?) -> Void = { [weak self, weak source] data in
            guard let self = self else { return }
            self.menuButton.isEnabled = true
            self.browser?.setBusy(nil)
            guard let data = data else { self.showExportFailure(); return }
            self.share(data, format: format, from: source ?? self.view)
        }
        refreshLayerPicture { [weak self] in
            guard let self = self, let s = self.library.stack(id) else { done(nil); return }
            let w = s.width, h = s.height
            self.library.readLayerPictures(s.layerIDs) { pictures in
                let shown = s.paintOrder.filter { $0.shown }.compactMap { l in
                    pictures[l.id].map { (image: $0, opacity: l.opacity) }
                }
                let composite = LayerPictures.flatten(shown, width: w, height: h)
                var data: Data?
                if format == .png {
                    data = LayerPictures.image(premultiplied: composite, width: w, height: h).flatMap { LayerPictures.png($0) }
                } else {
                    func rows(_ nodes: [LayerNode]) -> [PSDFile.OutRow] {
                        nodes.map { n in
                            PSDFile.OutRow(name: n.name, hidden: n.hidden, opacity: n.opacity, expanded: n.expanded,
                                           picture: n.isFolder ? nil : pictures[n.id],
                                           rows: n.isFolder ? rows(n.children) : nil)
                        }
                    }
                    data = PSDFile.write(width: w, height: h, rows: rows(s.rows), composite: composite)
                }
                DispatchQueue.main.async { done(data) }
            }
        }
    }

    /// Writes an export to a file and offers it to share.
    private func share(_ data: Data, format: ExportFormat, from source: UIView) {
        let stamp = Self.fileStamp.string(from: Date())
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Splat \(stamp).\(format.fileExtension)")
        do {
            try data.write(to: url)
        } catch {
            showExportFailure()
            return
        }
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = source
        share.popoverPresentationController?.sourceRect = source.bounds
        present(share, animated: true)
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

extension CanvasViewController: UIPencilInteractionDelegate {
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        pencilDoubleTapped()
    }

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        pencilDoubleTapped()
    }
}

/// Canvas settings, shown as a popover under the Canvas button: a tab per
/// kind of setting (background, scale), each with its own page of controls.
/// The controls belong to the canvas view controller; this only lays them
/// out. Add a tab by passing another (title, page).
extension CanvasViewController: UIDropInteractionDelegate {
    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        session.canLoadObjects(ofClass: UIImage.self)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: editsEnabled && canvasShowing && presentedViewController == nil ? .copy : .forbidden)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        let point = session.location(in: interaction.view ?? view)
        // Delivered on the main queue.
        _ = session.loadObjects(ofClass: UIImage.self) { [weak self] items in
            guard let image = items.compactMap({ $0 as? UIImage }).first else { return }
            self?.placeImage(image, at: point)
        }
    }
}

extension CanvasViewController: UIGestureRecognizerDelegate {
    // A resting palm is not a finger held still: skip only contacts far
    // broader than a fingertip. (A fingertip pressed and held reports a
    // radius of 20 to 40 points; the first cut-off, 30, turned most of
    // them away, so the eyedropper never started.)
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // The stamp's own touches (on it, or the Pencil) are the stamp's.
        if stampMode && stampOverlay.claims(touch) { return false }
        // A palm resting while the Pencil draws neither picks a colour nor
        // slides the page.
        guard g is UILongPressGestureRecognizer || g === panGesture else { return true }
        return touch.majorRadius - touch.majorRadiusTolerance < 55
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === panGesture {
            // One finger slides the page except with the move or cut tool,
            // where it drags or cuts (setMode asks for two there); two
            // fingers always slide it. Never while the Pencil draws or drags.
            guard canvasView?.isDrawing != true, renderer?.isMoving != true else { return false }
            return g.numberOfTouches >= 2 || (!moveMode && !cutMode)
        }
        if g === twistGesture { return canvasView?.isDrawing != true }
        guard g is UILongPressGestureRecognizer else { return true }
        // Not while the Pencil draws, nor in move mode (a finger drags there).
        return canvasView?.isDrawing != true && renderer?.isMoving != true && brushActive && !placing
    }

    // Two fingers turn and slide the page at once.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === panGesture && other === twistGesture) || (g === twistGesture && other === panGesture)
    }
}

/// The eyedropper's ring around the finger: the colour under it on top,
/// the current colour below.
final class EyedropperLoupe: UIView {
    private let picked = CAShapeLayer()
    private let current = CAShapeLayer()
    private let rims = CAShapeLayer()

    init(diameter: CGFloat = 112) {
        super.init(frame: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        isUserInteractionEnabled = false
        let ring: CGFloat = 18
        let centre = CGPoint(x: diameter / 2, y: diameter / 2)
        let radius = diameter / 2 - ring / 2 - 2
        // UIKit angles run clockwise from +x: pi to 2 pi is the top half.
        for (half, from, to) in [(picked, CGFloat.pi, 2 * CGFloat.pi), (current, CGFloat(0), CGFloat.pi)] {
            half.path = UIBezierPath(arcCenter: centre, radius: radius, startAngle: from, endAngle: to,
                                     clockwise: true).cgPath
            half.fillColor = nil
            half.lineWidth = ring
            layer.addSublayer(half)
        }
        let edges = UIBezierPath(arcCenter: centre, radius: radius + ring / 2, startAngle: 0,
                                 endAngle: 2 * .pi, clockwise: true)
        edges.append(UIBezierPath(arcCenter: centre, radius: radius - ring / 2, startAngle: 0,
                                  endAngle: 2 * .pi, clockwise: true))
        rims.path = edges.cgPath
        rims.fillColor = nil
        rims.strokeColor = UIColor.white.cgColor
        rims.lineWidth = 1.5
        layer.addSublayer(rims)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 4
        layer.shadowOffset = .zero
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(new: UIColor, old: UIColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picked.strokeColor = new.cgColor
        current.strokeColor = old.cgColor
        CATransaction.commit()
    }
}

/// The mixing tray's ring around the last sampled spot: taps inside the
/// circle (a little past its line) are its own.
final class SampleRing: UIView {
    override func point(inside p: CGPoint, with event: UIEvent?) -> Bool {
        hypot(p.x - bounds.midX, p.y - bounds.midY) <= bounds.width / 2 + 6
    }
}

/// Beside the eyedropper's loupe: the canvas around it, magnified (each
/// canvas pixel a little square), with the spot read marked in the middle.
final class EyedropperMagnifier: UIView {
    /// How much larger than the canvas shows it.
    static let zoom: CGFloat = 4
    private let picture = UIImageView()
    private let mark = CAShapeLayer()

    init(diameter: CGFloat = 112) {
        super.init(frame: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        isUserInteractionEnabled = false
        picture.frame = bounds
        picture.layer.cornerRadius = diameter / 2
        picture.layer.masksToBounds = true
        picture.layer.magnificationFilter = .nearest
        picture.layer.borderColor = UIColor.white.cgColor
        picture.layer.borderWidth = 2
        picture.backgroundColor = UIColor(white: 0.17, alpha: 1)
        addSubview(picture)
        // A small ring, white over a dark edge, where the colour is read.
        let r: CGFloat = 6
        mark.path = UIBezierPath(ovalIn: CGRect(x: diameter / 2 - r, y: diameter / 2 - r, width: 2 * r, height: 2 * r)).cgPath
        mark.fillColor = nil
        mark.strokeColor = UIColor.white.cgColor
        mark.lineWidth = 1.5
        mark.shadowColor = UIColor.black.cgColor
        mark.shadowOpacity = 0.6
        mark.shadowRadius = 1
        mark.shadowOffset = .zero
        layer.addSublayer(mark)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 4
        layer.shadowOffset = .zero
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ image: CGImage) { picture.image = UIImage(cgImage: image) }
    func clear() { picture.image = nil }
}

// MARK: - Canvas settings: the paper

/// A paper kept from the canvas settings, for any drawing (PaperPresets.json).
struct PaperPreset: Codable, Equatable {
    var name: String
    var surface: SurfaceKind
}

enum PaperPresets {
    static func load() -> [PaperPreset] {
        guard let url = ToolPreset.settingsFile("PaperPresets.json"), let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([PaperPreset].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [PaperPreset]) {
        guard let url = ToolPreset.settingsFile("PaperPresets.json"),
              let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// The paper's colour as the canvas shows it (SplatCore's
    /// customPaperWhite), sRGB.
    static func paperColor(_ s: SurfaceKind) -> UIColor {
        let p = s.asCustom
        let t = CGFloat(p.grain) / CGFloat(SurfaceKind.maxGrain)
        func mix(_ a: [CGFloat], _ b: [CGFloat], _ f: CGFloat) -> [CGFloat] { zip(a, b).map { $0 + ($1 - $0) * f } }
        var c = p.dark ? mix([0.145, 0.157, 0.173], [0.157, 0.157, 0.165], t)
                       : mix([0.976, 0.976, 0.966], [0.965, 0.950, 0.912], t)
        let k = CGFloat(p.tint) / CGFloat(SurfaceKind.maxTint)
        if k > 0 {
            let hue = hueColor(CGFloat(p.hue) / CGFloat(SurfaceKind.hues))
            if p.dark {
                c = mix(c, zip(c, hue).map { $0 * 0.55 + $1 * 0.20 }, k)
            } else {
                c = zip(c, hue).map { $0 * (1 - 0.42 * k * (1 - $1)) }
            }
        }
        return UIColor(red: c[0], green: c[1], blue: c[2], alpha: 1)
    }

    static func hueColor(_ h: CGFloat) -> [CGFloat] {
        let f = (h - floor(h)) * 6
        return [abs(f - 3) - 1, 2 - abs(f - 2), 2 - abs(f - 4)].map { min(max($0, 0), 1) }
    }

    /// A small picture of the paper: its colour, its grain as speckle and
    /// its pattern.
    static func swatch(_ s: SurfaceKind, size: CGSize) -> UIImage {
        let p = s.asCustom
        let format = UIGraphicsImageRendererFormat.default()
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let g = ctx.cgContext
            let rect = CGRect(origin: .zero, size: size)
            paperColor(p).setFill()
            g.fill(rect)
            // Grain: speckle, the same each time.
            var seed: UInt32 = 2_463_534_242
            func next() -> CGFloat {
                seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
                return CGFloat(seed % 10_000) / 10_000
            }
            let grain = CGFloat(p.grain) / CGFloat(SurfaceKind.maxGrain)
            if grain > 0 {
                let n = Int(size.width * size.height / 14)
                for _ in 0..<n {
                    let x = next() * size.width, y = next() * size.height, r = 0.6 + 1.6 * next() * grain
                    let shade: CGFloat = next() < 0.5 ? 0 : 1
                    UIColor(white: shade, alpha: 0.10 * grain).setFill()
                    g.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
                }
            }
            let rule = p.pattern == .dot
                ? (p.dark ? UIColor(red: 0.36, green: 0.38, blue: 0.41, alpha: 1)
                          : UIColor(red: 0.62, green: 0.65, blue: 0.70, alpha: 1))
                : (p.dark ? UIColor(red: 0.24, green: 0.33, blue: 0.42, alpha: 1)
                          : UIColor(red: 0.56, green: 0.74, blue: 0.88, alpha: 1))
            rule.withAlphaComponent(CGFloat(p.patternOpacity) / 100).set()
            g.setLineWidth(0.75)
            let pitch = 8 * CGFloat(p.spacingScale)
            switch p.pattern {
            case .none:
                break
            case .grid:
                var x = pitch / 2
                while x < size.width { g.move(to: CGPoint(x: x, y: 0)); g.addLine(to: CGPoint(x: x, y: size.height)); x += pitch }
                var y = pitch / 2
                while y < size.height { g.move(to: CGPoint(x: 0, y: y)); g.addLine(to: CGPoint(x: size.width, y: y)); y += pitch }
                g.strokePath()
            case .lines:
                var y = pitch * 0.9
                while y < size.height { g.move(to: CGPoint(x: 0, y: y)); g.addLine(to: CGPoint(x: size.width, y: y)); y += pitch * 1.1 }
                g.strokePath()
            case .dot:
                var y = pitch / 2
                while y < size.height {
                    var x = pitch / 2
                    while x < size.width { g.fillEllipse(in: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)); x += pitch }
                    y += pitch
                }
            case .isometric:
                var x: CGFloat = 0
                while x < size.width { g.move(to: CGPoint(x: x, y: 0)); g.addLine(to: CGPoint(x: x, y: size.height)); x += pitch }
                // Rules at 30 degrees either way through the same crossings.
                let rise = tan(CGFloat.pi / 6)
                let step = pitch / cos(CGFloat.pi / 6)
                var c = -size.width * rise
                while c < size.height + size.width * rise {
                    g.move(to: CGPoint(x: 0, y: c)); g.addLine(to: CGPoint(x: size.width, y: c + size.width * rise))
                    g.move(to: CGPoint(x: 0, y: c)); g.addLine(to: CGPoint(x: size.width, y: c - size.width * rise))
                    c += step
                }
                g.strokePath()
            }
        }
    }
}

/// The paper's part of the canvas settings: a page each for its tint,
/// texture, pattern and appearance (light or dark), and the presets under
/// them, shared by every drawing. Sliders change the paper as they move.
final class PaperControls: NSObject {
    var onChange: ((SurfaceKind) -> Void)?
    /// Presents the presets' name prompts.
    weak var host: UIViewController?
    private(set) var surface = SurfaceKind.flat.asCustom

    /// Tint, Texture and Appearance, one under the other.
    let paperPage = UIStackView()
    let patternPage = UIStackView()
    let presetsView = UIStackView()
    /// Called when a page's height changes (the pattern's spacing shown
    /// or hidden).
    var onResize: (() -> Void)?

    private let hueSlider = UISlider()
    private let tintSlider = UISlider()
    private let tintSwatch = UIView()
    private let grainSlider = UISlider()
    private let patternControl = UISegmentedControl(items: ["None", "Grid", "Dot", "Lines", "Isometric"])
    private let spacingSlider = UISlider()
    private let spacingLabel = UILabel()
    private var spacingRow = UIView()
    private let opacitySlider = UISlider()
    private let opacityLabel = UILabel()
    private var opacityRow = UIView()
    private let toneControl = UISegmentedControl(items: ["Light", "Dark"])
    private let presetStack = UIStackView()
    private let presetEmpty = UILabel()
    private var presets = PaperPresets.load()

    var isEnabled = true {
        didSet {
            let controls: [UIControl] = [hueSlider, tintSlider, grainSlider, spacingSlider, opacitySlider,
                                         patternControl, toneControl]
            for c in controls { c.isEnabled = isEnabled }
            spacingSlider.isEnabled = isEnabled && surface.pattern != .none
            opacitySlider.isEnabled = isEnabled && surface.pattern != .none
            presetStack.isUserInteractionEnabled = isEnabled
        }
    }

    override init() {
        super.init()
        build()
        show(surface)
    }

    private static func caption(_ text: String, width: CGFloat? = nil) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .systemFont(ofSize: 13)
        l.textColor = .secondaryLabel
        l.setContentHuggingPriority(.required, for: .horizontal)
        if let w = width { l.widthAnchor.constraint(equalToConstant: w).isActive = true }
        return l
    }

    private static func row(_ views: [UIView]) -> UIStackView {
        let r = UIStackView(arrangedSubviews: views)
        r.axis = .horizontal
        r.spacing = 10
        r.alignment = .center
        return r
    }

    private func page(_ s: UIStackView, _ rows: [UIView]) {
        for r in rows { s.addArrangedSubview(r) }
        s.axis = .vertical
        s.spacing = 10
    }

    /// A section's name over its controls, inside a tab (smaller than the
    /// tabs, so the two layers read apart).
    private static func heading(_ text: String, accessory: UIView? = nil) -> UIView {
        let l = UILabel()
        l.text = text.uppercased()
        l.font = .systemFont(ofSize: 12, weight: .semibold)
        l.textColor = .secondaryLabel
        l.accessibilityTraits = .header
        guard let a = accessory else { return l }
        return row([l, UIView(), a])
    }

    private static func section(_ name: String, accessory: UIView? = nil, _ content: [UIView]) -> UIStackView {
        let s = UIStackView(arrangedSubviews: [heading(name, accessory: accessory)] + content)
        s.axis = .vertical
        s.spacing = 6
        return s
    }

    /// A slider with its name above it, for two side by side.
    private static func cell(_ name: String, _ slider: UISlider) -> UIStackView {
        let c = UIStackView(arrangedSubviews: [caption(name), slider])
        c.axis = .vertical
        c.alignment = .fill
        c.spacing = 2
        return c
    }

    private func build() {
        // Tint: a hue round the wheel and how strongly the paper takes it.
        hueSlider.minimumValue = 0
        hueSlider.maximumValue = Float(SurfaceKind.hues - 1)
        let rainbow = Self.rainbow(width: 240)
        hueSlider.setMinimumTrackImage(rainbow, for: .normal)
        hueSlider.setMaximumTrackImage(rainbow, for: .normal)
        tintSlider.minimumValue = 0
        tintSlider.maximumValue = Float(SurfaceKind.maxTint)
        tintSwatch.layer.cornerRadius = 9
        tintSwatch.layer.borderWidth = 1
        tintSwatch.layer.borderColor = UIColor.separator.cgColor
        tintSwatch.widthAnchor.constraint(equalToConstant: 18).isActive = true
        tintSwatch.heightAnchor.constraint(equalToConstant: 18).isActive = true
        let tintSliders = UIStackView(arrangedSubviews: [Self.cell("Hue", hueSlider), Self.cell("Strength", tintSlider)])
        tintSliders.distribution = .fillEqually
        tintSliders.spacing = 18

        // Texture: smooth bristol to cold-press watercolour.
        grainSlider.minimumValue = 0
        grainSlider.maximumValue = Float(SurfaceKind.maxGrain)

        // Paper: Tint, Texture and Appearance under one tab.
        page(paperPage, [
            Self.section("Tint", accessory: tintSwatch, [tintSliders]),
            Self.section("Texture", [Self.row([Self.caption("Smooth"), grainSlider, Self.caption("Cold press")])]),
            Self.section("Appearance", [toneControl]),
        ])
        paperPage.spacing = 16

        // Pattern, and its spacing (graph, dot, lines, isometric); no
        // spacing for None.
        spacingSlider.minimumValue = 0
        spacingSlider.maximumValue = Float(SurfaceKind.maxSpacing)
        spacingLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        spacingLabel.textAlignment = .right
        spacingLabel.widthAnchor.constraint(equalToConstant: 48).isActive = true
        spacingRow = Self.row([Self.caption("Spacing", width: 58), spacingSlider, spacingLabel])
        // How strongly the pattern is printed.
        opacitySlider.minimumValue = 0
        opacitySlider.maximumValue = 100
        opacityLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        opacityLabel.textAlignment = .right
        opacityLabel.widthAnchor.constraint(equalToConstant: 48).isActive = true
        opacityRow = Self.row([Self.caption("Opacity", width: 58), opacitySlider, opacityLabel])
        page(patternPage, [patternControl, spacingRow, opacityRow])
        patternPage.spacing = 14

        for s in [hueSlider, tintSlider, grainSlider, spacingSlider, opacitySlider] {
            s.addTarget(self, action: #selector(changed), for: .valueChanged)
        }
        patternControl.addTarget(self, action: #selector(changed), for: .valueChanged)
        toneControl.addTarget(self, action: #selector(changed), for: .valueChanged)

        // Presets: kept papers, for any drawing, with Save Paper beside them.
        var saveConfig = UIButton.Configuration.tinted()
        saveConfig.image = UIImage(systemName: "plus")
        saveConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        saveConfig.imagePadding = 5
        saveConfig.cornerStyle = .capsule
        var saveTitle = AttributedString("Save Paper")
        saveTitle.font = .systemFont(ofSize: 14, weight: .medium)
        saveConfig.attributedTitle = saveTitle
        let save = UIButton(configuration: saveConfig)
        save.addTarget(self, action: #selector(saveTapped), for: .touchUpInside)
        save.setContentHuggingPriority(.required, for: .horizontal)
        save.setContentCompressionResistancePriority(.required, for: .horizontal)
        presetStack.axis = .horizontal
        presetStack.spacing = 10
        presetStack.alignment = .top
        presetEmpty.text = "Save this paper to use it in any drawing."
        presetEmpty.font = .systemFont(ofSize: 13)
        presetEmpty.textColor = .secondaryLabel
        presetEmpty.numberOfLines = 2
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        presetStack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(presetStack)
        NSLayoutConstraint.activate([
            presetStack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            presetStack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            presetStack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            presetStack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            presetStack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 62),
        ])
        let rule = UIView()
        rule.backgroundColor = .separator
        rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
        let presetRow = Self.row([presetEmpty, scroll, save])
        presetRow.spacing = 12
        presetsView.axis = .vertical
        presetsView.spacing = 12
        for v in [rule, presetRow] { presetsView.addArrangedSubview(v) }
        rebuildPresets()
    }

    private static func rainbow(width: CGFloat) -> UIImage {
        let size = CGSize(width: width, height: 6)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            let n = 48
            for i in 0..<n {
                let c = PaperPresets.hueColor(CGFloat(i) / CGFloat(n))
                UIColor(red: c[0], green: c[1], blue: c[2], alpha: 1).setFill()
                ctx.fill(CGRect(x: width * CGFloat(i) / CGFloat(n), y: 0, width: width / CGFloat(n) + 1, height: 6))
            }
        }
        return image.resizableImage(withCapInsets: .zero, resizingMode: .stretch)
    }

    /// Sets the controls to `s` (as the settings see it), sending nothing.
    func show(_ s: SurfaceKind) {
        surface = s.asCustom
        hueSlider.value = Float(surface.hue)
        tintSlider.value = Float(surface.tint)
        grainSlider.value = Float(surface.grain)
        patternControl.selectedSegmentIndex = surface.pattern.rawValue
        spacingSlider.value = Float(surface.spacing)
        opacitySlider.value = Float(surface.patternOpacity)
        toneControl.selectedSegmentIndex = surface.dark ? 1 : 0
        refreshLabels()
    }

    private func refreshLabels() {
        tintSwatch.backgroundColor = PaperPresets.paperColor(surface)
        spacingLabel.text = String(format: "%.2g×", surface.spacingScale)
        opacityLabel.text = "\(surface.patternOpacity)%"
        spacingSlider.isEnabled = isEnabled && surface.pattern != .none
        opacitySlider.isEnabled = isEnabled && surface.pattern != .none
        let hide = surface.pattern == .none
        if spacingRow.isHidden != hide {
            spacingRow.isHidden = hide
            opacityRow.isHidden = hide
            onResize?()
        }
    }

    @objc private func changed() {
        let next = SurfaceKind(grain: Int(grainSlider.value.rounded()),
                               pattern: SurfaceKind.Pattern(rawValue: patternControl.selectedSegmentIndex) ?? .none,
                               spacing: Int(spacingSlider.value.rounded()),
                               hue: Int(hueSlider.value.rounded()), tint: Int(tintSlider.value.rounded()),
                               dark: toneControl.selectedSegmentIndex == 1,
                               patternOpacity: Int(opacitySlider.value.rounded()))
        guard next != surface else { return }
        surface = next
        refreshLabels()
        onChange?(next)
    }

    private func apply(_ preset: PaperPreset) {
        show(preset.surface)
        onChange?(surface)
    }

    private func rebuildPresets() {
        for v in presetStack.arrangedSubviews { v.removeFromSuperview() }
        presetEmpty.isHidden = !presets.isEmpty
        presetStack.superview?.isHidden = presets.isEmpty
        for (i, preset) in presets.enumerated() {
            let tile = UIButton(type: .custom)
            tile.accessibilityLabel = preset.name
            let image = UIImageView(image: PaperPresets.swatch(preset.surface, size: CGSize(width: 64, height: 40)))
            image.layer.cornerRadius = 6
            image.layer.borderWidth = 1
            image.layer.borderColor = UIColor.separator.cgColor
            image.clipsToBounds = true
            let name = UILabel()
            name.text = preset.name
            name.font = .systemFont(ofSize: 11)
            name.textColor = .secondaryLabel
            name.textAlignment = .center
            name.lineBreakMode = .byTruncatingTail
            for v in [image, name] {
                v.isUserInteractionEnabled = false
                v.translatesAutoresizingMaskIntoConstraints = false
                tile.addSubview(v)
            }
            NSLayoutConstraint.activate([
                tile.widthAnchor.constraint(equalToConstant: 64),
                tile.heightAnchor.constraint(equalToConstant: 60),
                image.topAnchor.constraint(equalTo: tile.topAnchor),
                image.leadingAnchor.constraint(equalTo: tile.leadingAnchor),
                image.trailingAnchor.constraint(equalTo: tile.trailingAnchor),
                image.heightAnchor.constraint(equalToConstant: 40),
                name.topAnchor.constraint(equalTo: image.bottomAnchor, constant: 3),
                name.leadingAnchor.constraint(equalTo: tile.leadingAnchor),
                name.trailingAnchor.constraint(equalTo: tile.trailingAnchor),
            ])
            tile.addAction(UIAction { [weak self] _ in self?.apply(preset) }, for: .touchUpInside)
            tile.addInteraction(UIContextMenuInteraction(delegate: self))
            tile.tag = i
            presetStack.addArrangedSubview(tile)
        }
    }

    @objc private func saveTapped() {
        let alert = UIAlertController(title: "Save Paper", message: "For any drawing, from the canvas settings.",
                                      preferredStyle: .alert)
        alert.addTextField { $0.text = "Paper \(self.presets.count + 1)"; $0.clearButtonMode = .whileEditing }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
            guard let self = self else { return }
            let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces) ?? ""
            self.presets.append(PaperPreset(name: name.isEmpty ? "Paper \(self.presets.count + 1)" : name,
                                            surface: self.surface))
            PaperPresets.save(self.presets)
            self.rebuildPresets()
        })
        host?.present(alert, animated: true)
    }

    private func rename(_ i: Int) {
        guard i < presets.count else { return }
        let alert = UIAlertController(title: "Rename Paper", message: nil, preferredStyle: .alert)
        alert.addTextField { $0.text = self.presets[i].name; $0.clearButtonMode = .whileEditing }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Rename", style: .default) { [weak self, weak alert] _ in
            guard let self = self, i < self.presets.count else { return }
            let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !name.isEmpty else { return }
            self.presets[i].name = name
            PaperPresets.save(self.presets)
            self.rebuildPresets()
        })
        host?.present(alert, animated: true)
    }
}

extension PaperControls: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let i = interaction.view?.tag, i < presets.count else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Update to This Paper", image: UIImage(systemName: "arrow.triangle.2.circlepath")) { _ in
                    guard let self = self, i < self.presets.count else { return }
                    self.presets[i].surface = self.surface
                    PaperPresets.save(self.presets)
                    self.rebuildPresets()
                },
                UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in self?.rename(i) },
                UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    guard let self = self, i < self.presets.count else { return }
                    self.presets.remove(at: i)
                    PaperPresets.save(self.presets)
                    self.rebuildPresets()
                },
            ])
        }
    }
}

/// The canvas settings: a row of tabs (Paper, Pattern, Scale) with an
/// icon each, the selected one lit as the transform tray lights its tools;
/// the selected tab's page under them, its sections headed in small
/// capitals; and the paper presets under every tab. Dark and nearly opaque,
/// like the app's trays, so its blue controls stand out.
/// A notebook's canvas drawn to its shape, for the Scale tab: the open
/// spread with its fold, the whole canvas's size along its edges and one
/// page's size inside the left page, in pixels and, for a notebook made
/// to a print size, inches.
private final class CanvasDiagramView: UIView {
    var canvas = (width: 1, height: 1) { didSet { update() } }
    /// Dots per inch (nil: no print size, so pixels only).
    var dpi: Float? { didSet { update() } }

    private static let height: CGFloat = 220

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    private func inches(_ px: Int) -> String? {
        guard let d = dpi, d > 0 else { return nil }
        let v = Double(px) / Double(d)
        let t = v == v.rounded() ? "\(Int(v))" : String(format: "%.2f", v)
            .replacingOccurrences(of: "\\.?0+$", with: "", options: .regularExpression)
        return t
    }

    private func size(_ w: Int, _ h: Int) -> (px: String, inch: String?) {
        let px = "\(w) × \(h) px"
        guard let iw = inches(w), let ih = inches(h) else { return (px, nil) }
        return (px, "\(iw) × \(ih) in")
    }

    private func length(_ px: Int) -> String {
        inches(px).map { "\(px) px · \($0) in" } ?? "\(px) px"
    }

    private func update() {
        let c = size(canvas.width, canvas.height)
        let p = size(canvas.width / 2, canvas.height)
        accessibilityLabel = "Canvas \(c.px)\(c.inch.map { ", \($0)" } ?? ""). Page \(p.px)\(p.inch.map { ", \($0)" } ?? "")"
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let small = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let dim: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: UIColor.secondaryLabel]
        // Room for the width above and the height on the left.
        let area = bounds.inset(by: UIEdgeInsets(top: 26, left: 30, bottom: 6, right: 30))
        let aspect = CGFloat(canvas.width) / CGFloat(max(1, canvas.height))
        var w = area.width, h = w / aspect
        if h > area.height { h = area.height; w = h * aspect }
        let spread = CGRect(x: area.midX - w / 2, y: area.minY, width: w, height: h).integral

        // The paper and its fold.
        UIColor.white.withAlphaComponent(0.08).setFill()
        UIBezierPath(rect: spread).fill()
        let left = CGRect(x: spread.minX, y: spread.minY, width: spread.width / 2, height: spread.height)
        tintColor.withAlphaComponent(0.18).setFill()
        UIBezierPath(rect: left).fill()
        UIColor.secondaryLabel.setStroke()
        let edge = UIBezierPath(rect: spread.insetBy(dx: 0.5, dy: 0.5))
        edge.lineWidth = 1
        edge.stroke()
        let fold = UIBezierPath()
        fold.move(to: CGPoint(x: spread.midX, y: spread.minY))
        fold.addLine(to: CGPoint(x: spread.midX, y: spread.maxY))
        fold.setLineDash([4, 3], count: 2, phase: 0)
        fold.lineWidth = 1
        fold.stroke()

        // The canvas's width above it, its height up its left side.
        func dimension(from a: CGPoint, to b: CGPoint) {
            let line = UIBezierPath()
            line.move(to: a)
            line.addLine(to: b)
            line.lineWidth = 1
            UIColor.tertiaryLabel.setStroke()
            line.stroke()
        }
        let top = spread.minY - 8
        dimension(from: CGPoint(x: spread.minX, y: top), to: CGPoint(x: spread.maxX, y: top))
        for x in [spread.minX, spread.maxX] {
            dimension(from: CGPoint(x: x, y: top - 4), to: CGPoint(x: x, y: top + 4))
        }
        let wText = length(canvas.width) as NSString
        let wSize = wText.size(withAttributes: dim)
        let wRect = CGRect(x: spread.midX - wSize.width / 2 - 6, y: top - wSize.height / 2,
                           width: wSize.width + 12, height: wSize.height)
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fill(wRect)
        ctx.restoreGState()
        wText.draw(at: CGPoint(x: wRect.minX + 6, y: wRect.minY), withAttributes: dim)

        let side = spread.minX - 8
        dimension(from: CGPoint(x: side, y: spread.minY), to: CGPoint(x: side, y: spread.maxY))
        for y in [spread.minY, spread.maxY] {
            dimension(from: CGPoint(x: side - 4, y: y), to: CGPoint(x: side + 4, y: y))
        }
        let hText = length(canvas.height) as NSString
        let hSize = hText.size(withAttributes: dim)
        ctx.saveGState()
        ctx.translateBy(x: side, y: spread.midY)
        ctx.rotate(by: -.pi / 2)
        let hRect = CGRect(x: -hSize.width / 2 - 6, y: -hSize.height / 2, width: hSize.width + 12, height: hSize.height)
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fill(hRect)
        ctx.restoreGState()
        hText.draw(at: CGPoint(x: hRect.minX + 6, y: hRect.minY), withAttributes: dim)
        ctx.restoreGState()

        // One page's size, in the left page.
        let page = size(canvas.width / 2, canvas.height)
        let body: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: UIColor.label]
        let head: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 13, weight: .semibold),
                                                   .foregroundColor: UIColor.label]
        var lines: [(String, [NSAttributedString.Key: Any])] = [("Page", head), (page.px, body)]
        if let inch = page.inch { lines.append((inch, body)) }
        let sizes = lines.map { ($0.0 as NSString).size(withAttributes: $0.1) }
        var y = left.midY - sizes.reduce(0) { $0 + $1.height + 2 } / 2
        for (l, s) in zip(lines, sizes) {
            (l.0 as NSString).draw(at: CGPoint(x: left.midX - s.width / 2, y: y), withAttributes: l.1)
            y += s.height + 2
        }
    }
}

private final class CanvasSettingsViewController: UIViewController {

    struct Tab {
        let title: String
        let symbol: String
        let page: UIView
    }

    private let tabs: [Tab]
    private let footer: UIView?
    private var tabButtons: [UIButton] = []
    private var selected = 0
    private let stack = UIStackView()
    private static let width: CGFloat = 520

    init(tabs: [Tab], footer: UIView? = nil) {
        self.tabs = tabs
        self.footer = footer
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .popover
        overrideUserInterfaceStyle = .dark
        popoverPresentationController?.backgroundColor = BarView.fill
        preferredContentSize = CGSize(width: Self.width, height: 300)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func tabButton(_ tab: Tab, index: Int) -> UIButton {
        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: tab.symbol)
        c.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        c.imagePadding = 6
        var title = AttributedString(tab.title)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        c.attributedTitle = title
        c.cornerStyle = .capsule
        c.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 16)
        let b = UIButton(configuration: c)
        b.addAction(UIAction { [weak self] _ in self?.select(index) }, for: .touchUpInside)
        return b
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BarView.fill
        tabButtons = tabs.enumerated().map { tabButton($0.element, index: $0.offset) }
        let tabRow = UIStackView(arrangedSubviews: tabButtons + [UIView()])
        tabRow.spacing = 6
        tabRow.alignment = .center
        // Under the tabs, a rule: the tabs above it, the chosen tab's
        // sections below.
        let rule = UIView()
        rule.backgroundColor = .separator
        rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
        let holder = UIView()
        for tab in tabs {
            tab.page.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(tab.page)
            NSLayoutConstraint.activate([
                tab.page.topAnchor.constraint(equalTo: holder.topAnchor),
                tab.page.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                tab.page.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            ])
        }
        pageBottoms = tabs.map { $0.page.bottomAnchor.constraint(equalTo: holder.bottomAnchor) }
        for v in [tabRow, rule, holder] + (footer.map { [$0] } ?? []) { stack.addArrangedSubview(v) }
        stack.axis = .vertical
        stack.spacing = 14
        stack.setCustomSpacing(10, after: tabRow)
        stack.setCustomSpacing(18, after: holder)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: g.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -16),
        ])
        select(selected)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        fitContent()
    }

    /// Each page's bottom held to the holder's while it shows, so the
    /// holder is as tall as the page showing.
    private var pageBottoms: [NSLayoutConstraint] = []

    private func select(_ i: Int) {
        selected = i
        for (k, tab) in tabs.enumerated() {
            tab.page.isHidden = k != i
            if k < pageBottoms.count { pageBottoms[k].isActive = k == i }
        }
        for (k, b) in tabButtons.enumerated() {
            let lit = k == i
            b.configuration?.baseForegroundColor = lit ? .white : .tintColor
            b.configuration?.background.backgroundColor = lit ? .tintColor : .clear
            if lit { b.accessibilityTraits.insert(.selected) } else { b.accessibilityTraits.remove(.selected) }
        }
        fitContent()
    }

    /// The popover as tall as the tab showing.
    func fitContent() {
        guard isViewLoaded else { return }
        let width = Self.width - 32
        let size = stack.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                                                 withHorizontalFittingPriority: .required,
                                                 verticalFittingPriority: .fittingSizeLevel)
        let want = CGSize(width: Self.width, height: ceil(size.height) + 12 + 16)
        if abs(want.height - preferredContentSize.height) > 0.5 { preferredContentSize = want }
    }
}

/// A sidebar button (Move, Cut, a tool), rounded by a mask on its layer
/// so nothing the button styles itself with can square it off; with
/// `squareBottom` only its top corners are round (it meets the tray).
final class SidebarButton: UIButton {
    var corner: CGFloat = 10 { didSet { setNeedsLayout() } }
    var squareBottom = false { didSet { if squareBottom != oldValue { setNeedsLayout() } } }
    private let shape = CAShapeLayer()

    override func layoutSubviews() {
        super.layoutSubviews()
        let corners: UIRectCorner = squareBottom ? [.topLeft, .topRight] : .allCorners
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        shape.path = UIBezierPath(roundedRect: bounds, byRoundingCorners: corners,
                                  cornerRadii: CGSize(width: corner, height: corner)).cgPath
        CATransaction.commit()
        if layer.mask !== shape { layer.mask = shape }
    }
}

/// A view that takes no touches itself, only its subviews do (the space
/// the sidebar slides in, over the canvas).
/// A view that says when it has laid out its subviews.
final class LayoutReportingView: UIView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

final class PassThroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// A group of the top bar's or sidebar's controls, with no tray of its
/// own: the controls sit on the gutter around the canvas, in their dark
/// appearance. Subviews go in `contentView` (itself). `fill` is the
/// colour of the trays that remain (the selected tool's settings, the
/// colour wheel).
final class BarView: UIView {
    static let fill = UIColor(white: 0.25, alpha: 0.97)

    var contentView: UIView { self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        overrideUserInterfaceStyle = .dark
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

// MARK: - Mixing tray

/// The mixing tray in the middle of the top bar: an enamel tray with a
/// small canvas of its own laid over it, painted with ink, oil or the
/// sponge at a fixed size and load (see CanvasViewController.trayTool).
/// Its ink never dries. Only its bottom shows in the bar; pull it down
/// with a finger to see all of it, or push it up for Clean (wipes it)
/// and Collect (saves its main colours).
final class MixingTray: UIView, UIGestureRecognizerDelegate {
    let renderer: Renderer
    let canvas: CanvasView
    /// The colours Collect found, sRGB 0...1, the most of the tray first.
    var onCollect: (([[Float]]) -> Void)?
    private let cleanButton = UIButton(configuration: .gray())
    private let collectButton = UIButton(configuration: .filled())
    /// How far the tray is pulled down (above zero) or pushed up (below).
    private var pull: CGFloat = 0
    private var pullStart: CGFloat = 0
    private var barHeight: CGFloat = 0
    private(set) var trayHeight: CGFloat = 0
    /// The tray's picture as drawn on its canvas: RGBA, straight alpha.
    private var picture: [UInt8] = []
    private var pictureSize = (width: 0, height: 0)
    private var collecting = false

    /// Room for Clean and Collect when the tray is pushed up.
    private static let reveal: CGFloat = 44
    /// Space kept between the tray and the edges of what it shows.
    private static let inset: CGFloat = 4
    /// The ends of the tray (its rounded corners), as a share of its
    /// height: kept as they are when it is narrowed or widened.
    private static let capFraction: CGFloat = 0.22
    /// The well's edge, in from the picture's edge, as a share of its
    /// height: the red rim's inner edge (measured on the picture: 21 of
    /// 638 pixels), so paint goes everywhere inside the rim.
    private static let rimFraction: Float = 21.0 / 638.0

    init?(device: MTLDevice) {
        guard let r = Renderer(device: device) else { return nil }
        renderer = r
        canvas = CanvasView(frame: .zero, device: device)
        super.init(frame: .zero)
        r.neverDries = true
        clipsToBounds = true
        backgroundColor = .clear
        canvas.renderer = r
        canvas.delegate = r
        canvas.isOpaque = false
        canvas.layer.isOpaque = false
        canvas.backgroundColor = .clear
        canvas.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        cleanButton.configuration?.title = "Clean"
        cleanButton.configuration?.cornerStyle = .capsule
        cleanButton.addAction(UIAction { [weak self] _ in self?.clean() }, for: .touchUpInside)
        collectButton.configuration?.title = "Collect"
        collectButton.configuration?.cornerStyle = .capsule
        collectButton.accessibilityHint = "Saves the tray's main colours"
        collectButton.addAction(UIAction { [weak self] _ in self?.collect() }, for: .touchUpInside)
        for b in [cleanButton, collectButton] {
            b.alpha = 0
            addSubview(b)
        }
        addSubview(canvas)
        sampleRing.isHidden = true
        // A tap on it (finger or Pencil) takes that colour again; touches
        // there don't reach the canvas, so it doesn't paint.
        sampleRing.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(sampleTapped)))
        sampleRing.backgroundColor = .clear
        sampleRing.layer.cornerRadius = 14
        sampleRing.layer.borderWidth = 1.5
        sampleRing.layer.borderColor = UIColor(white: 1, alpha: 0.7).cgColor
        sampleRing.layer.shadowColor = UIColor.black.cgColor
        sampleRing.layer.shadowOpacity = 0.2
        sampleRing.layer.shadowRadius = 1
        sampleRing.layer.shadowOffset = .zero
        canvas.addSubview(sampleRing)

        // A finger pulls the tray down or pushes it up (the Pencil paints).
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        for g in [drag, tap] as [UIGestureRecognizer] {
            g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            g.delegate = self
            addGestureRecognizer(g)
        }
        // A finger or the Pencil held still on the tray is the eyedropper.
        // It moves less than a drag needs to start, so the two don't meet.
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.45
        hold.allowableMovement = 8
        hold.cancelsTouchesInView = false
        hold.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                  NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        hold.delegate = self
        addGestureRecognizer(hold)
        accessibilityLabel = "Mixing tray"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Lays the tray out across `width` points from (`x`, `y`), over a
    /// bar `barHeight` tall: its bottom shows in the bar. A new width
    /// gives it a new canvas (the paint on it goes).
    func place(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, barHeight: CGFloat, maxHeight: CGFloat) {
        self.barHeight = barHeight
        let h = min(height, max(maxHeight, barHeight + 20)).rounded()
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        let pw = Int((width * scale).rounded()), ph = Int((h * scale).rounded())
        if (pw, ph) != (pictureSize.width, pictureSize.height), pw > 0, ph > 0 {
            trayHeight = h
            pictureSize = (pw, ph)
            picture = Self.trayPicture(width: pw, height: ph) ?? []
            renderer.setBackdrop(picture.isEmpty ? nil : picture, width: pw, height: ph)
            _ = renderer.newDocument(scale: 1, name: "Mixing tray", size: SIMD2<Float>(Float(pw), Float(ph)))
            sampleRing.isHidden = true
            // The well inside the red rim (the rim is about 3.3% of the
            // picture's height thick, its inner corners rounded about 15%).
            let H = Float(ph)
            let inset = H * Self.rimFraction
            renderer.well = (SIMD4<Float>(inset, inset, Float(pw) - inset, H - inset), H * 0.14)
        }
        pull = min(max(pull, -Self.reveal), maxPull)
        frame = CGRect(x: x, y: y, width: width, height: barHeight + max(pull, 0))
        layoutTray()
        onFrameChanged?()
    }

    /// The tray moved or was pulled down or pushed up (inside the
    /// animation, when it is animated): what peeks out under it follows.
    var onFrameChanged: (() -> Void)?

    /// Where the tray's bottom edge shows, in its superview.
    var bottomEdge: CGFloat { frame.maxY - Self.inset + min(pull, 0) }
    /// Where its bottom edge shows when it sits in the bar, neither pulled
    /// down nor pushed up.
    var restingBottomEdge: CGFloat { frame.minY + barHeight - Self.inset }

    private var maxPull: CGFloat { max(trayHeight + 2 * Self.inset - barHeight, 0) }

    private func layoutTray() {
        let h = bounds.height
        canvas.frame = CGRect(x: 0, y: h - Self.inset - trayHeight + min(pull, 0), width: bounds.width,
                              height: trayHeight)
        let shown = min(max(-pull / Self.reveal, 0), 1)
        let size = CGSize(width: 92, height: 32)
        let cy = h - Self.reveal / 2
        cleanButton.frame = CGRect(x: bounds.midX - size.width - 6, y: cy - size.height / 2,
                                   width: size.width, height: size.height)
        collectButton.frame = CGRect(x: bounds.midX + 6, y: cy - size.height / 2,
                                     width: size.width, height: size.height)
        for b in [cleanButton, collectButton] {
            b.alpha = shown
            b.isUserInteractionEnabled = shown > 0.9
        }
    }

    private func setPull(_ p: CGFloat) {
        pull = p
        var f = frame
        f.size.height = barHeight + max(pull, 0)
        frame = f
        layoutTray()
        onFrameChanged?()
    }

    /// The highest a drag may push the tray: up past the bar to show Clean
    /// and Collect only when the drag starts with the tray in the bar;
    /// from pulled down, no higher than the bar.
    private var pushLimit: CGFloat = 0

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            pullStart = pull
            pushLimit = pull > 0.5 ? 0 : -Self.reveal
        case .changed:
            let t = pullStart + g.translation(in: superview).y
            // A little give past either end.
            let lo = pushLimit, hi = maxPull
            let p = t < lo ? lo - sqrt(lo - t) : t > hi ? hi + sqrt(t - hi) : t
            setPull(p)
        default:
            let p = min(max(pull, pushLimit), maxPull)
            if p < 0 {
                // Pushed up into the buttons: all the way or not at all,
                // whichever it is headed for.
                let aim = pull + g.velocity(in: superview).y * 0.15
                settle(at: aim < -Self.reveal / 2 ? -Self.reveal : 0)
            } else if p != pull {
                // Pulled down: stays where it is let go, back inside the
                // ends after the give.
                settle(at: p)
            }
        }
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        if pull != 0 { settle(at: 0) }
    }

    /// The eyedropper on the tray (see CanvasViewController.eyedropper).
    var onHold: ((UILongPressGestureRecognizer) -> Void)?

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        // The Pencil's dab where it was held goes; the colour is picked.
        if g.state == .began { canvas.abandonStroke() }
        onHold?(g)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // A tap on the sample ring is the ring's (it holds still for the
        // eyedropper all the same).
        if g is UITapGestureRecognizer, touch.view is SampleRing { return false }
        return !(touch.view is UIControl) && !(touch.view?.superview is UIControl)
    }

    /// Back in the bar (the drawings' grid opens, say).
    func putAway() {
        if pull != 0 { settle(at: 0) }
    }

    private func settle(at p: CGFloat) {
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.setPull(p)
        }
    }

    /// The tool the Pencil paints with on the tray, or nil when it takes
    /// none (the pencil, an eraser or a solvent).
    func setTool(_ tool: ToolState?) {
        if let t = tool { renderer.tool = t }
        canvas.drawingEnabled = tool != nil
    }

    /// Clean: all the paint goes.
    func clean() {
        renderer.clear()
        sampleRing.isHidden = true
        settle(at: 0)
    }

    /// A faint white ring around the spot the eyedropper last took a colour
    /// from (a point in the tray's canvas view), until another or Clean.
    private let sampleRing = SampleRing()
    private var sampleColor: UIColor?
    /// The ring was tapped: its colour again.
    var onSampleTapped: ((UIColor) -> Void)?

    func markSample(at p: CGPoint, color: UIColor) {
        let d: CGFloat = 28
        sampleRing.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        sampleRing.center = p
        sampleRing.isHidden = false
        sampleColor = color
    }

    @objc private func sampleTapped() {
        guard !sampleRing.isHidden, let c = sampleColor else { return }
        onSampleTapped?(c)
        // A brief brightening says it took.
        sampleRing.layer.borderColor = UIColor.white.cgColor
        UIView.animate(withDuration: 0.35) {
            self.sampleRing.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
        } completion: { _ in
            UIView.animate(withDuration: 0.25) { self.sampleRing.transform = .identity }
            self.sampleRing.layer.borderColor = UIColor(white: 1, alpha: 0.7).cgColor
        }
    }

    /// Collect: the tray's main colours (up to five) go to the saved colours.
    func collect() {
        guard !collecting else { return }
        collecting = true
        collectButton.isEnabled = false
        let picture = self.picture, size = pictureSize
        renderer.export(transparent: true) { [weak self] data in
            DispatchQueue.global(qos: .userInitiated).async {
                let colors = data.flatMap { MixingTray.mainColors(png: $0, tray: picture, traySize: size) } ?? []
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.collecting = false
                    self.collectButton.isEnabled = true
                    if !colors.isEmpty { self.onCollect?(colors) }
                    self.settle(at: 0)
                }
            }
        }
    }

    // MARK: The picture

    /// The tray's picture at `width` x `height` pixels: its rounded ends
    /// as they are, its middle stretched or squeezed between them. RGBA,
    /// rows top to bottom, sRGB, straight alpha.
    static func trayPicture(width: Int, height: Int) -> [UInt8]? {
        guard let image = UIImage(named: "MixingTray")?.cgImage,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let iw = image.width, ih = image.height
        let cap = Int((CGFloat(ih) * capFraction).rounded())
        let w = CGFloat(width), h = CGFloat(height)
        let end = min((h * capFraction).rounded(), (w / 2).rounded(.down))
        guard iw > 2 * cap, let left = image.cropping(to: CGRect(x: 0, y: 0, width: cap, height: ih)),
              let middle = image.cropping(to: CGRect(x: cap, y: 0, width: iw - 2 * cap, height: ih)),
              let right = image.cropping(to: CGRect(x: iw - cap, y: 0, width: cap, height: ih)) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = bytes.withUnsafeMutableBytes { b in
            guard let ctx = CGContext(data: b.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(left, in: CGRect(x: 0, y: 0, width: end, height: h))
            ctx.draw(middle, in: CGRect(x: end, y: 0, width: w - 2 * end, height: h))
            ctx.draw(right, in: CGRect(x: w - end, y: 0, width: end, height: h))
            return true
        }
        guard drawn else { return nil }
        // Straight alpha, as the display expects it.
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let a = Int(bytes[i + 3])
            guard a > 0, a < 255 else { continue }
            for c in 0..<3 { bytes[i + c] = UInt8(min(Int(bytes[i + c]) * 255 / a, 255)) }
        }
        return bytes
    }

    // MARK: Collect

    /// Up to five colours that cover most of the tray's paint, the most
    /// first (sRGB 0...1): the paint, read small and only where the tray
    /// is, sorted into groups by colour (k-means in Oklab, each pixel
    /// counting as much as there is paint on it).
    static func mainColors(png: Data, tray: [UInt8], traySize: (width: Int, height: Int)) -> [[Float]] {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let rgba = straightRGBA(image) else { return [] }
        let (pixels, iw, ih) = rgba
        // Read small: about 200 pixels across.
        let step = max(1, iw / 200)
        let white = oklab(fromSRGB: SIMD3<Float>(1, 1, 1))
        var lab: [SIMD3<Float>] = [], weight: [Float] = []
        for y in stride(from: step / 2, to: ih, by: step) {
            for x in stride(from: step / 2, to: iw, by: step) {
                // Only paint on the tray itself, not past its rim.
                if traySize.width > 0, tray.count == traySize.width * traySize.height * 4 {
                    let tx = min(x * traySize.width / iw, traySize.width - 1)
                    let ty = min(y * traySize.height / ih, traySize.height - 1)
                    if tray[(ty * traySize.width + tx) * 4 + 3] < 128 { continue }
                    // Nor on the rim (the well is all the brush reaches).
                    let rim = Int(Float(traySize.height) * rimFraction)
                    if tx < rim || ty < rim || tx >= traySize.width - rim || ty >= traySize.height - rim { continue }
                }
                // The colour the marks have on white; how much paint is
                // there: how much it hides (opaque paint) or how far it is
                // from white (ink, which the paper shows through).
                let i = (y * iw + x) * 4
                let rgb = SIMD3<Float>(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2])) / 255
                let c = oklab(fromSRGB: rgb)
                let paint = max(Float(pixels[i + 3]) / 255, min(simd_distance(c, white) / 0.12, 1))
                guard paint > 0.15 else { continue }
                lab.append(c)
                weight.append(paint)
            }
        }
        guard !lab.isEmpty else { return [] }
        // Seeds: the most covered pixel, then each time the pixel farthest
        // from the seeds so far (counting its cover).
        var centres: [SIMD3<Float>] = []
        if let first = weight.indices.max(by: { weight[$0] < weight[$1] }) { centres.append(lab[first]) }
        var nearest = lab.map { simd_distance_squared($0, centres[0]) }
        while centres.count < 5 {
            guard let far = lab.indices.max(by: { nearest[$0] * weight[$0] < nearest[$1] * weight[$1] }),
                  nearest[far] > 1e-6 else { break }
            centres.append(lab[far])
            for i in lab.indices { nearest[i] = min(nearest[i], simd_distance_squared(lab[i], lab[far])) }
        }
        var group = [Int](repeating: 0, count: lab.count)
        var totals = [Float](repeating: 0, count: centres.count)
        for _ in 0..<12 {
            for i in lab.indices {
                var best = 0, bestD = Float.infinity
                for (j, c) in centres.enumerated() {
                    let d = simd_distance_squared(lab[i], c)
                    if d < bestD { bestD = d; best = j }
                }
                group[i] = best
            }
            var sums = [SIMD3<Float>](repeating: .zero, count: centres.count)
            totals = [Float](repeating: 0, count: centres.count)
            for i in lab.indices {
                sums[group[i]] += lab[i] * weight[i]
                totals[group[i]] += weight[i]
            }
            for j in centres.indices where totals[j] > 0 { centres[j] = sums[j] / totals[j] }
        }
        // The biggest groups first; specks and near repeats go.
        let all = totals.reduce(0, +)
        var picked: [SIMD3<Float>] = []
        for j in centres.indices.sorted(by: { totals[$0] > totals[$1] }) where totals[j] >= all * 0.03 {
            if picked.contains(where: { simd_distance($0, centres[j]) < 0.04 }) { continue }
            picked.append(centres[j])
        }
        return picked.map { c in
            let s = srgb(fromOklab: c)
            return [s.x, s.y, s.z].map { min(max($0, 0), 1) }
        }
    }

    /// The image's pixels as 8-bit RGBA with straight (not premultiplied)
    /// alpha, rows top to bottom: an exported tray keeps the colour of
    /// ink even where it hides almost nothing, which drawing it into a
    /// premultiplied context would lose.
    private static func straightRGBA(_ image: CGImage) -> ([UInt8], Int, Int)? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        let info = image.bitmapInfo
        let order = info.intersection(.byteOrderMask)
        let alpha = image.alphaInfo
        if image.bitsPerComponent == 8, image.bitsPerPixel == 32,
           order == [] || order == .byteOrder32Big,
           alpha == .last || alpha == .premultipliedLast || alpha == .noneSkipLast,
           let data = image.dataProvider?.data, let base = CFDataGetBytePtr(data) {
            var out = [UInt8](repeating: 0, count: w * h * 4)
            let row = image.bytesPerRow
            guard CFDataGetLength(data) >= row * h else { return nil }
            for y in 0..<h {
                for x in 0..<w {
                    let s = y * row + x * 4, d = (y * w + x) * 4
                    var a = Int(base[s + 3])
                    if alpha == .noneSkipLast { a = 255 }
                    for c in 0..<3 {
                        let v = Int(base[s + c])
                        out[d + c] = alpha == .premultipliedLast && a > 0 ? UInt8(min(v * 255 / a, 255)) : UInt8(v)
                    }
                    out[d + 3] = UInt8(a)
                }
            }
            return (out, w, h)
        }
        // Another layout: drawn over white (marks that hide little come out
        // paler than they are, but keep their hue).
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var out = [UInt8](repeating: 255, count: w * h * 4)
        let drawn: Bool = out.withUnsafeMutableBytes { b in
            guard let ctx = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        for i in stride(from: 3, to: out.count, by: 4) { out[i] = 0 }
        return (out, w, h)
    }

    private static func oklab(fromSRGB c: SIMD3<Float>) -> SIMD3<Float> {
        func lin(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let r = lin(c.x), g = lin(c.y), b = lin(c.z)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return SIMD3<Float>(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                            1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                            0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    private static func srgb(fromOklab c: SIMD3<Float>) -> SIMD3<Float> {
        let l = c.x + 0.3963377774 * c.y + 0.2158037573 * c.z
        let m = c.x - 0.1055613458 * c.y - 0.0638541728 * c.z
        let s = c.x - 0.0894841775 * c.y - 1.2914855480 * c.z
        let l3 = l * l * l, m3 = m * m * m, s3 = s * s * s
        let r = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let g = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let b = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3
        func enc(_ v: Float) -> Float {
            let v = min(max(v, 0), 1)
            return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
        }
        return SIMD3<Float>(enc(r), enc(g), enc(b))
    }
}

extension CanvasViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        importPhotoshop(at: url)
    }
}

/// The progress under a notebook page's thumbnail while it opens.
final class ThumbProgressView: UIView {
    var progress: CGFloat = 0 { didSet { setNeedsLayout() } }
    private let fill = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 1, alpha: 0.2)
        layer.cornerRadius = 1.5
        clipsToBounds = true
        fill.backgroundColor = .white
        addSubview(fill)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        fill.frame = CGRect(x: 0, y: 0, width: bounds.width * min(max(progress, 0), 1), height: bounds.height)
    }
}
