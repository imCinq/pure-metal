# Shaders (Layer 1): design

Status: design revised after review 1, not implemented. Target release 1.0.0. Setting lives in the new Visuals section.

## Goal and bar

Add depth to the vanilla look without changing textures or colors: soft corner shadows, glowing lights, distance haze with a
richer sky, light shafts. The approved tooltip is the contract:

> Experimental. Adds depth to the vanilla look: soft shadows in corners and under leaves, glowing lights (brighter on HDR
> screens), distance haze and a richer sky. Textures and colors stay vanilla.
> Low: corner shadows and glow. Medium: adds haze and sky. High: adds light shafts.
> Off costs nothing and looks exactly like vanilla.

Quality bar ("must be perfect"): no shimmer or crawling noise in motion, no halos around edges, no banding in gradients,
no darkening of light sources or the sky, no effect where it makes no physical sense (underwater, Nether sky, blindness),
stable at every Render Scale and with MetalFX Temporal, and Off is byte-identical to today (no pass split, no allocation).

| Preset | Ambient occlusion | Glow (bloom) | Haze + sky glow | Light shafts | Budget at 2560x1440, base M-series GPU |
|---|---|---|---|---|---|
| Off | - | - | - | - | 0 ms, identical frames |
| Low | half res, 2 slices x 3 steps | yes | - | - | <= 0.6 ms |
| Medium | half res, 3 slices x 4 steps | yes | yes | - | <= 1.0 ms |
| High | full res, 4 slices x 6 steps | yes | yes | yes | <= 1.8 ms |

Budgets are measured at render resolution (after Render Scale), with -PpassTiming at the fixed bench spot (tp 0 140 0 0 40).

## Where the passes run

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

0. Setting (Visuals section, Off/Low/Medium/High, default Off, live toggle), config key, plumbing; the pass segment with an
   identity compute; effective projection capture; Sodium projection check; emissive research. Prove: Off identical,
   segment identical, split cost measured.
1. AO. 2. Bloom. 3. Haze and sky glow. 4. Light shafts. 5. Tuning, performance, review.
Each phase: implement, offline test, in-game owner check, review, local commit.
