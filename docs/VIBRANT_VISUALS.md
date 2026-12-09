# Vibrant Visuals on Metal

The Shader Style **Vibrant Visuals** (Pure Metal settings → Shader Style; saved as `shadersStyle=vibrant_visuals`) is Pure Metal's own deferred
renderer modeled on Minecraft's Vibrant Visuals: pixel lighting, sun and moon shadows, glow, water, 3D-lit clouds and an eye adaptation. At runtime it is Metal only:
our GLSL in `vibrantvisuals/shaders/` is translated to MSL at build time and compiled into one metallib per dimension.

No shader pack is shipped or used: no pack GLSL, textures, `block.properties` or `shaders.properties`. The code and the look values (sun, moon and
sky key frames over the day, light levels, tone curve, water, cloud and fog constants) are our own. There are no texture files:
the water's relief comes from the game's own water texture in the block atlas (`WaterMarkPatch`), the caustics are computed in `lib/water.glsl`.

## Build

- `vibrantvisuals/shaders/pipeline.txt`: the buffers (index, format, clear or keep, size) and the passes in frame order. `#` starts a comment.
- `vibrantvisuals/shaders/passes/*.fsh`, `lib/*.glsl`: the passes and their shared code (below).
- `vibrantvisuals/shaders/materials.txt`: the material class of each block (see Materials).
- `vibrantvisuals/translate.sh` → `tools/vibrantvisuals/TranslateVibrantVisuals.java`: shaderc + SPIRV-Cross (LWJGL), GLSL → MSL into
  `vibrantvisuals/msl/<dim>/` (`DIM_NETHER` / `DIM_END` defines), plus `passes.txt` (the uniform block layout, the passes per dimension with targets
  and sampler slots, the buffer formats). Loose uniforms become one std140 block filled by name in `VibrantVisuals.fill`; samplers must be literal
  `uniform sampler2D name;` lines with names from the translator's list, at most 16 per stage. Run it again after a shader change.
- `vibrantvisuals/build-metallib.sh` (Gradle task `buildVibrantVisuals`, run by `processResources`): `xcrun metal` → `build/vibrantvisuals/<dim>.metallib`.
  The jar carries the three metallibs, `passes.txt` and `materials.txt` under `assets/puremetal/vibrantvisuals/`.

Offline tests (no game): `tools/TestVibrantVisualsShadow.java`, `TestVibrantVisualsMaterials.java`, `TestVibrantVisualsSky.java` (usage in each file).
Offline GPU bench: `tools/bench_vibrant_visuals.m` runs the overworld passes on a synthetic scene (a lake with a wall behind it, land, sky with the
cloud layer) and prints each pass's GPU time; `--dump`/`--ref` compare the final picture of two builds. It does not cover the shadow map trace, the
water marks or the game's own drawing, and its smooth scene compresses better than the game's, so the passes that mostly move memory look cheap.
At 2560 × 1440 on an M3 Pro the passes take about 4 ms.

## Code

Vibrant Visuals' own code:

- Java: `visual/vibrantvisuals/` (the frame, sky, shadow schedule, materials, players, view bob, Distant Horizons depth) and `backend/MetalVibrantVisuals.java`
  (the native calls; it stays in `backend` for the package-private `MetalNative`).
- Native: `src/main/native/vibrantvisuals.inc.m` (included at the end of `puremetal.m`).
- Shaders: `vibrantvisuals/` (GLSL, translator script, metallib build), `assets/puremetal/shaders/vibrantvisuals_pack.glsl` (the G-buffer packing).
- Tools: `tools/TestVibrantVisuals*.java`, `tools/bench_vibrant_visuals.m`, `tools/vibrantvisuals/`.

Hooks in shared code, each behind `Shaders.vibrantVisuals()` (Shader Style) unless noted:

- `visual/Shaders`, `ShadersOptions`, `scale/SodiumScaleOptions`, `scale/ShaderStyleUi`, `scale/PureMetalOptionsScreen`, `mixin/ui/sodium/*`,
  `mixin/ui/reese/*`: the Shader Style option.
- `visual/ShaderPasses`: hands the frame to `VibrantVisuals` (capture, after the opaque pass, composite) and frees Pure Metal's own effects.
- `lod/LightPackShaderPatch` (a second specialization constant beside the light packing one), `backend/MetalPipeline` and `MetalRenderPass`
  (the G-buffer and water mark variants), `visual/WaterMarkPatch` (the water relief; Pure Metal's water marks are unchanged with `size.z` 0).
- `backend/MetalVoxels` (the boxes copied each frame, for the shadow map), `visual/voxel/VoxelFeed` (the volume is built under Vibrant Visuals).
- `mixin/compat/DistantHorizonsCopyMixin` (only with the Distant Horizons experiment).
- Shared fixes that also apply to Pure Metal's own shaders: `mixin/SubmitNodeCollectionBreakingMixin` (block cracks after the packed opaque pass,
  any Shaders level), `visual/voxel/VoxelShapes` (farmland and dirt path as their exact 15/16 box), `lod/LodTextureRepeat` (light packing also
  on a Sodium text the LOD patch does not know; the packing patch checks its own anchors).

## Frame

| Step | Where | What |
|---|---|---|
| capture | `VibrantVisuals.capture` (from `ShaderPasses.captureFrame`) | camera, matrices, sun/moon, weather, biome; the daylight (`VibrantVisualsSky`) |
| terrain | `LightPackShaderPatch` constant 79 `PM_VIBRANT_VISUALS`, `MetalPipeline.packState(..., vibrantVisuals)` | opaque terrain writes the packed G-buffer (`vibrantvisuals_pack.glsl`: albedo, face, material, sky and block light) into the RGBA16F world color |
| P1 | `VibrantVisuals.afterOpaqueClassic/Oit` → `MetalVibrantVisuals` | `pm_depth`, `pm_unpack`, `deferred`: the lit terrain goes back into the world color, gamma encoded at the current exposure |
| translucents | vanilla | blend over it in those screen terms |
| crack overlay | `SubmitNodeCollectionBreakingMixin` | with any Shaders preset every block's breaking cracks go to the translucent phase (vanilla: only translucent blocks'), so they multiply screen colours, not the packed G-buffer or light pack (otherwise rainbow cracks). Both overloads: with Fabric API, LevelRenderer calls the Fabric Renderer API's overload with a mesh; priority 1500 to inject into that merged method |
| P2 | `VibrantVisuals.composite` → `MetalVibrantVisuals.composite` | `pm_water`, `pm_rescale`, `vv_volume`, `vv_reflect`, `vv_scene`, `vv_exposure`, bloom `vv_down1..6` / `vv_up5..1`, `final`, before the hand |

The passes:
- `unpack.fsh`: the G-buffer (albedo and class, normal, block and sky light); vanilla's face shade (`pmFaceShade`) divided out; sun, moon and stars the
  game drew into the sky kept apart as light (colortex4).
- `deferred.fsh`: the sky (`lib/sky.glsl`: zenith-horizon gradient, Rayleigh-like strength, the low sun's glow) and the terrain: the key light (sun by
  day, cold white moon by night) with wrap, light through leaves and plants, a GGX highlight (F0 0.04, no metals), voxel and cloud shadows; sky light
  and block light (warm, `blockLight`), emission, night vision, distance fog and a faint sky reflection. Caustics while the camera is underwater.
  The sky's light on blocks is halved in full sun (`SUN_SHADOW_SKY`, `surfaceSkyLight` in `lib/sky.glsl`; at noon sun : shadow about 5 : 1
  instead of 3 : 1), unchanged at night, under rain and toward dusk, as the sun's key light fades. The sun's direct light on blocks is
  1.5 times the sky model's (`SUN_SURFACE_GAIN` in `lib/sky.glsl`); the day's exposure sits at its upper limit, so it shows on screen (sky, clouds,
  air, water and moonlight unchanged).
- `rescale.fsh`: back from screen terms to light; the clouds (below).
- `volume.fsh` (half resolution): the air's in-scattering of the key light, shadowed, up to the water surface.
- `reflect.fsh`: the screen-space reflection of the water (colortex6), a pass of its own because it runs faster outside the scene pass. At half
  resolution (the first water pixel of each 2 × 2) with 24 steps instead of 40, weighted; `scene.fsh` reads it with a tent filter.
- `scene.fsh`: sun, moon and stars onto the sky; water (below); the medium the camera is in (water, lava, powder snow); the air's volume.
- `exposure.fsh`: a 16 × 12 sample histogram of log luminance, weighted to the centre, the mean of its brightest fifth, adapted over about a second.
- bloom: six levels down, five up. The first level gives glowing texels eight times their light (`colortex15` from `deferred`), evened out against the
  exposure to the power 0.75, so a lamp's halo looks alike by day and by night. The levels' alpha carries the local log luminance.
- `final.fsh`: bloom, local exposure (a quarter of the difference to the metered level evened out, half in the Nether and the End), contrast 1.15 and
  saturation 1.05, mid grey for the adapted luminance, the tone curve (overworld: peak / (0.99726 peak + 1.36752) with the hue kept and bright colours
  drawn to white; Nether and End: a gentler filmic curve), display gamma, dither.

Terrain packs only when the deferred step ran in the previous frame (`VibrantVisuals.packReady`). Needs the RGBA16F world target (`WorldHdr`), which
Pure Metal swaps in whenever the shader passes run (`ShaderPasses.enabled()`, which includes Vibrant Visuals); without it Vibrant Visuals stays off.

## Shadows

`shadowtex0` is one of two 4096² R32F maps (a 1/16 block texel spans 1.33 map texels, enough for "pixel" shadows). `pm_vv_shadow`
(`vibrantvisuals.inc.m`) traces them from Pure Metal's voxel volume. The light space is our own (`VibrantVisualsShadow`): the light turns in the
east-west plane, stepped 1440 times a day; the origin follows the camera's 2-block cell, moved onto the texel grid so texels stay put on the world.
A texel holds the light-space z of the first solid voxel or player box its ray meets (or -1e30). The receivers (`lib/shadow.glsl`) test the centre of
their 1/16 block texel, take the majority of four reads (no shimmering edges) and fade the map out over its last 8 blocks.
`VibrantVisualsShadow.Schedule` plans each frame (run by `MetalVibrantVisuals.shadowPass`):
- A new light step or a move of the voxel window is traced into the back map in 8 row slices (a whole 4096 trace is about 12 ms GPU). Meanwhile the
  receivers keep the front's light space (`vvShadow*` uniforms), then the maps swap.
- A cell change: the back is made from the front at once (each texel reused at its whole-texel offset, its depth moved to the new origin, the strip
  coming into view traced) and the maps swap.
- Volume changes (block updates, chunks loading and unloading, `MetalVoxels.drainDirty`) are patched into the front over their rects only; a running
  job gets them at its swap. More than 128 boxes, or rects over one slice of texels, fall back to a job.
- Players are boxes (`VibrantVisualsPlayers`: head, body, arms, legs, posed). Each frame the front is patched over this and last frame's box rects.

Switch: `-Dpuremetal.vibrantVisualsShadows=false`. Limits: leaves cast full-block shadows (dirt path and farmland trace as their exact 15/16 box);
plants and other entities cast none; overworld only; casters further than ±128 blocks are missing.

## Materials and glow

The game draws terrain without block ids, so `VibrantVisualsMaterials` builds a grid with one byte per block atlas texel: the class of the sprite from
`materials.txt`. Lines are `<id> <name>: <pattern> ...`, a pattern a block id with `*` for any run of characters and optionally
`[property=value,value;property=value]`; the first matching line wins. Every quad of every block state votes; a sprite keeps a glowing class
(20 and up) only when every state drawing it has one (a furnace's top is shared by the lit and the unlit furnace). The G-buffer fragment reads the
grid at the atlas coordinate (`in.pmVvMat`, fragment buffers 25/26, `pm_vv_bind_materials`).

`lib/material.glsl` gives each class its roughness, light through it and emission; glowing classes pick their glowing texels by colour (the flame,
not the stick). Rails are metal (class 15) and never glow, powered or not. Lit redstone lamps are a lamp (22) like glowstone. Lanterns (25) glow
a quarter weaker than other lights and less orange; lit candles (31) glow only at their brightest texels (the wick, the
wax around it) at a third of a torch; glow berries (32) are their own class with a whiter glow (`glowWhite`). Terrain has no metallic
look: every block is a dielectric (copper, iron, gold would turn black indoors). Blocks no line names are plain (class 0).

## Water

Between the deferred step and composite, translucent terrain draws through its water mark variant (`WaterMarkPatch`, non-discarding): the water
keeps its depth, writes color 0 and marks depth, sky light, block light, face and flowing into a sideband buffer, plus the vanilla water texture at
that fragment: the texel's brightness and its relief (brightness as height, 0.05 blocks per unit, its slope across the sprite's neighbouring
texels read from the block atlas, so it animates with the game's own frames; carried into world space through the screen derivatives of position
and atlas coordinate). `pm_vv_water_resolve` writes the nearest mark per pixel into `pmWater`. `water.fsh` keeps only marks in front of the opaque
depth (so water behind walls does not show through glass, portals or clouds) and tilts every face's normal by that relief (still water: slopes of
about 0.05), faded out while a texel shrinks from one to two pixels, so far water is a calm mirror and the sun glints in single texels. The sides
of water (waterfalls, the edges of streams) also show the vanilla texture itself in the default water colour (0x3F76E4) at 0.42 opacity, lit
like a block face. `scene.fsh` then draws water from above as: caustics on the floor (a net of one-texel lines where the cells of a slowly
moving Voronoi net meet, brighter at corners, 64 frames of 0.09 s; the floor keeps about 0.35 of the direct light on average, up to 3.1 on the
lines), absorption and scattering along the path below the surface (coloured as at least about 1.5 blocks deep, `WATER_MIN_DEPTH`, so
shallow and flowing water stays blue), the key light's highlight (shadowed),
the sky reflected (or the screen, 40 step screen-space reflection), Fresnel; from below with total internal reflection and the underwater fog.
Switch: `-Dpuremetal.vibrantVisualsWater=false`. Limits:
- The texture on water sides uses the default water colour, not the biome's.
- A translucent in front of water (stained or tinted glass, ice, portal) is put back as the picture before the water by its coverage: the water shows
  through it, its reflection is not tinted by the glass.
- Reflections show the sky and what is on screen; clouds are not reflected.
- OIT/Fabulous stays vanilla (its variants discard).

## Clouds and moonlight

The game's clouds draw with alpha 1 of 255 (`VibrantVisuals.capture`), so they only lay their depth. `rescale.fsh` finds them by that depth (in the
cloud layer, in front of the opaque depth, on a cloud cell of `cloudTex`), takes the nearest cell face as the normal and lights them itself: sky
ambient, the key light wrapped and scattered forward through the cells, faded into the sky. They hide the sun, moon and stars behind them. `cloudTime`
wraps as vanilla's scroll (gameTime mod 102400). Clouds also shade the ground: 60 % of the key light reaches it under a cell. Limits: clouds behind glass are not drawn; a 256 wide
cloud texture is assumed.

The moon's key light is cold white at three times its lux, so it lights and shadows like a weak sun; no glow or haze around the moon.

## Not implemented

Left out or kept simple: screen-space reflections on terrain (water only); the sky probe (water reflects the analytic sky, no clouds);
biome-specific grades and skies; the dusk exposure floor; bark and log ends as separate materials; roughness per sprite relative to its own texels
(absolute brightness instead); glowing mob eyes. The glow's local-exposure compensation is left out (the global one is kept).

## Known gaps

1. Distant Horizons: not supported with Vibrant Visuals yet; Pure Metal's own Distant Horizons LOD shading stays off under it.
2. Entities, block entities and the held item are forward (vanilla colors).
3. Vanilla vignette and underwater overlay are not suppressed.
4. Nether, End and NeoForge have had less testing in game; MetalFX temporal together with Vibrant Visuals is not tested.
5. Not checked: `minecraft:core/block` models drawn with a rotated pose would get a wrong face (it comes from the derivatives of the unrotated position).
