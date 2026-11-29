# Pencil and ink on M1 iPad

**Proposed for review** · Based on Splat commit `f8c8aa1`

A single 4B stroke should go from broken silver-gray grain to a nearly black core as the artist presses down. An ink stroke should keep moving after lift. A pause should leave a pool that can feed a thinner section of the same stroke, with a dried shape that records both the brush pressure and the amount of water. Art Set 4 is the reference for judging the feel in hand.

## What the current engine gives us

Splat already tracks graphite, burnish, paper relief, surface water, fibre moisture, suspended pigment and dry stain. It also has coalesced Pencil input and a CPU harness that runs the shared brush equations. The first implementation should build on those assets and keep the existing size, load and water controls.

| Finding at the base commit | Consequence for the work |
| --- | --- |
| In `CanvasView.swift`, a reported force of zero falls back to 0.35. In `StrokeEngine.tick`, the time since the last dab also determines whether a brush is resting. | A light touch can acquire medium pressure. A wide, slowly moving brush can pool at an earlier position while waiting to travel one dab spacing. Fix the input before tuning the materials. |
| `pencilDab` already changes contact with pressure and tilt. The composited graphite colour and coverage impose a lower limit on the resulting tone. | Raising the deposit rate alone will saturate the stroke early. Tune grain contact, deposit and displayed reflectance together. |
| `inkPairFlux` and fibre diffusion advance per substep, while absorption and evaporation use seconds. `Renderer` always schedules two substeps representing 1/120 s per draw. | Changing frame cadence can change real drying time. Changing the number of substeps can change spread relative to drying. Define a common time scale before calibrating the water slider. |
| Each pencil or ink batch visits its bounding rectangle and tests its dabs at every pixel. Input beyond the shared 4,096-dab frame buffer can be skipped. | A quick diagonal or a delayed frame can generate work over untouched paper. Count candidate tests and verify that bursts retain their stroke tails. |

## Input and graphite

Preserve measured Pencil force through touchdown and lift. Apply a light, time-based pressure filter, then calibrate the pencil response with a comfortable firm stroke on the M1. Keep tilt and azimuth continuous through turns. Space dabs against the contact footprint and weight deposits by distance travelled so a faster hand or a different event cadence produces comparable graphite coverage. For ink, distinguish a stationary tip from fresh movement shorter than one dab spacing. Account for a hold exactly once when the brush starts moving again.

For graphite, combine the existing relief with fine grain fixed in paper coordinates. Light pressure should touch isolated fibre peaks. Mid-pressure should connect those islands while retaining holes and darker flecks. Firm upright contact should compress the tooth and fill most gaps in one pass. Tilting the Pencil should spread the same force over a wider ellipse aligned with the barrel. Keep the contact bounds large enough to include the shifted side of the lead and its antialiased edge. Judge darkness on the final composited sRGB image, including the existing lighting and sheen.

## Ink from contact to dry stain

1. **Deposit.** Treat load as the amount of ink mixture in the brush and water as its dilution. At equal load, more water should put down a deeper film with less pigment per unit volume. At 0% water, straight ink still has a liquid carrier. At 100%, the brush leaves a pale, visible wash. Pressure opens the belly and raises the delivery rate. Distance deposits a thin connecting film on fast flicks. Time in contact feeds a pool until the local film fills or the reservoir runs down. A spent brush should break up along its hairs.
2. **Transport.** Exchange water between neighbouring cells down the gradient of paper height plus film depth. Carry suspended pigment at the donor's concentration. Use equal and opposite fluxes across each face and limit total outflow to the available water and pigment. Give dry fibres a threshold for the wet front to advance. Lower that threshold on damp paper so touching strokes join and a new colour can travel into an older wet stroke.
3. **Drying.** Transfer absorbed water to the fibre layer and a corresponding fraction of pigment to stain. Evaporation removes water and leaves pigment behind. Faster evaporation at an exposed rim should draw liquid from the interior. Valley-dependent settling should make cold-press granulate. Transfer residual suspended pigment to stain as the last film disappears. The resulting rim should follow the moving wet boundary, including pools and constrictions.
4. **Visible flow inside the stroke.** In the harness, lay down a pale wet band, touch one end with concentrated coloured ink, then lift. Save frames at lift, 0.25 s and 1 s. Track the second pigment along the original band and measure spread outside it separately. The coloured front should travel inside the wet band after input ends. Repeat over a fully dried band to check that the original stain stays put.
5. **Time and tile edges.** Use elapsed time for transport, absorption, settling and evaporation. Bound the timestep for stability and subdivide long display intervals. Handle app suspension separately so resuming avoids a long catch-up frame. Set the wet-tile halo from the maximum movement per step and the GPU readback delay. Test crossings at tile and canvas boundaries for seams, lost pigment and stale state in alternating textures.

| Paper | Expected result from the same stroke and water setting |
| --- | --- |
| Smooth Bristol | Light pencil has a relatively continuous trace. A wet ink pool sits on the sized surface, holds a defined edge and often dries with a darker rim. |
| Graph paper | Light pencil picks up fine fibres. Ink absorbs faster, with short irregular feathering at the edge. The printed grid remains visible through a dilute wash. |
| Cold-press watercolor | Side shading skips low spots. A wash takes irregular paths through the relief and leaves more pigment in hollows, especially where the artist pressed and paused. |

## Rendering and cost

Use the existing 16 × 16 tile grid to bin pencil and ink dabs by their actual footprint. Each tile should receive its overlapping dabs in stroke order. Split oversized bursts into ordered batches, using the same bounds for deposition, dirty regions and undo. Keep a dependency halo for compositing where lighting samples neighbouring pixels. Retain sequential bristle exchange for oil and exercise ink-over-oil and oil-over-pencil through the normal app path.

Profile frame-slot waits, undo allocations, dab evaluation, ink simulation and compositing independently. If the GPU queue is full, keep accumulating input and submit it in order when a slot is available. Compare sparse snapshots with the current full-canvas undo allocations if pen-down or peak memory dominates. Preserve stroke boundaries when several strokes arrive before a draw. Tune tile dispatch and wet-cell traffic before considering a coarser fluid grid, which could erase hairlines or introduce visible tile seams.

## Delivery and acceptance

Each stage should leave a reviewable build. The numerical targets below are proposed tuning criteria. Device timings still need an M1 trace.

| Stage | Evidence for review |
| --- | --- |
| 1. Record the baseline | Replay identical taps, flicks, pressure ramps, side shading, paused lines and intersecting colours. Save wet, partly dry and fully dry swatches on all three papers. On the M1, capture a Release trace at native canvas resolution for an ordinary pencil line, a large tilted pencil and several overlapping wet strokes. Record device, refresh rate, brush size and wet area. |
| 2. Input and graphite | Compare one-pass upright strokes at light, medium and firm pressure. On Bristol, aim for a mean sRGB core below 50/255 under firm pressure and at least 20 levels between adjacent test pressures. Inspect midtone grain and side shading at native size. Check taper, endpoint and texture continuity across dab batches. |
| 3. Wet ink | With identical path, load and pressure, compare 0%, 50% and 100% water on each paper. Measure initial water and pigment, pigment transported outside the initial contact, surface-film lifetime and rim-to-interior density. Film volume, spread and lifetime should generally increase with water. Compare a feather-light line and a pressed pool, wet-on-wet colour exchange and a crossing over fully dried ink. |
| 4. Solver and renderer checks | In an isolated swatch, keep suspended plus deposited pigment within 0.5% of the deposited mass and verify finite, nonnegative state throughout. Replay at 60 and 120 Hz and with intermittent dropped frames. Aim for dry times within 10% on the controlled swatch. Exercise both undo levels while ink spreads, Dry, Clear, surface changes, and a burst exceeding the old frame limit. Run the existing oil and mixed-media scenarios. |
| 5. M1 acceptance | Compare baseline and branch with the same inputs using Instruments and Metal frame capture. Record p50/p95 CPU and GPU times, missed presentations, peak memory and input-to-first-visible-mark where measurable. Target the 8.3 ms budget for ordinary single-brush work on a 120 Hz iPad Pro and the 16.7 ms budget at 60 Hz. Report sustained heavy-wash results separately. Build with Apple's Metal compiler and use a physical Pencil to judge pressure, drag, pooling and visible flow after lift. |

The first review decision is the proposed water behaviour at full dilution and the darkness attainable in one firm 4B pass. Those choices set the reference swatches for the subsequent performance work.
