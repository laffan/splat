# Splat

An iPad painting engine (Swift + Metal) aiming for the tactile realism of Art Set 4's dry and wet media and Fresco's live oils. This first pass covers the engine only:

* **Tools:** ink brush, graphite pencil (soft 4B), oil / heavy-body acrylic
* **Surfaces:** flat white (smooth bristol), graph paper (uncoated, ¼" rule), cold-press watercolor paper
* **Controls:** size slider, ink/paint load slider, ink **water** slider (dilution), the standard iOS colour picker (UIColorWell, which has an RGB sliders tab), seven quick swatches, undo (2 levels), dry, clear
* **Input:** drawing is Apple Pencil only, read at 240 Hz via coalesced touches. Fingers are ignored.

Target device: iPad Pro with M1 (2021), iPadOS 17 or later.

## Build and run

1. Open `Splat.xcodeproj` in Xcode (15 or later).
2. Select the **Splat** target → *Signing & Capabilities* → choose your Team. If Xcode says the bundle identifier is taken, change `org.splatpaint.splat` to anything unique.
3. Pick your iPad as the run destination and press Run.

The Simulator is not a target: the engine needs tier-2 read-write textures. The app does accept mouse input there, though, if you want to click through the UI.

### Pencil and ink swatches

The pressure ramp below uses the same recorded input on Bristol, graph paper and cold-press watercolor paper. The ink brush slows and pauses near the middle, leaving a deeper pool. The original rows use commit `f8c8aa1`.

![Pressure ramp and three ink dilutions across all papers](docs/harness/pencil-ink-swatches.jpg)

The blue touch below lands in a freshly painted amber band. After lift, the film carries colour along the wet paper and leaves a dry stain. All four columns use the same enlarged crop of the CPU render.

![Ink after lift, after a quarter second, after one second and dry](docs/harness/ink-flow-after-lift.png)

## How the engine works

Everything is simulated per pixel on the GPU, at the iPad's native resolution (the canvas is the size of the screen in landscape, e.g. 2732 × 2048 on the 12.9").

### Canvas layers (bottom to top)

| Texture | Contents |
|---|---|
| `paper` | Procedural relief height + absorbency for the chosen surface |
| `base` | Dry reflectance under the wet paint: paper colour, plus anything that has been painted over or dried |
| `oil` | Wet paint colour + volume (thickness). Opaque in proportion to volume |
| `stain` | Ink pigment deposited in the paper, as optical density (a transparent glaze) |
| `ink` / `moist` | Surface water depth + suspended pigment; water held in the paper fibres |
| `surf` | Graphite amount, burnish (compressed tooth), dried paint height |

When paint is laid over ink or graphite, those are folded into the base and the paint colour at that instant. Layer order therefore follows what you actually did (ink over paint glazes it; paint over ink covers it) without a per-pixel layer stack.

### Ink brush

The pointed brush opens with pressure. Travel lays down a connecting film, while time at the measured tip feeds a pool. Both draw from a finite reservoir. Fast strokes from a depleted brush separate into bristle tracks. **Load** determines the available mixture. **Water** increases carrier volume and displaces stock ink. Straight ink still flows, and maximum dilution still leaves a pale wash.

The film follows the combined gradient of depth and paper relief. Each pair of cells exchanges equal amounts of water and suspended pigment in opposite directions. Dye disperses faster inside a deep, connected wash. A second loaded brush can release pigment directly into an already-full pool. The paper takes up water, traps pigment and dries faster at the meniscus. Bristol tends to hold a defined rim, graph paper wicks into exposed fibres, and cold-press collects pigment in its hollows.

### Graphite (4B)

Fine grain stays fixed on the sheet as the point moves. A light touch catches isolated peaks. Firm pressure compresses the tooth and fills the core with nearly black graphite. Tilting the Pencil shifts and widens the contact patch along the barrel. The same force then leaves a lighter, uneven band. Pressing a stationary point can make a dot. Pencil over oil and oil pickup of graphite use the same surface state as the dry stroke.

### Oil / heavy-body acrylic

The brush has its own 128 × 128 paint buffer in brush space, oriented along the stroke. Every dab:

1. Each bristle texel trades paint with the canvas beneath it: it deposits a fraction of what it carries and lifts a fraction of the wet paint. Colours mix with a Kubelka–Munk model in the spectral domain (38 wavelengths, method and data from [spectral.js](https://github.com/rvanwijnen/spectral.js), MIT), so blue + yellow makes green and white + red makes pink.
2. A loaded brush keeps feeding clean paint from its belly until its load runs out. After that it smears, then breaks into dry-brush streaks.
3. Bristles vary in stiffness and clump, so the stroke has streaks and ragged ends. The sides of the footprint lay down more paint (edge ridges).
4. Paint volume becomes relief, lit by a fixed light with a wet-paint gloss.

Every stroke starts with a clean brush loaded with the current colour (as Fresco's *reload* default). Set **Paint** load to 0 to smear existing paint without adding any. As in Fresco, paint stays wet until you press **Dry**, which bakes it into the base and keeps its relief.

### Stroke latency and rendering

* Pencil and ink use the latest coalesced sample at display time. Each 16 × 16 tile examines only the dabs whose oriented contact bounds overlap it. Ordered groups of 32 allow long input bursts to span multiple dispatches.
* Fresh marks can present at the display rate. Wet ink advances around 60 times per second with bounded substeps after a missed refresh. Two GPU slots limit queued work. When both are busy, UIKit keeps collecting samples for the next submission.
* The solver loads a tile and its one-pixel border into threadgroup memory. It reports one byte per dispatched tile. The compositor skips dry simulation tiles and shares neighbouring height samples for lighting.
* Each undo level snapshots 64 × 64 blocks on first write. An interior block occupies 240 KiB across six layers. Dry snapshots only candidate wet ink and oil blocks. Strokes, Dry, Clear, surface changes and Undo execute in input order.

### Measurements

| Controlled case | Result |
|---|---|
| Upright 4B, pressure 0.2 / 0.5 / 1.0, one pass on Bristol | Mean core sRGB values of 204 / 82 / 23 on a 0–255 scale. The original engine gave 183 / 130 / 109 with the same dabs. |
| 50 ms ink touch on Bristol, pressure 0.65 | At 0%, 50% and 100% water, the surface film dried in 0.52, 1.12 and 1.48 s. At full dilution the 60 and 120 Hz integrations agreed to the displayed precision. |
| Blue tracer in a wet cold-press band | At 250 ms, 41% of the tracer had left the blue contact area while staying inside the original band. At 1 s, that fraction reached 59%. |
| 65-dab diagonal input burst, 2732 × 2048 canvas | The old rectangular dispatch scheduled 1,819,025 pixel/dab tests. Tile bins scheduled 84,992 for the identical dabs. These counts measure brush work. Device timings depend on the wet area and presentation queue. |

For an M1 trace, use the **Release** configuration and add `SPLAT_PROFILE=1` under **Edit Scheme → Run → Arguments → Environment Variables**. The Xcode console reports one-second windows of p50/p95 CPU encode time, GPU time, Pencil-down to first presentation, refreshes deferred by a busy GPU, and peak sampled Metal allocation. Compare a single thin line, broad side shading and several intersecting wet strokes at the same canvas size. Instruments’ Metal System Trace shows individual dispatches and missed presentations. The frame budgets are 8.3 ms at 120 Hz and 16.7 ms at 60 Hz.

## Where to tune

| What | Where |
|---|---|
| Per-surface physics (absorbency, surface tension, evaporation, tooth, relief) | `SplatDefaultSurface()` in `Splat/Shaders/SplatTypes.h` |
| Ink flow, pooling, film mobility | `inkBrushDeposit()`, `inkPairFlux()` and `inkStep()` in `SplatCore.h` |
| Ink dilution curve (water slider) | `inkWaterMultiplier()`, `inkPigmentLoad()` in `SplatCore.h` |
| Graphite darkness, saturation, tooth response | `GRAPHITE_*` constants and `pencilDab()` in `SplatCore.h` |
| Oil deposit/pickup rates, refill, opacity, relief | `OIL_*` constants, `oilBristles()`, `oilRefill()` in `SplatCore.h` |
| Colour-mixing weights | `pigmentConcentration()` in `SplatCore.h` |
| Pencil pressure curve, dab spacing, brush load drain | `StrokeEngine.swift` |
| Default sizes, slider ranges, swatches | `CanvasViewController.swift` |

## Verification harness (`harness/`)

Runs the same physics on the CPU on Linux or macOS with clang. `StrokeEngine.swift` generates the dabs from scripted Pencil input (240 Hz samples, 120 Hz frames).

```sh
cd harness
make check                         # mock-compile Kernels.metal
make test                          # stroke scheduling, physical swatches and conservation
make run SWIFTC=/path/to/swiftc    # render all scenarios × surfaces → build/out/*.png
SWIFTC=/path/to/swiftc swiftstubs/typecheck.sh
metal_check/check.sh               # Xcode on a Mac with tier-2 Metal
```

On a Mac, the C++ harness needs Homebrew LLVM (`make CXX=$(brew --prefix llvm)/bin/clang++`) for OpenMP. Sample output is in `docs/harness/`.

The iPadOS build workflow compiles the unsigned Release app and links its Metal library with Xcode. Its offscreen renderer check compares actual pixels through two undo levels, wet ink, oil, Dry and canvas changes on a Metal-capable Mac. The physical M1 iPad trace and in-hand Pencil assessment remain open.

To reproduce the small previews, run `build/strokegen swatch build/sample.dabs pencil` or replace `pencil` with a water fraction. Use `build/strokegen flow build/flow.dabs` for the wet crossing. Replay either file with `build/run`, a paper index (0–2), and an output prefix.

## Known limitations of this pass

* No zoom/pan, layers, or saving: the canvas is the screen.
* Pencil force estimates are used as first reported. iPadOS's later refined force values (`estimatedPropertiesExpectingUpdates`) and predicted touches are not used, because a stateful wet-media engine can't undo a prediction cheaply.
* The ink brush ignores tilt; the pencil ignores colour (graphite only).
* Large washes can still cover most of the native-resolution canvas. Undo memory grows with the area touched by each of the two saved edits.
* Paint relief is lit by a fixed light; there is no environment reflection.
* Brush tuning uses controlled CPU renders. Comfortable force and perceived lag need assessment with a physical Pencil.
