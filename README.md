# Splat

An iPad painting engine (Swift + Metal) aiming for the tactile realism of Art Set 4's dry and wet media and Fresco's live oils. This first pass covers the engine only:

* **Tools:** ink brush, pencil (soft 4B graphite, or any colour), oil / heavy-body acrylic
* **Surfaces:** flat white (smooth bristol), graph paper (uncoated, ¼" rule), cold-press watercolor paper. The paper can be switched under existing work.
* **Controls:** size slider (ink up to 320 px, oil up to 800 px across), ink/paint load slider, ink **water** slider (dilution), ink **presence** slider (hair marks), the standard iOS colour picker (UIColorWell, which has an RGB sliders tab), seven quick swatches, undo (2 levels), dry, clear, **export** (JPEG with the paper, or a transparent PNG)
* **Input:** drawing is Apple Pencil only, read at 240 Hz via coalesced touches. Fingers are ignored.

Target device: iPad Pro with M1 (2021), iPadOS 17 or later.

## Build and run

1. Open `Splat.xcodeproj` in Xcode (15 or later).
2. Select the **Splat** target → *Signing & Capabilities* → choose your Team. If Xcode says the bundle identifier is taken, change `org.splatpaint.splat` to anything unique.
3. Pick your iPad as the run destination and press Run.

The Simulator is not a target: the engine needs tier-2 read-write textures. The app does accept mouse input there, though, if you want to click through the UI.

### Pencil and ink swatches

The pressure ramp below uses the same recorded input on Bristol, graph paper and cold-press watercolor paper. The ink brush slows and pauses near the middle, leaving a deeper pool. The original rows use commit `f8c8aa1`.

![Pressure ramp and three dried ink dilutions across all papers](docs/harness/pencil-ink-swatches.jpg)

The blue touch below lands in a freshly painted amber band. After lift, the film carries colour along the wet paper and leaves a dry stain. All four columns use the same enlarged crop of the CPU render.

![Ink after lift, after a quarter second, after one second and dry](docs/harness/ink-flow-after-lift.png)

Brush presence and dilution, dried on Bristol (enlarged). At presence 0 the film dries as one even wash; at 1 the hairs leave lines along the stroke, softer with more water. All four show the uneven drying from the paper's sizing.

![Dried ink at presence 0 and 1, water 20% and 50%](docs/harness/ink-presence.png)

A clean wet brush (load 0, water 100%) pulled down through three strokes. Left: the strokes are still wet, so the brush lifts their colour and lays it along its path. Centre: the strokes have lost their surface water and the paper is drying. Right: the same strokes after Dry, fixed. Top: just after the brush; bottom: dry.

![A water brush through wet, drying and dry ink](docs/harness/ink-water-blend.jpg)

The same marks on each paper (the paper was switched after drawing), and the transparent PNG export over a checkerboard.

![One set of marks on flat white, graph and cold-press paper, and exported transparent](docs/harness/paper-switch-export.jpg)

## How the engine works

Everything is simulated per pixel on the GPU, at the iPad's native resolution (the canvas is the size of the screen in landscape, e.g. 2732 × 2048 on the 12.9").

### Canvas layers (bottom to top)

| Texture | Contents |
|---|---|
| `paper` | Procedural relief height, absorbency, albedo shading and printed rule for the chosen surface |
| `base` | Dry reflectance under the wet paint as it would look on white paper, plus how much of the paper still shows through (alpha). The composite applies the current paper, so the surface can change under finished work |
| `oil` | Wet paint colour + volume (thickness). Opaque in proportion to volume |
| `stain` | Ink pigment deposited in the paper, as optical density (a transparent glaze) |
| `ink` / `moist` | Surface water depth + suspended pigment; water held in the paper fibres |
| `surf` | Pencil amount, burnish (compressed tooth), dried paint height |
| `lead` | Pencil colour, as optical density; overlapping colours average their densities |

When paint is laid over ink or graphite, those are folded into the base and the paint colour at that instant. Layer order therefore follows what you actually did (ink over paint glazes it; paint over ink covers it) without a per-pixel layer stack.

### Ink brush

The ink is a decal plus a fluid, on two grids:

* **Decal (full resolution).** Each dab stamps water and pigment into the fine ink layer immediately, so a mark appears on the refresh it is drawn, however much else is wet. The pointed brush opens with pressure. Travel lays down a connecting film, while time at the tip feeds a pool. Both draw from a finite reservoir, and a spent brush breaks into bristle tracks. **Load** is how much stock ink the brush holds and **Water** how much it is diluted; the brush holds whichever is larger as liquid, so load 0 with water up gives a clean wet brush. At its margin the brush reaches a little further onto the paper's high points.
* **Presence (hair marks).** The hairs across the brush carry unequal amounts of ink, the pattern fixed for the stroke, so marks run along it. Some of that ink is pressed straight into the paper where hairs touch, which keeps the lines after the water levels out. The **Presence** slider scales this; more water softens it.
* **Flow (¼ resolution).** A coarse grid, a sixteenth of the cells, holds each 4 × 4 block's mean water, wet fraction, absorbed water and paint height. From these it derives a smooth velocity field (pooling, flow along a wet stroke, colour travelling through a wash) and the paper's fibre moisture (damp halos, softer joins on damp paper).
* **Detail (full resolution).** Water and pigment ride that velocity with conservative upwind transport. The wet front advances pixel by pixel only where the local head beats surface tension, so edges stay crisp and hairlines stay hairlines; fibres and grain hold the meniscus unevenly, which gives the edge a fine texture. A short-range leveling flux feeds evaporating rims (the darker dried edge, caught more by fibres) and paper valleys (granulation). Absorption, settling, evaporation and dry-out are local. The fields are 16-bit floats written with unbiased (dithered) rounding; pigment stays conserved within 0.5%.
* **Uneven drying.** Each paper has a sizing pattern a few millimetres across (on the coarse grid). Where it is weaker the film soaks in, drops pigment and evaporates faster, so water and colour gather in the slower patches and a drying wash mottles.

Colour: inks mix by adding optical density (Beer–Lambert), as transparent dyes do: blue over yellow goes green, sepia over blue goes near-black.

#### Ink, paint and pencil together

* **Paint through wet ink:** the oil brush lifts wet ink into its bristles (a second brush buffer), carries it and lays it down further along, so ink smears with the stroke. Ink held in the bristles tints the paint they carry, and ink under a thick new layer of paint is worked into it.
* **Ink brush through wet ink and paint:** once an ink stroke reaches ink or paint that was on the canvas before it began, the liquid in the brush tip mixes with the wet ink it touches (colour moves from the stronger liquid to the weaker) and the brush drags wet paint, for the rest of the stroke. A clean wet brush therefore lifts colour and carries it along: blending. Pigment that settled into still-damp fibres can be lifted again by a clean brush; once the paper is dry, the stain is fixed. Ink resting on wet acrylic dissolves into it over about half a second, tinting it.
* Dry ink and pencil under fresh paint are covered; pencil on wet paint smears into it; pencil over paint sits on top.

![Paint through wet ink, and ink brushes through wet paint, wet and dried](docs/harness/ink-paint-interaction.jpg)

### Pencil (4B)

The pencil uses the current colour: the default near-black is graphite, with its burnished sheen; other colours behave like soft coloured leads (no sheen). Fine grain stays fixed on the sheet as the point moves. A light touch catches isolated peaks. Firm pressure compresses the tooth and fills the core with nearly black graphite. Tilting the Pencil shifts and widens the contact patch along the barrel. The same force then leaves a lighter, uneven band. Pressing a stationary point can make a dot. Pencil over oil and oil pickup of graphite use the same surface state as the dry stroke.

### Oil / heavy-body acrylic

The brush has its own 128 × 128 paint buffer in brush space, oriented along the stroke. Every dab:

1. Each bristle texel trades paint with the canvas beneath it: it deposits a fraction of what it carries and lifts a fraction of the wet paint. Colours mix with a Kubelka–Munk model in the spectral domain (38 wavelengths, method and data from [spectral.js](https://github.com/rvanwijnen/spectral.js), MIT), so blue + yellow makes green and white + red makes pink.
2. A loaded brush keeps feeding clean paint from its belly until its load runs out. After that it smears, then breaks into dry-brush streaks.
3. Bristles vary in stiffness and clump, so the stroke has streaks and ragged ends. The sides of the footprint lay down more paint (edge ridges).
4. Paint volume becomes relief, lit by a fixed light with a wet-paint gloss. Paint is lit more gently than the paper grain (shallower relief, softer shadows, weaker gloss).

Every stroke starts with a clean brush loaded with the current colour (as Fresco's *reload* default). Set **Paint** load to 0 to smear existing paint without adding any. As in Fresco, paint stays wet until you press **Dry**, which bakes it into the base and keeps its relief.

### Stroke latency and rendering

* Pencil and ink use the latest coalesced sample at display time. Each 16 × 16 tile examines only the dabs whose oriented contact bounds overlap it. Ordered groups of 32 allow long input bursts to span multiple dispatches.
* **Ink work is scheduled per tile** (`InkScheduler` in `CanvasTiles.swift`):
  * *Fast:* freshly painted (0.45 s) or still flowing (coarse speed above 2 px/s, or a wet front advancing). These step at 60 Hz, with a one-tile halo the front can enter, and recomposite at 30 Hz. Fresh marks are composited on the refresh they are laid.
  * *Settled:* wet but only drying. These step ten times a second with a longer timestep. Drying is local and stable at any step, and transport is limited per step. They recomposite a slice per refresh.
  * *Damp:* no surface water, fibres still wet. Only the coarse moisture updates.
  * Tiles outside a pass are walls for that pass. A late frame never triggers catch-up substeps; it advances with a capped timestep instead.
* Two GPU slots limit queued work. When both are busy, UIKit keeps collecting samples for the next submission.
* An ink stroke that reaches existing ink or paint adds a brush exchange per dab (a 128 × 128 brush pass and a pass over the dab's footprint), as the oil brush does.
* Export renders the whole canvas once more (on flat white for the PNG) and reads it back. The transparent PNG takes its alpha from how much paint and pencil hide the paper, raised where needed to reproduce glazes over white (`ImageExport.swift`).
* Each undo level snapshots 64 × 64 blocks on first write (six 16-bit layers, 192 KiB per block). Block buffers from discarded levels are reused. Dry snapshots only candidate wet ink and oil blocks. Strokes, Dry, Clear, surface changes and Undo execute in input order.

### Measurements

CPU harness (`harness/`), same shared physics as the GPU, 16-bit storage emulated:

| Controlled case | Result |
|---|---|
| Upright 4B, pressure 0.2 / 0.5 / 1.0, one pass on Bristol | Mean core sRGB values of 204 / 82 / 23 on a 0–255 scale. |
| 50 ms ink touch on Bristol, pressure 0.65 | At 0%, 50% and 100% water, the surface film dried in 1.0, 1.9 and 2.3 s (graph paper: 0.5, 1.2, 1.6 s). Dried rim / interior density 1.7 on Bristol, 0.9 on cold-press (pigment settles into the hollows instead). 60 and 120 Hz integration agree within 3%. |
| Blue tracer in a wet cold-press band | At 250 ms, 39% of the tracer had travelled inside the band; at 1 s, 43%, with another 23% carried past the band's original edge as the wash spread. On a dried band the touch stays inside it and leaves the glaze beneath unchanged. |
| Hair lines across a dried stroke (second difference of row density, relative) | 0.016 at presence 0, 0.27 at presence 1 with 30% water, 0.21 at presence 1 with 100% water. |
| Water brush (load 0, water 100%) across a wet stroke | 4% of the stroke's pigment ends up beyond the stroke along the brush path; the total changes by −2.7% (colour kept in the brush tip and flushed). Across a dried stroke the stain is unchanged. |
| Dried wash on Bristol, variation of 8 × 8 px block means | 5.1% with even sizing, 8.0% with the default uneven sizing. |
| Transparent export | An empty canvas exports fully transparent; over white the export matches the flat-white composite within one 8-bit level; white paint exports opaque. |
| Ink work for the scripted ink, wash and interaction scenes | 2.0× / 2.5× / 2.1× fewer fine tile-steps than the previous full-rate solver would have run on the same strokes, each step reading about a quarter fewer bytes (16-bit fields, moisture on the coarse grid). 3.4× / 4.1× / 3.5× fewer tile composites (flowing tiles recomposite at 30 Hz, settled ones at 10 Hz). |
| 65-dab diagonal input burst, 2732 × 2048 canvas | Tile bins schedule 84,992 pixel/dab tests where a rectangular dispatch would schedule 1,819,025. |

GPU timings need Metal hardware. `harness/metal_bench/bench.sh` (run by the CI check) replays broad washes, ink lines, pencil and oil on a 2732 × 2048 canvas and prints per-frame GPU time and scheduled tiles, for the working tree and for a baseline commit, on the same GPU.

For an M1 trace, use the **Release** configuration and add `SPLAT_PROFILE=1` under **Edit Scheme → Run → Arguments → Environment Variables**. The Xcode console reports one-second windows of p50/p95 CPU encode time, GPU time, Pencil-down to first presentation, refreshes deferred by a busy GPU, and peak sampled Metal allocation. Compare a single thin line, broad side shading and several intersecting wet strokes at the same canvas size. Instruments’ Metal System Trace shows individual dispatches and missed presentations. The frame budgets are 8.3 ms at 120 Hz and 16.7 ms at 60 Hz.

## Where to tune

| What | Where |
|---|---|
| Per-surface physics (absorbency, surface tension, evaporation, tooth, relief) | `SplatDefaultSurface()` in `Splat/Shaders/SplatTypes.h` |
| Ink deposit (the decal), hair marks | `inkBrushDeposit()`, `inkHairs()` in `SplatCore.h` |
| Ink flow, pooling, rims, drying | `INK_*` constants, `inkFaceFlux()`, `inkPin()`, `inkLocal()`, `inkCoarseFace()`, `inkMoisture()` in `SplatCore.h` |
| Uneven drying, edge texture per paper | `mottle`, `edgeTexture` in `SplatDefaultSurface()`; `paperSizing()` in `SplatCore.h` |
| Wet brush blending | `INK_BRUSH_*`, `INK_LIFT`, `inkBrushMix()`, `inkBrushFlush()`, `inkLift()` in `SplatCore.h` |
| Ink scheduling (rates, fresh window) | `InkScheduler` in `CanvasTiles.swift` |
| Ink / paint interaction | `BRUSH_INK_*`, `INK_INTO_PAINT`, `brushInkExchange()`, `inkTint()` in `SplatCore.h` |
| Ink dilution curve (water slider) | `inkWaterMultiplier()`, `inkPigmentLoad()` in `SplatCore.h` |
| Pencil darkness, saturation, tooth response, colour mixing | `GRAPHITE_*` constants, `pencilDab()`, `leadMix()`, `leadSheen()` in `SplatCore.h` |
| Oil deposit/pickup rates, refill, opacity, relief | `OIL_*` constants, `oilBristles()`, `oilRefill()` in `SplatCore.h` |
| Relief lighting, gloss | `composite()` in `SplatCore.h` |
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
metal_check/check.sh               # Xcode on a Mac with tier-2 Metal; also runs metal_bench/bench.sh
```

On a Mac, the C++ harness needs Homebrew LLVM (`make CXX=$(brew --prefix llvm)/bin/clang++`) for OpenMP. Sample output is in `docs/harness/`.

The iPadOS build workflow compiles the unsigned Release app and links its Metal library with Xcode. Its offscreen renderer check compares actual pixels through two undo levels, wet ink, oil, Dry and canvas changes on a Metal-capable Mac. The physical M1 iPad trace and in-hand Pencil assessment remain open.

To reproduce the small previews, run `build/strokegen swatch build/sample.dabs pencil` or replace `pencil` with a water fraction (and optionally a presence value after it). Use `build/strokegen flow build/flow.dabs` for the wet crossing, `blend` for the water brush and `papers` for the paper switch. Replay any file with `build/run`, a paper index (0–2), and an output prefix; with `SPLAT_EXPORT=1` it also writes the transparent export of each snapshot.

## Known limitations of this pass

* No zoom/pan, layers, or saving: the canvas is the screen.
* Pencil force estimates are used as first reported. iPadOS's later refined force values (`estimatedPropertiesExpectingUpdates`) and predicted touches are not used, because a stateful wet-media engine can't undo a prediction cheaply.
* The ink brush ignores tilt.
* Dried ink is permanent except while the fibres are still damp; there is no re-wetting of fully dry ink.
* The transparent PNG is exact over white. Glazes recovered by colour-to-alpha are approximations over other backgrounds.
* Large washes can still cover most of the native-resolution canvas. Undo memory grows with the area touched by each of the two saved edits.
* Paint relief is lit by a fixed light; there is no environment reflection.
* Brush tuning uses controlled CPU renders. Comfortable force and perceived lag need assessment with a physical Pencil.
