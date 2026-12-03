# Shaders: design

Status: design v2 (scope expanded by the owner on 2026-12-03), not implemented. Target release 1.0.0. Setting lives in the
Visuals section (Off/Low/Medium/High, default Off).

## Goal and bar

The owner's target is the look of full shader packs (Complementary/BSL class): real sun shadows, water reflections,
volumetric clouds, color grading with warm sunlight, plus atmosphere (AO, glow, haze, sky glow, light shafts), and more
where we can. Quality bar: "must be perfect". No shimmer, crawling noise, halos, banding, ghosting, light leaks, shadow acne
or peter-panning; correct in every dimension, weather and time of day; stable at every Render Scale and with MetalFX
Temporal; Off is byte-identical to today with zero cost.

The approved tooltip promised "textures and colors stay vanilla"; that promise is dropped. New tooltip text is written in
phase 9 from what actually ships.

Reference: github.com/GaelQuinta/minecraft-metal-shaders is studied for ideas, parameters and documented pitfalls only. None of its code is copied; every shader here is written for Pure Metal.

## Features

| Feature | Approach (decision) | Where |
|---|---|---|
| Sun shadows | Voxel ray-traced shadows (block-exact), see below | P1 (deferred, on opaque) |
| Warm sunlight and sky ambient | Relight opaque pixels: sunlit gets sun color, shadow gets sky ambient | P1 |
| Ambient occlusion | GTAO (Layer 1 section) | P1 |
| Water reflections | Water surfaces flagged by our own pipeline patch; SSR + sky/cloud fallback, Fresnel, wave normals, sun glint | P2 |
| Volumetric clouds | Ray-marched cloud layer replacing vanilla clouds, temporally accumulated at reduced res | P2 |
| Haze, sky glow | Layer 1 sections | P2 |
| Light shafts | Layer 1 section (shadowed by the voxel shadow term too) | P2 |
| Glow (bloom) | Layer 1 section | P2 |
| Color grading | Filmic tone curve, time-of-day white balance, gentle saturation, applied last | P2 end |

Presets (to be finalized from measured cost): Low = AO, grading, glow, warm light without shadows. Medium = adds shadows,
haze, sky glow, water reflections (sky/cloud only). High = adds SSR on water, volumetric clouds, light shafts, full-res AO.
Expected cost of High is several ms at 1440p; budgets are set after phase 0 measurements, and every feature has its own
measured cost line in docs/BENCHMARKING.md.

## Sun shadows: voxel ray tracing

Why not shadow maps: a shadow map needs the world drawn again from the sun, including chunks the camera culled (a tree behind
the player shadows the ground in front). With Sodium that needs deep integration into its render lists (what Iris does), and
shadow maps bring acne, peter-panning, aliasing and cascade seams. The world is made of blocks, so tracing the sun ray
through an occupancy grid of the nearby world gives block-exact, stable shadows, independent of vanilla vs Sodium, culling,
or Render Scale.

- Occupancy volume: a GPU 3D texture of the world around the camera (initial target 256 x 192 x 256 blocks, 1 byte per
  block; up to 2 bits per sub-block for slabs, stairs and similar partial shapes in a later refinement), camera-centered
  and toroidally addressed so moving only uploads the new slices. Fed from client chunk data (the LOD code already reads
  block states, lod/CoarseMesher.java) on chunk load and on block updates; uploads are incremental and budgeted per frame.
- Per-block classes: empty, full opaque, partial (shape approximated by its collision/occlusion shape), leaves (cutout:
  partial transmittance so sunlight dapples through canopies), glass and other transparent (no shadow), water (no opaque
  shadow; caustics later).
- Tracing: per opaque pixel, reconstruct world position and normal from depth, offset along the normal, march toward the sun
  with a 3D DDA (max 96 blocks), early out on hit. Leaves accumulate transmittance. Beyond the volume: fade to unshadowed
  (or a coarse heightmap shadow for far terrain).
- Soft edges: sun angular size via jittered sun direction (IGN), with a small spatial denoise; contact-hardening comes for
  free from distance.
- Entities and the player do not exist in the volume: screen-space contact shadows (short ray-march in the depth buffer
  toward the sun) cover them and fine detail.
- Lighting response: vanilla colors already include sky light and block light from the lightmap. The relight multiplies
  shadowed pixels toward a cool sky ambient and sunlit pixels toward a warm sun color, weighted by the pixel's sky exposure
  (so caves and interiors lit by torches are untouched) and by N dot L from the reconstructed normal. Exact model and how to
  estimate sky exposure per pixel (lightmap coordinate from a pipeline patch, as for emissive) is a design-review question.

## Water reflections

- Water pixels are flagged by Pure Metal's own pipeline translation: the translucent terrain fragment shader (vanilla and
  Sodium, identified like Fast Terrain identifies terrain) gets an extra output with a water flag and the surface height,
  water identified by its atlas sprite region (water still/flow), known at runtime from the block atlas.
- Normals: procedural animated waves (summed Gerstner-like octaves in world space, scaled down near shores and with
  distance); vanilla water is flat.
- Reflection: screen-space ray march against the opaque color and depth captured at P1 (before translucents), hierarchical,
  with edge fade; misses fall back to the sky (analytic sky matching vanilla sky color and our clouds). Fresnel (Schlick),
  sun glint (GGX), underwater view disables it. Rain adds ripples.

## Volumetric clouds

- Replace vanilla clouds when enabled (vanilla cloud setting Off still means no clouds). Cloud layer at the vanilla cloud
  height, shaped by tiling 3D noise (Perlin-Worley base, Worley detail), coverage from weather (more and darker in rain).
- Ray-marched at quarter res with blue-noise offsets, temporally accumulated with reprojection from the camera motion
  (history rejected on disocclusion), then depth-aware upsampled. Lit with a sun-direction light march (Beer + powder,
  Henyey-Greenstein dual lobe), ambient from sky color, sunrise/sunset tint.
- Composited behind terrain using depth; shadows from clouds onto terrain (optional, from the same noise).

## Color grading and warm lighting

- Applied last, in linear: exposure-neutral filmic curve (shoulder only, toe preserved so vanilla darks stay readable), white
  balance by time of day (warm at sunrise/sunset, neutral at noon, cool blue at night), mild saturation boost, vignette off.
- Must never clip the HUD (HUD is drawn later) and must keep the HDR highlights path working.

## Where the passes run

Layer 1 notes below (AO, glow, haze, shafts) remain valid and are part of v2.

Everything works in render-resolution space (the scaled world target when Render Scale is on), before any upscale.
Design review 1 (GPT-6.2 Sol, 2026-12-03) found five blockers in the first draft; the decisions below resolve them.

1. **P1, after opaque geometry**: AO. Target then holds sky, opaque and cutout terrain, opaque entities and block entities;
   translucent terrain, water, particles, clouds, weather and world border come later. AO never touches them.
   - OIT path: vanilla already closes the solid pass before transparency (`executeOit`); AO runs at that real boundary.
   - Classic path (`executeSolid` and `executeClassicTransparency` share one RenderPass): a **pass segment** in Pure
     Metal's own backend. `MetalRenderPass` ends its native encoder through the normal close path (store actions, deferred
     clears, trace, timestamps, probes, Metal 4 publish), the AO compute runs as its own encoder, then the pass reopens through
     the normal open path with Load on every attachment, and the Java binding cache is fully invalidated so every binding
     (pipeline, uniforms, inline constants, vertex/index buffers, samplers, viewport, scissor, cull, winding, depth bias,
     stencil reference, debug groups) is re-sent on the next draw. No native state replay; the Java layer rebinds by itself.
     Proof test: a draw after the segment that reuses its previous bindings renders identically.
   - Attachment contract (preflight; any miss disables AO for that frame, logged once): exactly one single-sample color
     attachment equal to the main target's view, the full render area, readable depth; combined depth/stencil stores and
     reloads both aspects. World color has no ShaderWrite: compute writes an AO scratch texture, then an RGB-only render pass
     (alpha write mask off) multiplies it in. Metal 4: render -> compute -> render dependencies and scratch residency and
     lifetime registered. Split cost measured with normal encoder merging on (passTiming disables merging, so also measure
     whole-frame GPU time without it).
2. **P2, after world transparency, before the hand** (the existing pre-`render3dHud` hook, where Temporal prepares).
   Depth is still the world's (the hand clears it right after), the automatic world screenshot, outlines and vanilla post
   effects have not run. Haze and sky glow, light shafts, then bloom (extraction, chain, composite) all run here.
   - MetalFX Temporal: its motion and reactive data are captured here too. Shaft and bloom contributions are written into
     the reactive mask in proportion to their strength so moving halos do not ghost; the temporal history resets when the
     preset changes.
3. **P3, HDR halo weight** (`HdrHighlights.endWorld`, after upscale): the bloom pass keeps a halo-weight texture; the HDR
   mask writer combines it with its own weight (max) before the HUD blends, so glow can reach EDR headroom.

If a hook does not run, the effects depending on it turn off and log once. With Shaders Off nothing above runs or allocates.

## Depth and projection

- Reverse-Z: depth clears to 0 (`RenderScale` clear). Reconstruct with the **effective raster projection**: the exact
  matrix uploaded at the level projection call (vanilla's modified projection plus Pure Metal's jitter), captured in the
  existing `getBuffer` wrapper, plus the viewport and Y convention. Sodium supplies its own copy at the same call site:
  phase 0 verifies in game that Sodium's terrain uses the same jittered matrix (a debug comparison), else AO stays off with
  Sodium until fixed.
- Sky coverage: depth still at the clear value **and** the overworld sky pass ran this frame (actual sky-pass eligibility,
  `doesMobEffectBlockSky` for blindness and darkness). Cloud coverage: clouds write depth on the classic path; on OIT they
  have their own depth target, which phase 4 reads explicitly.

## Emissive coverage

Brightness cannot identify light sources (snow scores like glowstone; dim or cool emitters are missed). Emissive coverage
must be explicit: phase 0 research checks whether the block-light coordinate reaches the terrain and entity fragment
shaders (vanilla and Sodium) and whether the main target's alpha is free during the opaque phase, so a small own shader
patch (accepted by Fast Terrain like the LOD patch) can mark full-block-light emitters. AO skips marked pixels; bloom extracts
from marked pixels and the sun disk only. Until that exists, bloom and the AO guard stay off rather than guess.

## Ambient occlusion (P1)

Algorithm: GTAO (Jimenez et al. 2016, "Practical Real-Time Strategies for Accurate Indirect Occlusion"), cosine-weighted,
with the thickness heuristic.

- Normals reconstructed from depth at full res, choosing for each axis the neighbor with the smaller depth difference
  (avoids normals bending across silhouettes). Blocky geometry makes these exact on faces.
- Radius in world units: 1.25 blocks, linear falloff over the last 30 %. Screen radius clamped to 1/8 of the view height so
  close-up walls do not cost more or produce huge blotches.
- Thickness heuristic so thin geometry (grass, flowers, fences, leaves) does not cast halos on what is behind it.
- Slices and steps per preset (table above); per-pixel slice rotation and step offset from a 4x4 IGN pattern.
- Denoise: depth- and normal-aware separable blur (radius 4 half res, 3 full res). Half-res results are upsampled with joint
  bilateral (depth) weights so edges stay sharp. No temporal history (no ghosting); with MetalFX Temporal the jitter averages.
- Half res is coverage-aware: each half-res sample takes the nearest depth of its 2x2 quad, upsampling rejects by depth and
  normal, and pixels at a discontinuity with no valid neighbor fall back to full-res AO (or neutral). Moving foliage and
  fences must not flicker.
- Apply: color.rgb *= mix(1, ao^1.4, strength) with strength 0.6, never below 60 % of the pixel's value (vanilla smooth
  lighting already darkens corners; this must not double it). Vanilla smooth lighting already darkens block corners, so this is the larger-scale contact shadow on top; tune so a
  flat open field shows no visible change and a room corner or the underside of a tree reads clearly.
- Not applied to: sky pixels, emissive pixels (guard), pixels beyond 80 % of the render distance (fades out from 60 %), and
  the first 0.1 blocks (avoids self-shadowing the near plane).

## Glow / bloom (P2, last)

- Source: linear color times the emissive guard weight (same detector as HDR Highlights, so the same things glow), with a
  soft knee. First downsample uses the 13-tap filter with Karis (luma-weighted) average to stop fireflies.
- Chain: half res down to 1/64 (6 levels), 9-tap tent upsample, accumulate with per-level weights tuned for a tight core and
  a soft wide halo.
- Composite: additive in linear, intensity 0.06 SDR. "Brighter on HDR screens": with HDR Highlights active, write the bloom
  so the present pass's highlight weight covers the halo core, letting it extend into EDR headroom.
- Off in the menu background world blur and with blindness or darkness (a smooth fade needs an extra input; phase 3 adds it).

## Haze and sky glow (P2, first; Medium and High)

Overworld skybox only, fog type NONE (not underwater, lava or powder snow), not with blindness or darkness.
- Aerial perspective: in-scattering by distance and height: density falls off exponentially with altitude (valleys hazier
  than peaks), applied from 25 % of render distance, staying below vanilla fog so it adds depth rather than replacing fog.
  Color: sky color blended toward the sunrise/sunset color in the sun's direction (Henyey-Greenstein, g = 0.7).
- Sky glow: a soft Mie halo around the sun on sky pixels and faintly on distant terrain, sunrise/sunset tinted, faded by sun
  elevation and by rain (rainBrightness).
- Never brightens the sky beyond the sun's own color; never changes color within the first 25 % of render distance.

## Light shafts (P2, after haze; High)

Only when the sun is above the horizon, in the overworld, fog type NONE, not raining hard, and the sun is within or near the
screen (fade by angle between view and sun).
- Occlusion mask at quarter res: explicit sky coverage near the sun times cloud transmittance. Terrain and clouds occlude.
- The sun projection is clipped; shafts fade out at the viewport edge, and the composite rejects by full-res depth so the
  blurred sky never bleeds across nearby silhouettes.
- Radial blur toward the sun's screen position: two cascaded passes of 24 samples with IGN jitter and exponential decay.
- Composite: additive in linear, sun-colored (sunrise/sunset tinted), intensity faded by sun elevation, rain and view angle.
  Shafts must never show as streaks across the HUD or in the hand, and never appear when the sun is behind the camera.

## Edge cases that must hold

Day, sunrise, sunset, night, rain, thunder, snow; underwater; lava; powder snow; Nether; End; blindness; darkness;
spectator; F1; F5 third person; screenshots (F2); panoramic screenshots; pause menu background; resizing the window;
toggling the preset live; Render Scale 50-100 %; MetalFX Spatial and Temporal; Native AA; HDR Highlights on and off;
Sodium; Distant Horizons (haze over LODs, AO on LOD terrain or clean skip); Metal 3 and Metal 4; Fast Terrain on and off.

## Verification

- Offline native test (tools/test_shaders.m): synthetic depth scenes. Flat plane: AO within 2 % of 1. Room corner: AO
  well below 1 near the corner. Sky depth: untouched. No NaN or Inf. Bloom of an empty image is zero. Dither keeps a
  smooth ramp free of 8-bit steps. Output identical when the preset is Off.
- In game, fixed spot: A/B screenshots Off/Low/Medium/High at noon, sunset, night, rain, underwater, Nether, plus a moving
  capture for shimmer. Owner approves each effect visually before the next one starts.
- Performance: -PpassTiming per preset against the budgets.

## Implementation phases

0. Settings (done, c1d13d5); pass segment with identity compute; effective projection capture; Sodium projection check;
   research: block-light/sky-light coordinates and a water flag reachable through our pipeline translation.
1. Shared frame data, depth reconstruction, dither and float intermediates; debug views (F3 toggle) for each buffer.
2. AO. 3. Voxel occupancy volume (CPU feed, toroidal upload). 4. Sun shadows and warm relight. 5. Color grading.
6. Volumetric clouds. 7. Water reflections. 8. Haze, sky glow, light shafts, glow. 9. Presets, tooltip, tuning, performance,
   full review, owner sign-off.
Each phase: implement, offline test, in-game owner check (screenshots at fixed spots: noon, sunset, night, rain, forest,
cave, ocean, Nether), review, local commit.
