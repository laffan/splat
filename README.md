# Splat

An iPad painting engine (Swift + Metal) aiming for the tactile realism of Art Set 4's dry and wet media and Fresco's live oils. This first pass covers the engine only:

* **Tools:** ink brush, pencil (soft 4B graphite, or any colour), oil / heavy-body acrylic, and a sponge that drinks wet ink, smears wet ink and paint and smudges pencil
* **Surfaces:** flat white (smooth bristol), graph paper (uncoated, ¼" rule), cold-press watercolor paper, and dot paper (the graph paper's stock with a 5 mm grid of grey dots), each in light or dark stock (a nearly black slate grey, with the rule and dots printed lighter than the paper). The paper can be switched under existing work. On dark paper, oil paint and coloured pencil show (they cover the paper). Ink is a transparent dye with an opaque share that grows with how light the colour is, so white and pale inks cover the slate (less when diluted) while dark inks barely show, as on real black paper.
* **Controls:** a **sidebar** on the left edge, centred top to bottom in the space under the top bar: **Move** at the top (four arrows, see *Move* below), then an icon for each tool, top to bottom pencil 4B, ink brush, oil and sponge (a drawn sponge block). There is no Undo button (a two-finger tap undoes) and Clear is in the top bar's menu. The icons have no captions; the name is the button's accessibility label, and a long press with large text shows it. The selected tool's settings sit in a lighter tray joined to the bottom of its icon and as wide as it, as a word and an amount (Size 30 px, Load 70%, Water 50%, Presence 50%, Density 50%; **Paint** for oil, **Absorb** and **Softness** for the sponge). The pencil also has **Soluble** (a water drop with a check mark when on: a water-soluble lead, see *Pencil*), the ink brush **Dry time** and **Dry**, and the sponge **Shape** (a menu: Round, Square, Torn) and **Keep pattern** (a pin that turns on and off); touch anywhere on one (the name or the amount) and slide the Pencil or a finger up to raise it or down to lower it (about 220 points for the whole range). Size runs up to 320 px across for ink and from 6 to 800 px for oil, in screen pixels; Water is dilution, Presence the hair marks, Density how much relief the paint keeps (low levels it to a smooth finish, high stands up as impasto). Below the tools sit the **presets**: **+** saves the current tool with all its settings, shown as a short stroke in its colour at the brush's real width on an unzoomed canvas, drawn in its medium: a pencil stroke has the paper's tooth and a broken edge (a soluble pencil also has a blue drop), an ink stroke swells, darkens at its rim and breaks into dry-brush hairs at its end (more with less load, paler and mottled with more water), and an oil stroke shows bristle ridges with highlights on their crests and thins at its tail; a sponge preset shows its holes, fine or coarse by softness, round, square or torn ends for its shape, and a pin when it keeps its pattern. The strokes share the sidebar's right edge, so a wide brush runs off the left edge of the screen, and the list scrolls when it is taller than the space; tap one to use it. **Reordering:** hold a preset or a saved colour (half a second) and its list jiggles, as on the Home Screen, each item with a small **×** at its upper left that deletes it; drag an item to move it (holding one while jiggling picks it up at once), and tap anywhere outside the list to finish. Presets, saved colours, each tool's current settings and the selected tool are the same in every drawing and are kept between launches (written to files in Application Support as they change, not left to user defaults).
* **Top bar:** on the left, one joined control: a **back arrow** to the drawings, the **Canvas** icon (its dropdown has tabs: *Background* for the paper texture beside a Light/Dark switch, *Scale* for 1× to 4× the scrap's pixels, which starts a new canvas; not on notebook pages) and a **menu** (three lines) with **Export** (JPEG with the paper, or a transparent PNG), **Clear** (it asks first, since Clear can't be undone) and **Replay** (*Resize*, *Crop*: redraw the recorded strokes at a new size or for a region; greyed out on notebook pages and while a document is opening or redrawing). The progress of an opening or redrawing document sits beside it, and while a notebook page is open the notebook's pages follow (see Notebooks and scraps). On the right is the **colour**, shared by every tool (dimmed for the sponge, which has no colour): the colour dot, a **strip** joined to it with hue from left to right and lightness from top to bottom (touch or drag in it to pick; a ring marks the current colour), and **Sat**, the saturation as a percentage, which slides up and down like the tools' settings. Tap the dot for a colour wheel with the hues around the outside and a square inside for saturation (left to right) and brightness (top to bottom), the colour changing as you drag, and the previous and new colour under it (tap the previous one to go back). Under them hang the **saved colours**, tucked a little under the top edge of the page: **+** saves the colour; tap one to use it (with the sponge selected, it goes to the last colour tool, as the eyedropper's does); see *Reordering* above to move or delete them.
* **Notebooks and scraps:** the app opens to a grid of notebooks and scraps, most recently edited first. **New** offers *New Notebook* (pages that all share one size) or *New Scrap* (one drawing of any size); each opens a sheet with a name, a width and height in pixels, presets for 1×, 1.5×, 2×, 2.5× and 3× the screen's size (as in Canvas > Scale: the screen's area at that many pixels per screen pixel; a preset too large for the iPad is greyed out), Landscape or Portrait, and a preview of the shape beside them (a notebook's with its fold). A typed size that is not a preset is that many pixels at 1×. A notebook's card shows its open page, with a spine down the left, a book mark and its page count; tap it to open it at the page last open. While a page is open, the top bar shows a thumbnail of every page (the open one outlined) on the left after the back arrow, Canvas and menu, scrolling when they don't fit: tap one to switch to it, hold one to delete it (a notebook keeps at least one page), and **+** at the end adds a blank page of the notebook's size. A gray line down the middle of a page (about 2.5 screen pixels, half strength) shows where it will fold, and the page's corners are rounded (12 points); both are drawn only on screen, not into the canvas or an export. Pages keep the notebook's size, so Canvas > Scale and Replay are off on them; Export works on the open page. Hold a notebook in the grid for **Rename** and **Delete** (which removes all its pages). Drawings made before notebooks existed are scraps. A notebook is a small JSON file beside the drawings (`<id>.notebook`: name, page size, page order, the page last open); each page is an ordinary drawing file.
* **Drawings:** every drawing is saved on the iPad as it changes (at most every 2 seconds, never mid-stroke, and when the app goes to the background), so there is no Save. The app opens to a grid of them, most recently edited first, each a thumbnail with its name, canvas size and when it was last edited; the top bar's back arrow returns to it. tap a scrap to open it (as it was left: the canvas itself is saved beside the strokes a few seconds after the drawing settles, and again when the app goes to the background, so it opens without a redraw; Undo then starts from the opened state. A drawing whose canvas is missing, older than its strokes or too large to fit is redrawn from its strokes, with a progress bar beside the top bar's buttons); hold a scrap for **Export** (JPEG with the paper or transparent PNG, at full resolution: a drawing that is not open is opened under the grid first), **Rename** and **Delete** (deleting the open drawing, or the notebook it is a page of, leaves a blank canvas). The drawing itself is the stroke record (`StrokeDocument.encoded()`, a few hundred kB for a page of strokes); the saved canvas (`CanvasSnapshot`, every layer of the 64 px blocks that hold marks, LZFSE-compressed as it is written, in pieces) only spares the redraw. Switching pages or drawings saves the canvas being left, and waits for it to be written, before the next is read, so going back to a page straight away opens it as it was. A saved canvas is limited by the GPU's buffer size and the memory left (it was a flat 768 MB, which a well-covered 2× page went over, so such a page was redrawn every time), so a drawing still opens at whatever scale fits the iPad
* **Dry time** (in the ink brush's settings): how long a typical ink stroke stays wet, from 1 s to 2 minutes (log scale; it starts at the paper's natural time, about 5 s on Flat and 4 s on the others). Slide it like the other settings; it applies when the finger lifts and is recorded, so a replay dries the same way. **Dry**, under it, dries everything at once, paint included, and is the only way oil and acrylic dry
* **Input:** drawing is Apple Pencil only, read at 240 Hz via coalesced touches. Every canvas is fitted below the top bar (and the top of the saved colours, which hang over its edge) and right of the sidebar, as far from the top buttons and the tool icons as they are from the screen's top and left edges, and 15 points from the bottom and right edges, so all four of its edges show; zoomed in, it fills the screen under the bars. Two fingers pinch to zoom and drag to pan; a two-finger tap undoes as soon as the fingers lift (not while the Pencil is down).
* **Eyedropper:** hold one finger still on the canvas for about half a second. A ring appears around it: its top half is the colour under the finger (averaged over a spot about a point wide, as shown on screen, paper and lighting included), its bottom half the current colour. Slide to another place to pick there; lifting the finger takes the colour for the current tool (the brush used last when the sponge is selected). A second finger or the Pencil cancels it. It doesn't start while the Pencil is drawing, in move mode, or for a contact much broader than a fingertip (a resting palm).
* **Move:** with Move selected, drag the Pencil, one finger or a mouse to slide the whole drawing across the paper; the paper and its grid stay put. While dragging, the drawing slides over the paper as a preview; on release, wet ink and paint dry (as **Dry**), then every layer moves by whole canvas pixels, and whatever goes past the edge is cut off. Undo puts it back. Moves are recorded, so replays and saved drawings keep them; a crop keeps strokes that a later move brings into the region. Picking a brush leaves Move.

Target device: iPad Pro with M1 (2021), iPadOS 17 or later.

## Build and run

1. Open `Splat.xcodeproj` in Xcode (15 or later).
2. Select the **Splat** target → *Signing & Capabilities* → choose your Team. If Xcode says the bundle identifier is taken, change `org.splatpaint.splat` to anything unique.
3. Pick your iPad as the run destination and press Run.

The Simulator is not a target: the engine needs tier-2 read-write textures. The app does accept mouse input there, though, if you want to click through the UI.

### Preset icons

The preset strokes as the sidebar draws them, from a Python copy of `ToolSidebar.swift`'s drawing (not a screenshot from the iPad): three pencils (graphite at two sizes, then red), three inks (diluted at 70% load, black at 90%, blue at 40% load with much water) and three oils (blue, orange at half load, a wide cream).

![Pencil, ink and oil preset icons](docs/harness/preset-icons.png)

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

Everything is simulated per pixel on the GPU. At 1× the canvas is the size of the screen in landscape (2732 × 2048 on the 12.9"); the Canvas → Scale tab and Replay → Resize change that (see *Resolution and redraw*).

### Canvas layers (bottom to top)

| Texture | Contents |
|---|---|
| `paper` | Procedural relief height, absorbency, albedo shading and printed rule for the chosen surface |
| `base` | Dry reflectance under the wet paint as it would look on white paper, plus how much of the paper still shows through (alpha). The composite applies the current paper, so the surface can change under finished work |
| `oil` | Wet paint colour + volume (thickness). Opaque in proportion to volume |
| `stain` | Ink pigment deposited in the paper: rgb as optical density (a transparent glaze), a = the opaque, scattering share of light inks, which covers what is under it |
| `ink` / `moist` | Surface water depth + suspended pigment; water held in the paper fibres |
| `surf` | Pencil amount, burnish (compressed tooth), dried paint height, paint relief (from the density of the paint laid there) |
| `lead` | Pencil colour, as optical density; overlapping colours average their densities |
| `soluble` | The share of the pencil laid at each pixel that water can dissolve (R16F) |

When paint is laid over ink or graphite, those are folded into the base and the paint colour at that instant. Layer order therefore follows what you actually did (ink over paint glazes it; paint over ink covers it) without a per-pixel layer stack.

### Ink brush

The ink is a decal plus a fluid, on two grids:

* **Decal (full resolution).** Each dab stamps water and pigment into the fine ink layer immediately, so a mark appears on the refresh it is drawn, however much else is wet. The pointed brush opens with pressure. Travel lays down a connecting film, while time at the tip feeds a pool. Both draw from a finite reservoir, and a spent brush breaks into bristle tracks. **Load** is how much stock ink the brush holds: up to 50% a finite charge that runs out, so the stroke breaks into bristle tracks; over 50% a steady flow that never runs dry, the load setting how much ink it puts out (like a flow setting) and **Water** how much it is diluted; the brush holds whichever is larger as liquid, so load 0 with water up gives a clean wet brush. At its margin the brush reaches a little further onto the paper's high points.
* **Presence (hair marks).** The hairs across the brush carry unequal amounts of ink, the pattern fixed for the stroke, so marks run along it. Some of that ink is pressed straight into the paper where hairs touch, which keeps the lines after the water levels out. The **Brush Presence** slider scales this; more water softens it.
* **Flow (¼ resolution).** A coarse grid, a sixteenth of the cells, holds each 4 × 4 block's mean water, wet fraction, absorbed water and paint height. From these it derives a smooth velocity field (pooling, flow along a wet stroke, colour travelling through a wash) and the paper's fibre moisture (damp halos, softer joins on damp paper).
* **Detail (full resolution).** Water and pigment ride that velocity with conservative upwind transport. The wet front advances pixel by pixel only where the local head beats surface tension, so edges stay crisp and hairlines stay hairlines; fibres and grain hold the meniscus unevenly, which gives the edge a fine texture. The front's spill and wick cross the diagonals as well as the four faces (`inkDiagonalFlux()`, `INK_FACE_FRONT`, `INK_DIAGONAL`): with the faces alone a dry cell on a diagonal stretch of edge was fed by two wet neighbours and one on a straight stretch by one, so a front that crept for long (a long dry time, a very wet wash) squared off into straight sides and stair-stepped corners along the pixel grid. A round puddle left to dry slowly now keeps its diagonal and axis radii within 1–6% of each other (16–20% apart before) and covers the same area as before; at the natural dry time the outlines are as they were. A short-range leveling flux feeds evaporating rims (the darker dried edge, caught more by fibres) and paper valleys (granulation). Absorption, settling, evaporation and dry-out are local. Water that still stands on the surface counts as *still very wet*: ink meeting it merges with no contact line, and the tide line a drying edge leaves stays liftable until the fibres under it dry, so quick wet strokes laid into each other show no overlap edges; edges form once the water has thinned or soaked in. Where one liquid is poured into another (ink into standing water, or water into standing ink that was wet before the stroke began) the puddle is stirred: slowly turning, divergence-free eddies about `INK_SWIRL_SIZE` px across carry the ink in curls through the puddle until the stir dies away (`INK_STIR_LIFE`) or the water soaks in, and the curls dry where they stand. The stir lives on the coarse grid and fades where the puddle is shallower than `INK_SWIRL_H0`–`H1`, so the eddies' strength is smooth from pixel to pixel; a stroke laid on dry paper does not stir its own trail. The eddies move at most about 25 px/s (`swirl`), the speed the full-resolution grid can carry at 60 Hz without piling ink into grain. The fields are 16-bit floats written with unbiased (dithered) rounding; pigment stays conserved within 0.5%.
* **Fronts into water.** The paper has an openness field (`inkFibre()`): clumps of pulp at several sizes from about 4 to 26 px, crossed by fibres in three directions. Ink moving into water it has not yet coloured (under 30% of its own strength) gets in only where the paper is open enough for its strength (`INK_INVADE_C`): strong ink goes almost anywhere, ink thinned at its front only along the most open paths, so it advances in lobes that branch into smaller lobes, stops with sharp tips and dries as it stood. The water itself flows on regardless, and ink carried by that flow is only slowed by closed paper (`INK_INVADE_FLOW`), so colour still travels through a wet wash, fingering ahead along the open paths. The same field holds a drying meniscus unevenly (`inkPin()`) and lets ink disperse along the fibres more easily. Each paper's `feather` scales the effect (0 turns it off).
* **Uneven drying.** Each paper has a sizing pattern a few millimetres across (on the coarse grid). Where it is weaker the film soaks in, drops pigment and evaporates faster, so water and colour gather in the slower patches and a drying wash mottles.

Colour: inks mix by adding optical density (Beer–Lambert), as transparent dyes do: blue over yellow goes green, sepia over blue goes near-black.

#### Ink, paint and pencil together

* **Paint through wet ink:** the oil brush lifts wet ink into its bristles (a second brush buffer), carries it and lays it down further along, so ink smears with the stroke. Ink held in the bristles tints the paint they carry, and ink under a thick new layer of paint is worked into it.
* **Ink brush through wet ink and paint:** once an ink stroke reaches ink or paint that was on the canvas before it began, the liquid in the brush tip mixes with the wet ink it touches (colour moves from the stronger liquid to the weaker) and the brush drags wet paint, for the rest of the stroke. A clean wet brush therefore blends. Its body also sweeps standing wet ink along under it and lets most of it go again within a few dabs (`INK_DRAG_PICK`, `INK_DRAG_GIVE`), so a water brush pushes wet ink around rather than taking it away: pulled out of a dark wet line it draws the ink out in quickly paling strokes. The sweep fades out smoothly at the edge of the belly (`(1 - q)²`), which keeps the brush and canvas sides of the exchange from leaving a faint ring per dab. Pigment that settled into still-damp fibres can be lifted again by a clean brush; dried ink is never lifted by a wet brush.
* **Empty, dry ink brush** (load 0, water 0): it holds what it picks up and lets none of it go, so it lifts colour without smearing it. Over wet ink it also blots: the water under it drops quickly to a thin film (`INK_BLOT_RATE`, `INK_BLOT_FLOOR`, `inkBlot()`).
* **Sponge:** pressed into wet ink it drinks the water under it within a fraction of a second, with the pigment suspended in it (`inkSponge()`). It leaves a thin film rather than dry paper, so while it is held the wash around it keeps running in toward it. Ink that has already gone into the paper but is still wet is lifted: where its walls scrub, the sponge takes that ink back into the film and drinks it, so it pulls colour out in streaks along the stroke while its holes leave ink behind to dry in new shapes (`spongeScrub()`, `SPONGE_INK_SCRUB`). Dried ink is left alone. Dragged, it also smears: it sweeps up part of the wet ink pigment under it and lays it further along (`spongeInkWork()`), works wet paint exactly as an oil brush with no paint on it would, but with the sponge's face and outline, and wipes graphite off the paper tooth and onto the paper further on, a smudge (`spongeLeadWork()`, carried in `TEX_BRUSH_LEAD`). It starts each stroke clean. Its face is not even: open cells of the sponge touch and gaps between them do not, so it dabs and smears in a texture (`spongeFace()`). **Softness** runs from a hard sea sponge (0: coarse cells about 9 px across, gathered in lumps with bare patches) to a soft kitchen sponge (1: a fine, even 3 px cell). Pressing harder squashes the walls wider. A press prints the face; once the sponge has moved about a third of its radius, each wall that touches draws a streak along the path, read in the paper's frame so that every dab of the stroke agrees about where the streaks are, and a little paint is squeezed out between them (`SPONGE_STREAK`, `SPONGE_SQUEEZE`). Towards its rim a dragged sponge bears less, so each point is worked over several dabs and the smear has no dab marks. Its outline (`spongeQ()`) is **Round** (slightly uneven), **Square** (rounded, with bowed sides) or **Torn** (bites, tongues and a ragged fringe), never larger than the size setting. Every press forms a new sponge: the stroke's random seed sets the face and the outline and turns both. **Keep pattern** reuses the seed of the last sponge stroke (or a new one if there was none) for every press until it is turned off, so the same face and outline print each time; a preset saves the shape and, when it is on, the kept pattern. A held sponge prints from the first touch rather than skipping it as the brushes do. **Pressure** sets how much it moves, not how wide it is: a light touch is as wide as a firm one but takes much less water, ink, paint and graphite (`spongePress()`). Its dabs are laid every tenth of its radius, as the oil brush's are, so the smear is continuous.

  Through wet paint the sponge is the oil brush with no paint on it: it uses the same pick-up and lay-down (`oilBrushExchange()`, `oilCanvasExchange()`), so it breaks up the edges of the paint, carries colour out of a stroke and mixes what it carries into the next, the same way. Only where it touches differs: its outline and its face (walls touch, holes do not, streaks once it is dragged), and how hard it bears follows pressure. `SPONGE_OIL_WORK` scales how hard it works the paint against the empty brush; at 2 a firm drag moves about as much as the empty brush, since about half the face touches.
* **Dry time** scales every drying rate by one factor k (`SplatSurfaceDrying()` in `SplatTypes.h`): evaporation, soaking in, fibre moisture, its spread and its drying, and pigment settling. Flow, mixing and eddies inside the wet area keep their pace. Where wet ink meets dry or barely wet paper the front advances at a separate rate (`frontRate`, `inkFrontRate()`), slowed much more steeply than k: a wash that stays deep keeps spilling, and with the front slowed only by k a two-minute wash spread over the whole test canvas. The seconds on the slider map to k per paper through a table measured in the harness (`Renderer.dryingMultiplier`).
* Ink resting on wet acrylic dissolves into it over about half a second, tinting it.
* Dry ink and pencil under fresh paint are covered; pencil on wet paint smears into it; pencil over paint sits on top.

![Paint through wet ink, and ink brushes through wet paint, wet and dried](docs/harness/ink-paint-interaction.jpg)

### Pencil (4B)

The pencil uses the current colour: the default near-black is graphite, with its burnished sheen; other colours behave like soft coloured leads (no sheen). Fine grain stays fixed on the sheet as the point moves. A light touch catches isolated peaks. Firm pressure compresses the tooth and fills the core with nearly black graphite. Tilting the Pencil shifts and widens the contact patch along the barrel. The same force then leaves a lighter, uneven band. Pressing a stationary point can make a dot. Pencil over oil and oil pickup of graphite use the same surface state as the dry stroke.

**Water-soluble** (the drop under the pencil's settings): the lead behaves like a watercolour pencil or crayon. Each pixel records how much of the pencil laid there is soluble (`TEX_SOLUBLE`, averaged by amount where ordinary and soluble marks overlap). Where ink or water stands over it (film deeper than `INK_HWET`), that share dissolves at `SOLUBLE_RATE` and becomes pigment suspended in the water, in the lead's colour (`pencilDissolve()`, run in `k_inkFine`), so it flows, bleeds and dries like ink: hatching washed over with a clean wet brush softens into a wash with a tide line. An ink brush passing over the marks also dissolves them at once where it touches (`pencilBrushDissolve()`, in the brush exchange, which runs once a stroke reaches soluble pencil) and works the film it makes, so it drags the colour along its stroke. **Brush presence** sets how much: at 0 the brush only slightly drags the dissolved colour (`SOLUBLE_WORK_LO` of its usual work) and the lines keep their shape; at 100% it takes up `SOLUBLE_BRUSH` of the soluble lead per dab at full contact and smears the colour between the lines and on past them. `SOLUBLE_SHARE` of a soluble mark can dissolve; the rest stays as a ghost of the hatching in the tooth, as with real watercolour pencils. Ordinary pencil is untouched by water. Paint over the pencil protects it.

![Red, blue and graphite pencil hatching, ordinary (top) and water-soluble (bottom), each crossed by a clean water brush and dried](docs/harness/soluble-pencil.png)

![Water-soluble hatching crossed by a clean water brush at presence 0, 50% and 100%, dried on watercolour paper](docs/harness/soluble-pencil-presence.png)

### Oil / heavy-body acrylic

The brush has its own 128 × 128 paint buffer in brush space, oriented along the stroke. Every dab:

1. Each bristle texel trades paint with the canvas beneath it: it deposits a fraction of what it carries and lifts a fraction of the wet paint. Colours mix with a Kubelka–Munk model in the spectral domain (38 wavelengths, method and data from [spectral.js](https://github.com/rvanwijnen/spectral.js), MIT), so blue + yellow makes green and white + red makes pink.
2. A loaded brush keeps feeding clean paint from its belly until its load runs out. After that it smears, then breaks into dry-brush streaks.
3. Bristles vary in stiffness and clump, so the stroke has streaks and ragged ends. The sides of the footprint lay down more paint (edge ridges).
   Every stroke re-forms the brush from a new random seed: a few more or fewer hairs, different stiff ones, its own clumps and a slightly different filbert shape. Along the stroke the clumps part and rejoin every few brush widths, so streaks run with the stroke without repeating one stamp. The ink brush does the same with its hair lines and the width and belly of its point.
4. Paint volume becomes relief, lit by a fixed light with a wet-paint gloss. Paint is lit more gently than the paper grain (shallower relief, softer shadows, weaker gloss).

Every stroke starts with a clean brush loaded with the current colour (as Fresco's *reload* default). Set **Paint** load to 0 to smear existing paint without adding any. As in Fresco, paint stays wet until you press **Dry**, which bakes it into the base and keeps its relief.

![Five strokes each with one fixed brush form (top) and re-formed per stroke (bottom)](docs/harness/brush-forms.jpg)

### The other end: double tap on the Pencil

A double tap on the Apple Pencil's barrel (2nd generation and Pro) turns the current tool around, and a second double tap turns it back. Choosing a tool returns it to its drawing end. The tool's icon in the sidebar shows which end is in use. The sponge and the move tool have no other end, and the double tap does nothing when the Pencil settings say to ignore it. Strokes made with the other end are recorded as such (file version 3), so redraws and undo reproduce them.

- **Pencil → eraser** (`pencilErase()`, in `k_pencil`): the same size and the same contact as laying graphite (`pencilDab()`), so it erases in the lead's own grain. It takes from the tops of the tooth first and reaches less into the hollows, so heavy shading leaves a grey ghost in the paper's texture; pressing harder takes more, and burnished marks resist. Only graphite and coloured lead are taken; the dents stay.
- **Ink brush → brush eraser** (`inkEraseKeep()`, in `k_inkDeposit`): a brush of the current size with the ink brush's pressure law, a fine point at a light touch and its full belly pressed down, that takes dried and wet ink under it. Its hairs mark the edge of what it clears (with the presence setting). Wet ink around a cleared path flows back into it as the wash runs.
- **Oil → solvent** (`solventWork()` and `solventLift()`, in `k_solvent`): the brush trades nothing; it softens and lifts paint, but not cleanly. It bites on the tops of the tooth and along the bristles (`oilContact()`), the solvent pools in blotches (half of them fixed in the paint, so a second pass leaves some of the same patches), wet paint comes away fast (`SOLVENT_WET`) leaving a thin glaze of its colour (`SOLVENT_GLAZE`), and dried paint gives way more slowly (`SOLVENT_DRY`), with its relief.

![Before and after: the pencil eraser across shading (left), the brush eraser across dried ink with its pressure rising and across wet ink, then 2 s later (middle), solvent across dried blue and wet red paint (right)](docs/harness/erasers.png)

### Resolution and redraw

**Reference units.** Brush sizes, the paper's grain and sizing, and the ink's flow rates are defined at 264 ppi (the display). A canvas at scale *s* has *s* canvas pixels per reference pixel: brushes are *s* times wider in pixels, the paper is generated at *s* times the density from the same sheet coordinates, relief heights scale with *s* (so lighting looks the same), and the ink's speeds scale by *s* and its diffusive exchanges (leveling, spill, wicking, dispersion, fibre moisture) by *s*², so a stroke spreads the same physical distance. The per-step stability caps remain, so very deep pools level a little more slowly on a dense canvas.

![The same strokes on a 1× canvas (enlarged) and a 2× canvas](docs/harness/resolution-1x-2x.jpg)

**Canvas scale buttons** start a new, empty canvas at 1×, 1.5×, 2×, 2.5×, 3× or 4× the screen. A scale is disabled when its canvas (plus a quarter for undo and export) would not fit the memory iPadOS still allows the app, or a side would exceed 16384 px (Metal's texture limit on M1-class GPUs). The canvas costs about 70 bytes per pixel (eight 16-bit layers, the display image and the coarse ink grid):

| Scale | 12.9" canvas | Memory | 11" canvas | Memory |
|---|---|---|---|---|
| 1× | 2732 × 2048 | 0.39 GB | 2388 × 1668 | 0.28 GB |
| 1.5× | 4098 × 3072 | 0.88 GB | 3582 × 2502 | 0.63 GB |
| 2× | 5464 × 4096 | 1.57 GB | 4776 × 3336 | 1.12 GB |
| 2.5× | 6830 × 5120 | 2.45 GB | 5970 × 4170 | 1.74 GB |
| 3× | 8196 × 6144 | 3.52 GB | 7164 × 5004 | 2.51 GB |
| 4× | 10928 × 8192 | 6.27 GB | 9552 × 6672 | 4.46 GB |

iPadOS lets an app use about 5 GB by default on the M1 iPad Pro. The *Increased Memory Limit* entitlement raises that (reported: about 6 GB on 8 GB models, 12 GB on 16 GB models), but Apple does not guarantee the extra memory ([MacRumors](https://www.macrumors.com/2021/09/17/ipados-15-up-to-12gb-ram-high-end-ipad-pro/), [Apple forums](https://developer.apple.com/forums/thread/777370)). The project does not request it, so on the 12.9" expect 3× to be the practical maximum and 4× to stay disabled. Undo snapshots come on top: a wash over the whole 3× canvas could add up to 2.4 GB per saved level.

**Recording.** Every stroke is stored as the Pencil samples that made it (position in reference pixels, force, tilt, time), with its tool settings and brush seed, plus Dry, dry time, paper changes, moves and Undo (which removes the stroke, as the canvas does). That record is the document (`StrokeDocument.swift`); the canvas is one rendering of it.

**Redraw.** Resize, Crop, and opening a drawing whose saved canvas is missing or out of date reallocate the canvas and replay the record through the same renderer on a simulated clock: samples arrive at their recorded times, the ink flows and dries between strokes as it did, and idle stretches are skipped. The ink is scheduled on the redraw's clock while it runs and handed back to the live clock where it stopped, so ink still wet at the end carries on drying. (Until this was fixed the ink scheduler kept the live clock's last step time, which a redraw's clock never reached, so a redraw never stepped its ink: every stroke stayed as laid down, as if it had dried at once, and the redraw ran on for as long as the drawing had been open.) Drying is corrected for the canvas (`Renderer.redrawDryingFactor`): the same strokes used to stay wet 10–30% longer on a 2× to 3× canvas and up to about twice as long magnified 2× to 4× by a crop, so strokes that met dry ink when they were drawn met wet ink in the redraw. Drying rates are now sped up by density^0.2 (density^0.12 below 1×) times magnification^0.6 (held above 4×). On two test drawings, redrawn at 2× and 3× and cropped 2× and 3×, the ink now stays wet between 18% shorter and 28% longer than on the 1× canvas, where it was up to about twice as long before; it is a fit, not an exact invariance, since a magnified stroke is a physically larger puddle on the same paper. A redraw takes most of each display refresh (28 ms of encoding), shows progress and ignores input until it finishes. It reproduces the drawing closely but not bit for bit (frame timing and dithering differ). Its cost is roughly the active time (strokes plus wet ink) of what is redrawn, at the new resolution.

* **Replay → Resize** asks for a width and height and redraws at the largest scale that fits both (the aspect ratio is kept).
* **Replay → Crop** shows a box to move and resize. **Crop** turns the region into the document, drawn so its long edge has as many pixels as the current canvas's long edge: a region half as wide is drawn at twice the size. **New** does the same into a new scrap and keeps the original; **Drawings** switches between them. Neither is offered on notebook pages, which keep the notebook's size.
  * Only the strokes are magnified. The paper keeps the density it has on the current canvas, and the paint's physical scale goes with the paper: grain, granulation and mottling, how far ink bleeds and the graphite tooth stay at paper size. The strokes are redrawn larger on the same paper rather than enlarged, so textures inside them are finer than in an enlargement and tones can differ a little. A document keeps two factors for this: `scale` (canvas pixels per unit of stroke geometry) and `density` (canvas pixels per unit of paper); Resize changes both, Crop only the first. On a magnified document Size still means pixels on screen; new strokes are recorded correspondingly smaller.
  * **Only strokes in the box** (on by default) redraws just the stretches of strokes that pass within reach of the box (a margin of three brush radii plus 40 px), each resumed with the brush load and travel it had there, and skips strokes that never come near. Turn it off to redraw every stroke whole, for paint dragged or ink carried in from further away.

![A 3x crop: original with the box, paper magnified with the strokes (before), strokes only (now)](docs/harness/crop-paper.jpg)

![Long ink and oil strokes redrawn whole and trimmed to the stretches near the box](docs/harness/crop-trim.jpg)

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
* Undo keeps up to 50 levels (a stroke, Dry or move each). Each level snapshots 64 × 64 blocks on first write (six 16-bit layers and the soluble layer, 200 KiB per block). The levels together stay under a tenth of the device's memory (128 to 768 MB); past that, or when iPadOS has less than 300 MB left for the app, the oldest levels go first and are no longer undoable. Block buffers from discarded levels are reused. A Pencil tap that lays nothing still takes a level, so Undo always removes the most recent stroke. Dry snapshots only candidate wet ink and oil blocks. Strokes, Dry, Clear, surface changes and Undo execute in input order.

### Measurements

CPU harness (`harness/`), same shared physics as the GPU, 16-bit storage emulated:

| Controlled case | Result |
|---|---|
| Upright 4B, pressure 0.2 / 0.5 / 1.0, one pass on Bristol | Mean core sRGB values of 204 / 82 / 23 on a 0–255 scale. |
| 50 ms ink touch on Bristol, pressure 0.65 | At 0%, 50% and 100% water, the surface film dried in 1.0, 2.1 and 2.6 s (graph paper: 0.4, 1.1, 1.6 s). Dried rim / interior density 1.45 on Bristol, 0.9 on cold-press (pigment settles into the hollows instead). 60 and 120 Hz integration agree within 3%. |
| Blue tracer in a wet cold-press band | At 250 ms, 17% of the tracer had travelled inside the band; at 1 s, 28%, with another 10% carried past the band's original edge as the wash spread (before the paper openness field: 42% and 50%, with 23% past the edge). On a dried band the touch stays inside it and leaves the glaze beneath unchanged. |
| Hair lines across a dried stroke (second difference of row density, relative) | 0.016 at presence 0, 0.25 at presence 1 with 30% water, 0.16 at presence 1 with 100% water. |
| Water brush (load 0, water 100%) across a wet stroke | 16% of the stroke's pigment ends up beyond the stroke along the brush path; the total changes by −1.8% (colour kept in the brush tip). Across a dried stroke none of the stain under the brush lifts. |
| Sponge (absorb 80%, pressure 0.7) held 0.25 s on a wet wash | The water within its radius falls from 575 to 85 units (it leaves a thin film under its face, and its uneven round outline leaves part of the edge of the radius untouched); 17% of the wash's pigment goes with the water. Dried ink under it is unchanged. |
| Sponge dragged across wet ink, wet paint and pencil | Wet ink: pigment beyond the stroke along the path rises from 33 to 80 units while the stroke keeps 54% of its pigment. Wet red and blue paint: volume beyond the strokes rises from 13 to 147 units, carrying both colours. Pencil: graphite beyond the hatching rises from 1 to 74 units, and the hatching loses 13%. |
| Empty, dry ink brush (load 0, water 0) through wet ink | The stroke keeps 54% of its pigment; pigment beyond it only rises from 33 to 44 units, so it lifts without smearing. |
| Dry time (one setting, scaled 4× either way) | A default stroke on flat paper stays wet 1.6 s, 5.1 s and 16.5 s. A broad water stroke kept wet 20× longer spreads to 10789 px against 10917 px at the natural rate on flat paper; on graph and watercolour paper slowed washes reach up to about 1.5× the natural area. |
| Dried wash on Bristol, variation of 8 × 8 px block means | 5.1% with even sizing, 8.0% with the default uneven sizing. |
| Transparent export | An empty canvas exports fully transparent; over white the export matches the flat-white composite within one 8-bit level; white paint exports opaque. |
| The same ink stroke on a 2× canvas (positions, sizes and speeds doubled), averaged 2 × 2 | Pigment per area +0.1%; density field within 9% of the 1× result. Rendered scenes differ by 3–12 sRGB levels on average over the marks, mostly pixel-scale grain. |
| Crop of a box 140 px wide across long ink and oil strokes, trimmed vs whole | Inside the box the trimmed redraw differs by 1.1 sRGB levels on average over the marks (equal mean darkness). In a test page with one stroke across the box and six elsewhere, the strokes to replay drop from 5.0 s to 0.3 s. |
| Ink work for the scripted ink, wash and interaction scenes | 2.0× / 2.5× / 2.1× fewer fine tile-steps than the previous full-rate solver would have run on the same strokes, each step reading about a quarter fewer bytes (16-bit fields, moisture on the coarse grid). 3.4× / 4.1× / 3.5× fewer tile composites (flowing tiles recomposite at 30 Hz, settled ones at 10 Hz). |
| 65-dab diagonal input burst, 2732 × 2048 canvas | Tile bins schedule 84,992 pixel/dab tests where a rectangular dispatch would schedule 1,819,025. |

GPU timings need Metal hardware. `harness/metal_bench/bench.sh` (run by the CI check) replays broad washes, ink lines, pencil and oil on a 2732 × 2048 canvas and prints per-frame GPU time and scheduled tiles, for the working tree and for a baseline commit, on the same GPU. It does not yet cover the larger canvas scales; on the iPad, the `SPLAT_PROFILE` trace below works at any scale. Work grows with the pixels a stroke covers: about 4× at 2× and 9× at 3× for the same drawing.

For an M1 trace, use the **Release** configuration and add `SPLAT_PROFILE=1` under **Edit Scheme → Run → Arguments → Environment Variables**. The Xcode console reports one-second windows of p50/p95 CPU encode time, GPU time, Pencil-down to first presentation, refreshes deferred by a busy GPU, and peak sampled Metal allocation. Compare a single thin line, broad side shading and several intersecting wet strokes at the same canvas size. Instruments’ Metal System Trace shows individual dispatches and missed presentations. The frame budgets are 8.3 ms at 120 Hz and 16.7 ms at 60 Hz.

## Where to tune

| What | Where |
|---|---|
| Per-surface physics (absorbency, surface tension, evaporation, tooth, relief) | `SplatDefaultSurface()` in `Splat/Shaders/SplatTypes.h` |
| Ink deposit (the decal), hair marks | `inkBrushDeposit()`, `inkHairs()` in `SplatCore.h` |
| Ink flow, pooling, rims, drying | `INK_*` constants, `inkFaceFlux()`, `inkPin()`, `inkLocal()`, `inkCoarseFace()`, `inkMoisture()` in `SplatCore.h` |
| Still-wet merging, liftable tide lines | `INK_STAND_*`, `INK_REWET`, `INK_FIX_M` in `SplatCore.h` |
| Eddies where liquids meet (stir, its spread and life, depth gate, size, speed) | `inkStirs()`, `INK_STIR_*`, `INK_SWIRL_*`, `inkStirNext()`, `inkSwirlCorner()` in `SplatCore.h`; `swirl` (eddy speed, px/s) in `SplatDefaultSurface()` |
| Standing water kept level across tiles stepping at different rates | `INK_LEVEL_TOL`, `inkUnlevel()` in `SplatCore.h` |
| Ink fronts branching into water (paper openness, the strength it takes) | `inkFibre()`, `INK_INVADE_*` in `SplatCore.h`; `feather` in `SplatDefaultSurface()` |
| Sponge face (cell size and lumps by softness, streaks when dragged) | `spongePattern()`, `spongeFace()`, `SPONGE_STREAK`, `SPONGE_SQUEEZE` in `SplatCore.h`; `punchSpongeHoles` in `ToolSidebar.swift` for the preset icon |
| Sponge outline (round, square, torn) and kept pattern | `spongeQ()` in `SplatCore.h` (`shape` in `SplatToolParams`); `keptSeed` and `strokeBegan` in `Renderer.swift`; `tearEdges` in `ToolSidebar.swift` for the preset icon |
| Uneven drying, edge texture per paper | `mottle`, `edgeTexture` in `SplatDefaultSurface()`; `paperSizing()` in `SplatCore.h` |
| Wet brush blending, pushing wet ink, lifting damp ink | `INK_BRUSH_*`, `INK_LIFT`, `INK_DRAG_PICK`, `INK_DRAG_GIVE`, `INK_BODY`, `inkBrushMix()`, `inkBrushWork()`, `inkBrushFlush()`, `inkLiftShare()` in `SplatCore.h` |
| Empty dry brush blotting | `INK_BLOT_RATE`, `INK_BLOT_FLOOR`, `inkBlot()` in `SplatCore.h` |
| Sponge smearing ink and paint, smudging pencil, lifting wet ink | `SPONGE_INK_*`, `SPONGE_OIL_WORK`, `SPONGE_LEAD_*`, `spongeBear()`, `spongeContact()`, `spongeLeadContact()`, `spongeScrub()`, `spongeInkWork()`, `spongeLeadWork()` in `SplatCore.h`; the `SPLAT_EXCHANGE_SPONGE` paths of `k_oilBrush` and `k_oilCanvas`, and the sponge branch of `k_inkDeposit` |
| Dry time (k per paper, wet-front rate) | `SplatSurfaceDrying()` in `SplatTypes.h`, `inkFrontRate()` in `SplatCore.h`, `dryingSeconds` in `Renderer.swift` |
| Sponge (how fast it drinks, the film it leaves, how much pressure moves) | `INK_SPONGE_RATE`, `INK_SPONGE_FLOOR`, `spongePress()`, `inkSpongeRadius()`, `inkSponge()` in `SplatCore.h`, matched by `spacing(for:)` in `StrokeEngine.swift` and `contact()` in `CanvasTiles.swift` |
| Ink scheduling (rates, fresh window) | `InkScheduler` in `CanvasTiles.swift` |
| Ink / paint interaction | `BRUSH_INK_*`, `INK_INTO_PAINT`, `brushInkExchange()`, `inkTint()` in `SplatCore.h` |
| Ink dilution curve (water slider) | `inkWaterMultiplier()`, `inkPigmentLoad()` in `SplatCore.h` |
| Pencil darkness, saturation, tooth response, colour mixing | `GRAPHITE_*` constants, `pencilDab()`, `leadMix()`, `leadSheen()` in `SplatCore.h` |
| Water-soluble pencil (share that dissolves, how fast, how strong the wash, how much a brush drags with presence) | `SOLUBLE_SHARE`, `SOLUBLE_RATE`, `SOLUBLE_DEEPEN`, `SOLUBLE_BRUSH`, `SOLUBLE_BRUSH_BASE`, `SOLUBLE_WORK_LO`, `solubleMix()`, `pencilDissolve()`, `pencilBrushDissolve()`, `solubleBrushWork()` in `SplatCore.h`; `solubleTiles` in `Renderer.swift` |
| Documents (file format, folder, autosave interval, thumbnail size) | `encoded()` / `decode()` in `StrokeDocument.swift`; `DocumentLibrary.swift`; `autosave()` in `CanvasViewController.swift` |
| Oil width with pressure (the ink brush's curve, from zero at the lightest touch) | `oilFootprint()` in `SplatCore.h`, matched by `spacing(for:)` in `StrokeEngine.swift` |
| Oil deposit/pickup rates, refill, opacity, relief | `OIL_*` constants, `oilBristles()`, `oilRefill()` in `SplatCore.h` |
| Relief lighting, gloss | `composite()` in `SplatCore.h` |
| Brush form per stroke (oil clumps, ink hairs, nib shape) | `oilBristles()`, `oilContact()`, `inkHairs()`, `inkNibCoords()`, `noise1Morph()` in `SplatCore.h` |
| Resolution scaling of the physics | uses of `S.resScale` in `SplatCore.h` |
| Canvas scales, memory budget | `scales`, `canvasFits()` in `CanvasViewController.swift`; `Renderer.canvasBytes()` |
| Redraw pacing | `Renderer.replayFrame`, `advanceReplay()` |
| Crop trimming margin | `StrokeDocument.parts(of:near:size:)` |
| Colour-mixing weights | `pigmentConcentration()` in `SplatCore.h` |
| Pencil pressure curve, dab spacing, brush load drain | `StrokeEngine.swift` |
| Default sizes, setting ranges, presets | `CanvasViewController.swift`, `ToolSidebar.swift` |

## Verification harness (`harness/`)

Runs the same physics on the CPU on Linux or macOS with clang. `StrokeEngine.swift` generates the dabs from scripted Pencil input (240 Hz samples, 120 Hz frames).

```sh
cd harness
make check                         # mock-compile Kernels.metal
make test                          # stroke scheduling, physical swatches, conservation and the erasers
make run SWIFTC=/path/to/swiftc    # render all scenarios × surfaces → build/out/*.png
SWIFTC=/path/to/swiftc swiftstubs/typecheck.sh
metal_check/check.sh               # Xcode on a Mac with tier-2 Metal; also runs metal_bench/bench.sh
```

On a Mac, the C++ harness needs Homebrew LLVM (`make CXX=$(brew --prefix llvm)/bin/clang++`) for OpenMP. Sample output is in `docs/harness/`.

The iPadOS build workflow compiles the unsigned Release app and links its Metal library with Xcode. Its offscreen renderer check compares actual pixels through two undo levels, wet ink, oil, Dry, paper changes, redraws at 1× and 2× and export on a Metal-capable Mac. The physical M1 iPad trace and in-hand Pencil assessment remain open.

To reproduce the small previews, run `build/strokegen swatch build/sample.dabs pencil` or replace `pencil` with a water fraction (and optionally a presence value after it). Use `build/strokegen flow build/flow.dabs` for the wet crossing, `blend` for the water brush and `papers` for the paper switch. Replay any file with `build/run`, a paper index (0 flat, 1 graph, 2 watercolor, 3 dot; add 16 for dark stock), an output prefix and optionally a canvas scale (e.g. `2` renders the same strokes on a 2× canvas), a paper density (default: the scale; a smaller one magnifies the strokes as a crop does) and a crop box `x y w h`; with `SPLAT_EXPORT=1` it also writes the transparent export of each snapshot. `stamps` shows the per-stroke brush forms; `trim whole` / `trim trimmed` give the crop-trimming comparison. `python3 make_docs.py` composes the images in `docs/harness/` from those renders.

## Known limitations of this pass

* No layers. Documents are saved only on the iPad (Application Support), not to Files or iCloud.
* Pencil smudged by the sponge keeps the soluble share already at the pixel it lands on, not the share it came from.
* Changing the canvas scale clears the drawing (Replay → Resize redraws it instead).
* A redraw takes about as long as the drawing was active (strokes plus ink drying), longer at higher resolution.
* At touchdown, a stroke waits (up to about 40 ms) for the first measured Pencil force, and the samples before it take that force instead of iPadOS's placeholder estimate. After that, forces are used as first reported: later refinements (`touchesEstimatedPropertiesUpdated`) and predicted touches are not used, because a stateful wet-media engine can't undo a dab cheaply.
* Ink and oil lay no dab at touchdown. The tip wobbles by a pixel or so as it lands, so a brush lays nothing until it leaves a dead zone around the touchdown point (6% of the brush size, at least 1 px), then opens from zero width over 35% of the brush size, with the dwell (pooling) of that slow start scaled down the same way. Ink that rests long enough to pool (0.12 s) and a tap still mark at full pressure. A redraw that resumes part-way through a stroke does not taper.
* The ink brush ignores tilt.
* Dried ink is nearly permanent: a wet brush lifts about 3% of the stain under it; there is no deeper re-wetting of fully dry ink.
* Eddies in wet ink move at most about 25 px/s, the speed the full-resolution grid carries at 60 Hz. Faster swirling (ink thrown into fine filaments within a second) would need the ink to be advected several times per frame.
* A water brush laying a lot of water into a wet line leaves a pale dome with a ring where the stroke starts, a bloom; there is no control for how much water it lays apart from the Water slider.
* The transparent PNG is exact over white. Glazes recovered by colour-to-alpha are approximations over other backgrounds.
* Large washes can still cover most of the native-resolution canvas. Undo memory grows with the area touched by each of the two saved edits.
* Paint relief is lit by a fixed light; there is no environment reflection.
* Moving the drawing dries it first, so a wet wash can't be dragged and kept wet. The preview while dragging lays the marks (composited on white) over the paper by multiplying, with opaque paint covering; it differs from the result by about 2 levels in 255 on average, most where ink was still wet. A move's undo level snapshots every block that has held marks and every block they land on, so on a large canvas it can take as much memory as a canvas-wide wash.
* Saved drawings are now file version 2 (moves); a build from before this one reports them as made by a newer version.
* Brush tuning uses controlled CPU renders. Comfortable force and perceived lag need assessment with a physical Pencil.
