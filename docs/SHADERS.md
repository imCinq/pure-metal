# Shaders: design

Status: design v3, 2026-12-03. Merges the design reviews and research
of the reference repo github.com/GaelQuinta/minecraft-metal-shaders (ideas, parameters and documented pitfalls only; none of
its code is copied; every shader here is written for Pure Metal). Target release 1.0.0. Setting: Visuals > Shaders
(Off/Low/Medium/High, default Off).

## Goal and bar

The look of top shader packs (Complementary/BSL class): real sun shadows, warm sunlight with cool sky fill, water with
reflections, volumetric clouds, a real sky, color grading, plus AO, glow, haze and light shafts. Bar: "must be perfect".
No shimmer, crawling noise, halos, banding, ghosting, light leaks, acne or peter-panning; correct in every dimension,
weather and time of day; stable at every Render Scale and with MetalFX Temporal; Off is byte-identical to today with zero
cost. The old "textures and colors stay vanilla" tooltip is dropped; the final tooltip is written from what ships.

## 1.2.0 work in progress

With Shader Shadows enabled, High and Ultra add a thin wet film and impact rings to exposed full-block tops.
The sun pass traces short screen-space reflections against opaque depth and color before relighting.
High uses six steps at 1/6 width and height, Ultra eleven at 1/4. The film fades toward fog-colored sky
at screen edges and for distant or uncertain hits. Offscreen objects cannot appear. Falling rain stays vanilla.

VoxelFeed checks the biome and both motion-blocking heights at the surface. Bit 15 of the R16 height
texture marks a rain-exposed column. All shadow readers mask it. Rain onset refreshes loaded columns
within the normal upload budget. The film softens inward near cover and around block lights. The full
resolution pass checks the exact receiving height again to keep covered ground and walls dry.

Run the sun test with `PM_SUN_RAIN_ONLY=1` for both tiers on Metal 3 and 4. Check dry-column isolation,
roof cover, reflection of colored geometry, emissive lighting and animated rings. Further in-game checks
include biome edges, rain onset during chunk loading and camera motion with MetalFX Temporal.

### Colored Block Lighting

Vanilla and Sodium share `shadersColoredLight` (0 to 100, default 60). Zero disables the effect.
It requires Shader Shadows on High or Ultra. Other presets retain the saved value without applying it.
High uses a 24-block cube with shorter light reach and 68% intensity. Ultra uses a 32-block cube.
The relight fades out at 8.5 and 11 blocks respectively. This is purely visual and leaves game light levels alone.

ColoredLight scans loaded sections near the camera on movement or a nearby edit. It floods RGB through
open cells, stopping at solid blocks. Each step reduces the peak by 55 on High or 32 on Ultra and scales
the other channels proportionally to preserve hue. Each channel keeps its strongest contribution.
Above 60%, the slider adds color contrast with a zero weighted brightness change, limited by available
channel headroom. The original brightness ramp stays linear. Named emitters have
a palette, other emitting blocks use warm light, and selected ores get weaker light and a saturation mask
for the vein highlights. MetalVoxels uploads stacked XY slices using the existing staging ring. The sun
relight samples the layer outside the surface and reads the material marker inside. Packed block light merges levels 14 and 15,
so grid alpha marks non-emitting solid receivers (64) and ores (255). This keeps walls beside lava tinted while the lava
itself retains its own color. Only RGB propagates between cells. Sky light reduces the
effect in daylight. The grid approximates partial blocks and uses no resource-pack color data.

## Cost bench

On the target M5, keep Minecraft focused and windowed on a 2x Retina display. Loom requests a 1470 x 923 point window and the benchmark checks for a
2940 x 1846 framebuffer at 100% render scale. Use a fresh run identifier each time. Each launch has its own game directory and world under
`build/shader-bench/`, so the usual saves and settings are untouched.

```sh
./gradlew runClient -Psodium -PpassTiming -Pdebug -Pmetal4=true -PshaderBenchRun=A1 \
  -PjvmExtra="-Dpuremetal.bench.shaders=true -Dpuremetal.generationFpsCap=false -Dpuremetal.hdrHighlights=false -Dpuremetal.batterySaver=false"
```

The client opens a lake scene at XYZ 67.7 / 73 / 16.9, yaw 0, pitch 8, on seed `-4585436526842142596` with 12 chunks of render distance. It holds
clear weather, golden hour (11902) or noon (6000), and a fixed animation phase for clouds and water. VSync and the AFK cap are disabled. After a
30-second prewarm, each condition settles for at least 3 seconds and 45 frames, then records for 8 seconds. The five default presets and five Medium
toggle conditions run twice at each time of day, in counterbalanced order. The toggle comparison starts with all four effects enabled, since default
Medium has Glow and Light Shafts off. Expect about 8 minutes after world load. The client writes `shader-cost.json` and `shader-cost.md` before exiting.

Each row reports median, p95 and max in GPU milliseconds per rendered submission. Repeated executions of the same label, such as the SSR pyramid,
are summed within each submission. `Shaders total` is the sum of attributed shader render passes. `Frame GPU` measures the whole render submission,
including work outside those passes. Pass timing splits encoders and can change GPU overlap and load/store cost. Use the same timing mode for both
builds and read the measured delta together with repeat noise. The lake view measures surface water. The separately labelled underwater resolve runs
when the camera is submerged.

```sh
python3 -I tools/bench.py shader-compare build/shader-bench/A1/shader-cost.json build/shader-bench/B1/shader-cost.json
```

For a revision comparison, launch the same command with run IDs in order A1, B1, A2, B2, switching builds between runs, and pass the four JSON
files to `shader-compare` in that order. Negative deltas mean lower GPU time on B. `~` means the delta falls inside the observed repeat spread.

## Presets

Shaders.quality(): 1 Medium, 2 High, 3 Ultra. Each toggle stays On/Off; the preset picks its quality. GPU cost at 2940 x 1846 (offline tests, ms).

| Feature | Medium | High | Ultra |
|---|---|---|---|
| Sun shadows | quarter res, 12 taps, 2 passes | half res, 12 taps, 2 passes | half res, 16 taps, 2 passes |
| AO | standard | high | high |
| Clouds | quarter res trace, 48 steps, 4 light steps, reach 300 | half res trace, 48 steps, 4 light steps, reach 300 | half res trace, 64 steps, 6 light steps, reach 400 |
| Water reflections | sky and clouds | + screen space, march from 2x2 cells | + screen space, full resolution march |

Since 2026-12-22 the march uses a 9 level pyramid and starts three levels up: the whole Ultra water pass costs about 15 % less at a flat view and 20 to 25 % less looking down (offline); about 0.1 % of the pixels differ, inside ripples. Fewer steps where the reflection is weak saved nothing and broke wall contacts.

The screen space march takes up to 48 Hi-Z steps (was 96; in game at the golden lake on Ultra this saved about 3 to 4 ms for a very small difference the owner accepted, 2026-12-06). Ray length (96 to 64 blocks) and bisection (5 to 3) measured no gain. `-Dpuremetal.shadersDebug=ssr` makes the isolate key cycle 48, 64 and the old 96 steps.
| Light shafts | 8 taps | 8 taps | 12 taps |
| Cost: sun passes | 2.8 | 4.6 | 5.2 |
| Cost: clouds | 1.55 | 2.25 | 2.5 to 2.6 |
| Cost: water | 1.9 | 5.6 to 5.8 | 5.8 to 5.9 |

Notes: the High SSR is a coarser march of the same Hi-Z, not a half resolution render with an upsample (the water shade runs inside the world pass), so nothing is
upsampled and there are no halos or leaks; it finds about 84 % of Ultra's hits and saves only about 4 % of the water cost. Before the tiers existed, Medium and
Ultra were today's Medium and old High.

## Frame order

| Step | When | What |
|---|---|---|
| P0 | opaque draws | Patched opaque terrain writes packed (sky light, block light) into the world target's alpha |
| P1 | after opaque, before translucent (pass segment; OIT: real boundary) | normals, Hi-Z, voxel shadows + contact shadows + filter, GTAO, volumetric clouds, fused apply: relight + foliage scatter + AO + clouds, analytic sky on sky pixels; saves a linear P1 snapshot; alpha restored to 1 |
| T | translucent terrain (classic or OIT) | patched translucent terrain writes the nearest water surface depth into a sideband buffer (atomic max, no extra attachment) |
| P1.5 | after translucent terrain, before particles/weather (classic: existing executeTranslucentAfterTerrain hook; OIT: after resolve) | water: wave normals, Beer-Lambert absorption of the seabed, Hi-Z SSR against the P1 snapshot, sky/cloud fallback, Fresnel, sun glint |
| | particles, clouds (vanilla only when ours are off), weather, world border | unchanged |
| P2a | before render3dHud (existing Temporal prepare hook) | aerial haze, sky glow, light shafts (sun visibility volume + cloud transmittance); Temporal prepare combines the shader reactive mask |
| | hand | unchanged |
| P2b | after the hand, before upscale and vanilla post effects | bloom, filmic tone curve, white balance, grading, dither; HDR highlight weight from pre-tonemap luminance |
| P3 | HdrHighlights.endWorld (after upscale) | HDR mask uses scene brightness including bloom, with the resolved image controlling upscaled edges |

Any hook that does not run turns its features off and logs once. Off: no hook does anything, nothing is allocated.

## World target precision

With Shaders on, the world renders into an RGBA16F target (Render Scale's target swap, used at 100 % too), so relight and
sun can exceed 1.0 without clipping and gradients do not band. P2b tone-maps into the 8-bit main target with triangular
dither, once. Phase 1 verifies the swap path works at 100 % scale with Temporal, Spatial, Native AA and HDR Highlights.

Phase 1 as built (off by default; nothing exists or runs with the switch off): the main target is RGBA8_UNORM (not sRGB, no encoding
anywhere: vanilla shaders write display-referred values), so the RGBA16F texture holds the same quantity and P2b only clamps and dithers.
WorldHdr exchanges only the main target's color texture for a color-only RGBA16F one (on top of Render Scale's size swap when that is
active, and alone at 100 %), pipelines draw into it through an RGBA16F state variant built on first use, and one resolve pass right
after the hand (GameRenderer.render, after renderLevel and before the screenshot check, the outline blit and the vanilla post effects)
writes the 8-bit texture back, so everything after it (post effects, Render Scale upscale, MetalFX Spatial and Temporal, HDR Highlights,
the HUD) sees the same textures as with Shaders Off. MetalFX Temporal is built against the 8-bit texture (pm_temporal_prepare_spec) while
its reactive mask is still read from the 16F alpha. Where something cannot take 16F the target turns itself off with one log line.
Known difference: blending is unclamped in 16F, so overbright pixels blend from their true value instead of from 1.0.

## Pass segment (P1, classic transparency) and the OIT boundary

Built in phase 0 (commits e1e78d5 + 166cfbf): MetalRenderPass ends the native encoder through the normal close path, runs
native work, reopens with Load and replays its own recorded state (debug groups, pipeline incl. depth-stencil, cull, fill,
depth bias, stencil ref; viewport; scissor; vertex/index buffers; push constants; all uniforms rebound). The hook is at the
head of executeClassicTransparency. Native test proves byte-identical output.

OIT (Improved Transparency): the hook is the HEAD of `LevelRenderer.executeOit` (mixin, `require = 0`), which runs the probe as a
standalone native step against the main target's depth, no segment. Verified in the 26.3 bytecode of `LevelRenderer.renderLevel`:
the solid pass is created, `executeSolid` runs in it, and (with OIT) `executeClassicTransparency` is skipped; the pass is then closed
(`RenderPass.close`) and only afterwards is `executeOit` called. Inside `executeOit` the first statements only read state, and the
first encoded work (`executeOitWaterMask`, then the OIT stage passes) comes after the head. So at the head every opaque draw is
done and no translucent draw has happened. Success log (once): "shaders segment active (WxH) (OIT)".

## Cost notes (phase 1)

- The resolve is folded into the first draw of the next pass that loads the target (the upscale/final draw) through the existing
  backdrop mechanism, so no extra encoder or 16F load/store round trip is paid; it falls back to its own pass (DontCare load on the
  8-bit destination) when folding is not possible. A folded resolve equals the own-pass result (native test, bit-identical).
- `keepDepth` false (no temporal upscaling and no vanilla post effects after the world): the parked world pass stores depth as DontCare.

## Light data (P0)

Vanilla and Sodium terrain shaders sample the lightmap in the vertex stage and bake sky light, block light, face shade, vanilla
AO and fog into the color. Relighting needs the two light values per pixel:
- Patch the GLSL of minecraft:core/terrain, minecraft:core/block and sodium:blocks/block_layer_opaque through the existing
  ShaderSource hook (as LodTextureRepeat does) to pass the light coordinate as a flat varying and, in the opaque fragment
  stage after the cutout discard, write alpha = packed value: bit 7 = 0, 4 bits sky (0..15), 3 bits block (0..7, 7 = emissive).
  Alpha >= 128/255 (sky, entities, anything unpatched) means "no light data": relight treats it neutrally and estimates sky
  exposure from the voxel column above.
- Fast Terrain's proof accepts this exact own patch (as it does the LOD patch) so relaxed math stays on.
- Alpha is free during opaque draws (no blending; reactive clear happens at translucent start; P1 restores 1.0). Phase 2
  verifies nothing reads opaque alpha before P1.

Phase 2 as built:
- The varying is smooth (perspective correct), not flat: smooth lighting gives each corner its own light and the baked vertex color is
  interpolated, so the pixel's light must be the interpolated one. Light = sky, block as floats 0..15 from UV2 / 16 (Sodium: tex light coord * 16).
- Packing is gated by a specialization constant (id 78, default false), so the stock pipeline state is unchanged. The packing variant is built
  lazily on a worker when Shaders is on and chosen per draw only for passes that render into the world color (window from executeSolid HEAD to P1).
- block3 = 7 (emissive) from light 14.5 in solid programs and 13.5 in cutout ones (torches emit 14), else min(6, (block * 6 + 6) / 13); else decoded
  block = (block3 * 13 + 3) / 6. With 7 the sky bits hold round(sky * 7 / 15) (sky error 1 there) and, lowest, 1 for block light over 14.75: decoded block = 15 or 14.
  Ground next to a source averages its corners to 14 at most and must not get the bloom boost of a source (it burned out white around fires).
  P1 restores emissive pixels to alpha 254/255 and bloom boosts only those, so later draws over them (mobs, particles) do not glow.
- Every fragment after the cutout discard is packed whatever its alpha (see limitation 2 below).
- P1 is a render pass with framebuffer fetch (the world color has no shader write usage): color 0 world (alpha write only), color 1 private RG8Uint
  light texture (R sky, G block, 255/255 = no data). Packed = depth > 0 and alpha < 0.5 (vanilla clears the world color alpha to 0, so sky has alpha 0).
  The pass restores alpha to 1.0. -Dpuremetal.shadersDebug=light paints the decoded light (sky blue, block orange, no data magenta).
- Known limitations (only the alpha channel of the world color is affected; nothing after P1 reads it in a way that changes the image, see the audit):
  1. P1 treats every pixel with depth > 0 and alpha < 0.5 as packed. An entity (or other non-terrain) texel with alpha in [0.1, 0.5) drawn in the
     solid pass (possible with resource packs) is decoded as light data (wrong light value for that pixel) and its alpha is set to 1.0. The terrain
     light patch never produces such alpha itself.
  2. Every terrain fragment that survives the cutout test is packed whatever its own alpha is (mipmapped cutout textures have averaged alpha in
     [cutoff, 1) at a distance, and those pixels need light data too). A solid-layer fragment whose alpha was below 1 therefore ends with alpha
     1.0 after P1 instead of its own value; only the alpha channel differs from stock.
  An exact fix would need a marker outside the color alpha, for example a stencil bit written by the pack variant (needs a depth-stencil format on the
  world passes, a bandwidth and memory cost on every frame with Shaders on) or a second color attachment (a full extra target write per opaque draw);
  not implemented. Revisit if a relight artifact shows up on such pixels.
- Reader audit: nothing reads opaque alpha before P1. The temporal alpha clear (pm_temporal_mark_opaque) runs after translucent terrain and is skipped under OIT.

## Relight model (P1 apply, linear)

- Gate every sun/sky change by sky exposure (sky light) and by (1 - vanilla fog factor); sky light 0 gives no direct sun at
  all (no leaks into sealed rooms and caves).
- Partially undo vanilla's axis face shade (top 1.0, N/S 0.8, E/W 0.6, bottom 0.5; ~80 %, weighted by sky exposure) and apply
  hemisphere sky ambient (cooler, desaturated) + shadow x max(N.L, 0) x sun color (sun ~4-5x sky fill), so walls facing a
  sunrise glow instead of double-darkening.
- Keep block light warm and intact where it exceeds sky light: torches stay amber inside cool blue shadows.
- Foliage (voxel class leaves): wrapped diffuse plus forward scatter when backlit (pow(sat(dot(V, L)), 4) x shadow).
- Sun path tilt 30 degrees (noon shadows are not straight down); sun elevation clamped >= 2 degrees for tracing; shadows fade
  over elevation -3..+5 degrees; at night soft moon shadows with a ~0.75 floor and cool tint.
- Independent of the Brightness (gamma) option (it only enters the old light luma of the ratio), so the look stays the same from Moody to Bright.

## Sun shadows: voxel ray tracing

Shadow maps need the world drawn again from the sun including camera-culled chunks (deep Sodium integration, what Iris and
the reference repo do with their own renderer); voxels give block-exact, camera-independent, renderer-independent shadows.
- Volume: 256 x 384 x 256 (full Overworld height, no vertical wrap), 1 byte per block = 24 MB, X/Z toroidal wrapped on 16-block
  chunk boundaries (walking inside a chunk uploads nothing; crossing uploads one strip). Unloaded or evicted chunks are
  explicitly zeroed and flagged unknown. Native 3D texture support and a batched upload path are added (pm_texture_create
  has no 3D yet).
- Shape IDs from day 1: 0 empty (air, plants, glass, water), 1 full cube, 2 leaves (world-locked procedural hash mask for
  dappled light), 3..10 bottom height slabs (carpet, snow layers, slab, path, farmland), 11 top slab, 12..27 stairs (two
  boxes), 28..63 doors, trapdoors, fences, walls, chests and other block entities with block states. DDA only intersects boxes
  for id >= 3.
- Coarse grid: 32 x 48 x 32 occupancy of 8x8x8 cells for empty-space skipping (traces 160+ blocks cheaply).
- Far fallback: 2D heightmap (512 x 512, from MOTION_BLOCKING_NO_LEAVES of loaded chunks) for long low-sun shadows and hills
  beyond the volume, with a defined handoff before Distant Horizons LODs.
- Feed: section snapshots taken on the client thread with revisions; classification on a worker; bounded uploads on the
  render thread (budget ~300 us/frame, burst after teleport); stale jobs rejected after edits, unloads, teleports; block
  updates applied the same frame.
- Trace: half resolution, camera-relative integer voxel + fractional coordinates (no precision loss at large coordinates),
  receiver bias ~0.015 along the normal + ~0.005 toward the sun, deterministic DDA tie rules, unlit/back-facing receivers
  skipped. Output visibility + blocker distance.
- Soft penumbra: edge-stopping A-trous (2 passes; depth, normal, sky light weights), radius from blocker distance x sun
  angular size (contact hardening), joint-bilateral upsample.
- Entities and fine detail: screen-space contact shadows (short depth-buffer march toward the sun). Off-screen entity casters
  are not covered (documented limitation).
- Cloud shadows: separate 256 x 256 map over 1024 blocks from the cloud density, strength 0.8, faded below 10 degrees sun.

### Phase 3 as built (differences from the design above)

Code: visual/voxel/ (VoxelMath, VoxelShapes, VoxelWindow, HeightWindow, VoxelFeed, VoxelDebug), backend/MetalVoxels.java, native pm_texture3d_create /
pm_copy_buffer_to_texture3d_batch / pm_shaders_voxel_debug. Active only at Medium and High (-Dpuremetal.shadersVoxels=false forces it off); Off and Low allocate
nothing and run one volatile read per frame. Tests: tools/test_shaders_voxel.m (Metal 3 and 4, debug layer), tools/TestVoxelVolume.java.
- Texture layout is (x, z, y) = 256 x 256 x 384, so a PalettedContainer section (index y * 256 + z * 16 + x) and a whole column (16 x 16 x 384, 98304 bytes)
  are each one contiguous upload box. Toroidal slot = (cx & 15) | ((cz & 15) << 4), window = chunks [center - 8, center + 7].
- Height: the volume's first layer is the level's min Y for worlds up to 384 tall; taller worlds follow the camera on whole sections (VoxelMath.volumeMinY).
- Uploads: a ring of 4 staging slots x 2 MB (each tagged with the submit that uses it, reused once MetalNative.completed passes it), one blit encoder
  pass per frame, copies flushed in order on any region conflict. Budget 300 us per frame, 1.5 ms during a 150 frame burst (teleport, dimension change),
  at most 24 jobs in flight. Unknown columns are zeroed from a 128 KB zero buffer.
- Coarse grid is built on the worker from each section (VoxelMath.coarseOfSection, an OR over the 512 voxels of a cell); heightmap is the vanilla
  MOTION_BLOCKING_NO_LEAVES height minus the volume's first layer, read on the client thread (R16Uint, 32 x 32 chunk window).
- Shape table as built (id: meaning). 0 empty: air, invisible, liquids, no collision, glass, ice, slime, honey, panes (tinted glass is 1).
  1 full opaque cube. 2 leaves. 3..10 bottom box of (id - 2) eighths of a block (carpet 3, snow layers, half slab 6, path and farmland 9 or 10).
  11 top slab. 12..25 bottom stairs: bottom half plus an upper quadrant mask q in 1..14 (id = 11 + q). 28..41 inverted stairs (id = 27 + q).
  42..57 pillar (post 6..10 wide, full height) plus arms (id = 42 + mask, bit 0 +x, 1 -x, 2 +z, 3 -z): fences, walls, panes of other kinds, bars.
  58..61 side panel 4/16 thick on -x, +x, -z, +z (doors, trapdoors on the side, ladders and similar). 62 small 8 x 8 x 8 object (chests and other
  small solids). 26, 27 and 63 are unused. Up to 3 boxes per id in 1/16 units (VoxelShapes.boxTable()). Classification uses the collision shape.
- Threading: hooks on the client thread take a PalettedContainer.copy() snapshot; ONE daemon worker "Pure Metal voxels" (utility QoS) classifies with a
  worker-confined cache and immutable block state data only; results return through queues in order; all window state and GL-side objects live on
  the render thread; stale results are rejected by epoch, slot owner and revision (section revisions for edits).
- Hooks (optional mixins, require 0, gated on VoxelFeed.running()): ClientChunkCache.replaceWithPacketData RETURN (load), ClientChunkCache.drop HEAD
  (unload), LevelChunk.setBlockState RETURN when the old state is non-null (every block change path, including server updates and local prediction).
- Debug views: -Dpuremetal.shadersDebug=voxels (shaded by class and a fixed sun) and =voxeldiff (green agrees within one block, red volume nearer,
  blue volume farther, yellow volume empty where depth has geometry, magenta unknown column), a DDA over the coarse grid then the volume up to 256 blocks.
- Camera for position reconstruction: renderLevel uploads projection * bobHurt * bobView * nausea (plus Temporal jitter) and draws with clip = uploaded * viewRotation * (world - camera). Bobbing has a translation, so the eye of the image is not the origin of the view frame. ShaderPasses.effectiveViewProjection() (uploaded * viewRotation) with cameraPosition() is the only camera data passes may use (two unprojected points per pixel give the ray; the depth gives the position). Tested offline with a bob, nausea and jitter stack (EffectiveCamera).
- F3: "voxels: N/256 cols, X up/s, backlog B, T ms" in the Shaders line at Medium and High.
- Memory: about 25.2 MB volume + 0.05 MB coarse + 0.5 MB heightmap + 8 MB staging + 0.1 MB zero buffer = 33.9 MB native, plus pooled snapshots on the Java heap.
- Not verified without the game: debug view alignment (projection and view rotation sign conventions are derived from the backend's y flip), live
  toggle, worker behavior under real load, mixin application with Sodium and NeoForge.

### Phase 4 as built (differences from the design above), reworked in phase 4b

Phase 4d changes: the heightmap ray limit is independent of the voxel top (separate caps), plants average two traces and ignore wall pixels beside them, no fog skip in the trace, contact opacity no longer feeds the blocker distance, attributed pass timing handles missing starts. The sun library is compiled with fast math (set PM_SUN_SAFE in the environment to compare; the garbage-input test stays identical). Exposure gain is weighed over ground (35%) and a sun facing wall (65%), capped at 1.25, with a soft knee above 1.0 before the face shade is undone. Look constants: sun high {1.00, 0.86, 0.62}, ambient high {0.80, 0.96, 1.22} x 0.42, bounce 0.16. Offline benchmark (tools/test_shaders_sun.m PM_SUN_BIG=1) uses a realistic scene (ground at volume y 128, real top, varied light, leaf coverage, shapes, entities).

Code: visual/SunModel.java (direction, colors, ambient, fades), visual/SunPass.java (native parameter block, 2352 bytes, plus the CPU light table),
visual/LeafMasks.java (leaf texture bitmasks), mixin/SkyRendererTiltMixin.java (sun, moon and star tilt), ShaderPasses.captureFrame / prepareSun, native
pm_shaders_sun_pass in puremetal.m (trace, one or two filter passes, relight). Medium and High only (Shaders.shadows() is false at Off and Low: no capture, no
native call, the sky mixin reads one flag and Shaders.shadows(), so Off and Low never tilt). Overworld only. Tests: tools/test_shaders_sun.m (Metal 3 and 4, debug layer), tools/TestSunModel.java.
- Tilt 30 degrees by default (-Dpuremetal.sunTilt=0 removes it). The sky mixin applies the same rotation about world X before vanilla's turn about Y, so the sprites
  stand at (-sin a, cos a cos t, cos a sin t), exactly the traced direction. Not verifiable offline: whether the injection point applies in the game.
- Normals (item 4): the light attachment has NO spare bits (flag + 4 sky + 3 block fill the alpha), so no face id is carried. The depth normal is made stable
  instead: it only picks one of six axis faces (largest component of the smaller-step difference normal), then the voxel one step behind the surface along that
  axis decides: empty means a plant or cross model (face id 6, up normal), a leaf id marks foliage. No snap threshold, no ndl > 0 hard test on a noisy normal; a
  wrong face needs a tilted depth difference across a corner, and then the ratio falls back to the neighbors' agreeing face in the plane-matched upsample.
- Trace (half or quarter resolution, one MRT pass: visibility, blocker distance, face, flags; plane coordinate and view depth in an RG16F target): the shared voxel
  trace with the leaf texture mask tested on the entry and exit planes of every leaf voxel (flat cutout, world locked; visibility floor 0.15 for the leaf alone), the first opaque leaf texel is only recorded and the trace goes on: a solid block or the heightmap further along the ray still gives full shadow, the leaf floor applies
  only when every blocker is foliage; then the heightmap beyond the volume (a ray starting above SunPass.heightTop, now the volume top 384, exits at once). Unknown columns are empty and flagged, never a hard switch. Contact shadows: 8 depth steps
  over 1 block toward the sun, soft (penetration smoothstep), faded out between 16 and 24 blocks, strength 0.85, no binary drop.
- Penumbra and filter: radius from the blocker distance (world units) x tangent 0.033 x pixels per unit / distance, clamped to 0.5..12 half resolution pixels (24 full
  pixels at any resolution divisor), a golden angle disc rotated once per pass and weighted by plane distance, face and sky light. Medium and High use
  12 taps at quarter and half resolution respectively, Ultra 16 taps at half resolution, all in two passes. With a single pass the soft edge of
  a leaf shadow shook as the camera moved (issue #46). The second pass costs about 0.16 ms on Medium and 0.5 ms on High at 2560x1440.
  Ground seen at a low angle traces four pixel rows per texel, and a leaf shadow takes their mean: a texel covers over a block of ground at 20 blocks, and with a
  single ray a gap of light between two trees came and went as the camera moved. Leaf shadows on the ground use this filtered light at any distance;
  beyond 26 blocks the pixel's own ray still adds the solid blocks in the way, so trunk shadows stay dark in the shade of leaves.
- Moving shadows (2026-12-12). When the four filtered solid texels disagree, sun_refine_edge checks a short voxel ray from the pixel's own unjittered
  block plane. Solid blockers keep a sharp edge at any distance (see below).
  No visibility history. The filter estimates missing lit samples on the bright side of a penumbra and skips offscreen taps. Clamping them to the
  last row had made a shadow crossing the screen edge flip a whole strip at once.
  PM_SUN_SFLICKER_ONLY=1, 17 frames forward and back, percentages of matched pixels changing visibility by more than 0.25 (no jitter / Halton jitter)

  | Preset | Whole hillside view | 72+ blocks | Near ground under trees |
  | --- | --- | --- | --- |
  | Medium | 1.105 / 1.242 to 0.428 / 0.628 | 2.167 / 2.611 to 0.829 / 1.199 | 0.311 / 0.379 to 0.014 / 0.080 |
  | High | 0.839 / 1.255 to 0.393 / 0.563 | 1.730 / 2.747 to 0.812 / 1.136 | 0.140 / 0.219 to 0.057 / 0.120 |

  Trunk foot visibility at most 0.012 (previously 0.017 to 0.069). Absolute mean visibility bias below 0.009 in both views.
  2940 x 1846 sun bench, summed GPU spans including light and AO, two 45-frame runs each in baseline, change, change, baseline order.
  Metal 3 / 4 added time was 0.05 / 0.11 ms on High and 0.09 / 0.09 ms on Medium. Offline only.
- Without projection jitter, the relight also checks equal partial samples and, from 32 blocks, fully shaded cells that can miss a sunlit tread.
  The minimum ray length grows to 14 blocks at 64 blocks of view depth. A clear ray can restore light beyond the brightest tap.
  This sharpens solid canopy edges. No history is stored.
  Edges of solid blocks' shadows always use the pixel's own ray, at any blocker distance (issue #46). They used to fade into the filtered
  shadow for blockers 12 to 15 blocks away, which cut the shadow off along a line and let the far part shimmer. Leaf shadows keep the filtered edge.
  Against 10a8bf3, 17-frame visibility flips (%) for the whole hillside / 72+ blocks / near ground fell from
  0.4279 / 0.8288 / 0.0138 to 0.1622 / 0.4021 / 0.0018 on Medium and from 0.3927 / 0.8115 / 0.0573 to
  0.1617 / 0.4267 / 0.0018 on High. Halton results were unchanged. Offline 2940 x 1846 summed GPU spans, Metal 3 / 4,
  averaged over two 160-frame runs per build with four-frame batches in ABBA then BAAB order, added 0.105 / 0.080 ms
  on Medium and 0.070 / 0.115 ms on High.
- Moving camera shadow flicker (2026-12-12, not applied): a 3 x 3 ring always in the filter (separable tent over max(penumbra, 1 texel) + 1 or + 0.5 texels, same
  face, plane, class, tuft and sky light gates; the disc taps only beyond the ring) did not help. tools/test_shaders_sun.m moving shadow flicker (terraces and tree
  casters, camera forward and back in 0.07 block steps, PM_SUN_SFLICKER_ONLY=1, PM_SUN_SFLICKER_DIAG=1, PM_SUN_SFLICKER_MAP=file.ppm), share of same world point
  flips by more than 0.25 where the exact visibility did not change, 9 frames: Medium 1.16 / 1.36 % (no jitter / Halton) -> 1.32 / 1.44, High 1.04 / 1.55 ->
  0.99 / 1.39, and the contact darkness at trunk feet went 0.070 -> 0.107 (lighter). The flips sit on the far terrace steps: lit or shaded strips thinner than one
  shadow texel within their own plane, so a post filter has no in-plane neighbours to reconstruct from; it is trace sampling (aliasing), not the filter.
- Relight (no lightmap evaluation; a ratio on the framebuffer), phase 4c look: sky ambient up (0.78, 1.0, 1.35) x 0.34 at noon, (0.85, 0.90, 1.35) x 0.24 at golden
  hour (luminance neutral blue tint, the strong blue comes with the phase 6 grading), side 0.85 and down 0.60 of it, warm bounce (1, 0.9, 0.7) x 0.11, sun (1.0, 0.93,
  0.80) x 0.80 at noon to (1.0, 0.55, 0.25) x 0.70 low (blend over 4..40 degrees). Exposure gain k = clamp(1 / (ambient + sun x sin(elevation)), 1, 1.6) multiplies
  sun, ambient and bounce so lit open ground stays near vanilla brightness from about 28 degrees up (0.6 at 16; a sunset is dimmer by design); the lit:shadow ratio is
  about 2.5 to 3. R = (ambient + bounce + sun x vis x max(N.L, 0)) / old light for a lit pixel, with the old light luma and the block light dominance from the CPU table
  (SunPass.buildLut: vanilla's lightmap order from the live inputs: ambient or night vision, sky, block, boss tint, darkness, per channel clamp, gamma mix; indexed by the
  pixel's sky and block level), so the Brightness option only enters the old luma and the relight is independent of it. The vanilla face shade is fully undone under open
  sky; no shoulder. Under a canopy the sky ambient is lifted by (old luma)^-0.4. Foliage and plants: ambient x 1.25, wrap (n.l + 0.5) / 1.5, a yellow green backlit
  scatter and at least 15 % of the wrap term when shadowed (translucency). Sky light 0 returns the input untouched (sealed rooms get no sun, tested); the fog part of the
  color is kept (tested to 0.0002).
- Without jitter, ground lighting keeps the face direction through 32 blocks of view depth and gradually blends from 32 to 64.
  MetalFX Temporal uses the pixel footprint at all distances to stabilize step edges at low render scales.
  At low sun and low input resolution, Medium checks nearby blockers out to 18 blocks even without projection jitter. Narrow vertical
  faces use their own shadow ray at low sun. Medium also checks the ground between plant samples. Moving blades use the same
  shadow trace as their sampled neighbors, including blockers beyond 32 blocks.
  The moving and jittered grass cases in `PM_SUN_JFLICKER_ONLY` measure both individual luminance changes and the worst matching 4×4 patch.
- Plants (cross models, face 6) take one visibility per block, traced from the block's base centre: both shadow passes use the same
  0.0005 block plane tolerance to distinguish blades from solid faces. The moving camera test counts brightness jumps on matching
  blade pixels separately with wind disabled. Plants are excluded from the contact march as receiver and as caster (only entities cast contact shadows). Contact shadows: 0.5 block long, strength 0.5, stored per texel and
  multiplied in by the relight AFTER the filter (never in the filtered visibility, which doubled the edge). A relight pixel whose nearest shadow texel is a plant on the same
  depth uses that texel directly.
- Leaf stability: leaf coverage is a texture texel close up and the average of an aligned 2x2 or 4x4 block of texels when the footprint of a shadow texel plus the
  penumbra at the leaf plane spans several texels, accumulated as a transmittance over all leaf planes (visibility = floor + (1 - floor) x transmittance), so distant
  canopies give a stable soft dapple instead of texel noise that shimmers with the camera. Temporal accumulation was not added (see the report): plants and contact, the
  other shimmer sources, are removed first.
- No per pixel binary path switches: the relight takes a fast path only when the shadow texels agree AND lie on the pixel's receiver plane (all four identical: the nearest
  texel is checked; same face and sky with different visibility: all four are checked, bilinear visibility); other pixels blend 4 texels with plane, face and sky weights.
  When no texel is on the pixel's plane (a thin silhouette between quarter resolution texels) the nearest visibility is kept and the face comes from the full resolution
  normal; there is never a retrace.
- Cost (item 6), measured on this Mac at 2940 x 1846, dense synthetic terrain with 400 trees, real packed light in every sample, GPU time per pass, ground top 97:
  Medium (quarter resolution, 12 taps, one filter pass, leaf coverage on) trace 0.92 ms, filter 0.19 ms, relight 1.75 ms, about 2.9 ms. In game Medium measured about 6 ms
  (the first PASS-TIMING lines read as cumulative offsets; the real own times were about trace 2.3, filter 0.2, relight 2.1 ms in Medium): the trace costs 3.5 to 4 times
  the synthetic scene in real worlds, the relight 1.2 to 1.9 times. Cuts made: shadow rays start no higher than the real top of the world seen by the voxel feed
  (VoxelFeed.topY, was 384: -30 % in the synthetic scene), fully fogged pixels are not traced, plant pixels skip the 4 texel blend, leaf transmittance never needs a second
  trace. Not reproducible offline: grass density, tall forests and low sun did not move the synthetic numbers; the next -PpassTiming launch (now with true own times) shows the split.
- GPU timing: -Dpuremetal.passTiming (Gradle -PpassTiming) now logs one PASS-TIMING line per second in gameplay with the GPU time of "sun trace", "sun filter" and
  "sun relight", each as the pass's OWN GPU duration (the exclusive time: end minus the later of its start and the previous pass's end in the command buffer; the plain end-minus-start read as cumulative because vertex work starts while the previous pass still runs) plus frames per second and the total per frame (the sun passes have size-less key names and a reserved tail of the 96 slot table, so resizes cannot push them into "(more passes)"; MetalCommandEncoder drains the native keys once per second when no benchmark runs; before only the benchmark path drained them).
- Leaf masks: 16 x 16 per texture from textures/block/<leaf>.png alpha (above 26 of 255 is opaque), sampled at cell centers, built at first use and rebuilt by a ResourceManagerReloadListener registered on the client's ReloadableResourceManager (every reload: F3+T, pack changes; published
  atomically, no polling; animated strips use the first square frame); vanilla leaves have voxel ids 64..74, any other leaf block keeps id 2 and a generic pattern. The mask lookup uses the plane crossing point, not the voxel center.
- Debug views: -Dpuremetal.shadersDebug=shadow, normals, relight.
- Not verified without the game: the look and the constants (tuned offline), the sky mixin injection, MetalFX Temporal behavior on shadow edges, chunk loading, real
  weather values, cost on real scenes and base M-series GPUs, the OIT standalone path, Sodium and Distant Horizons together, resource packs with other leaf textures.
- The native test harness leaks two small textures in the garbage test on purpose: releasing them there made the next Metal 4 submit of that harness fail (not
  reproduced in engine paths, not diagnosed).
- Plant shadows (phase 4f: grass, flowers and sugar cane casting texture-accurate soft shadows near the camera) were built and reverted (commits 8b2965a, ac37cce, 461d82e,
  reverted in 2ed1423, 8107419, 0bbe9a4): too expensive and they flickered in game. Planned later as a near shadow cascade or with temporal
  accumulation. Plants still have voxel ids 26 and 27 and cast nothing.

## Ambient occlusion

GTAO on the quarter grid (4x4 pixels per texel) on every preset, coverage-aware (nearest depth per 2x2, depth + normal rejection, full-res fallback
at discontinuities), radius 1.25 blocks, thickness heuristic, depth- and normal-aware blur, strength 0.6, never below 60 % of
the pixel (vanilla AO is already baked). Not on sky, emissive (block light 7) or far pixels.

### Phase 5 as built

Code: native only inside pm_shaders_sun_pass (puremetal.m: pm_sh_sun_trace_ao_fs, pm_sh_ao_fs, pm_sh_ao_blur_fs, ao_upsample in the relight; PMAoParams built per frame
from PMSunParams), Java: Shaders.gtao(), SunPass.aoMode (sent in res.w), ShaderPasses.captureFrame. Medium and High while the sun pass runs; -Dpuremetal.shadersAo=false
forces it off (A/B). Off and Low never reach the sun pass, so nothing changes or is allocated there; AO mode 0 allocates no AO target and frees them when AO turns off.
Tests: tools/test_shaders_ao.m (Metal 3 and 4, debug layer, includes the sun test's scene and runner), tools/TestSunModel.java (res.w).
- Grid: the sun texel grid (Medium quarter resolution, High half), not half resolution on Medium: the brief's 0.6 ms Medium budget is not reachable at half resolution
  (GTAO alone measured 0.9 ms there). The downsample runs inside the sun trace (one MRT pass with two more targets: R32Float depth, R8Uint flags): of the four pixels
  h x D + {0, D/2}^2 the nearest is kept unless it lies on the traced pixel's own face plane (within 0.02 + 0.002 w, however steep the depth slope at grazing angles)
  or is nearer by less than min(0.02 + 0.03 w, 0.25) blocks (a world cap: a fence or leaf edge one block before a far floor always wins); then the trace's own
  classification is reused. The depth
  texel stores the view depth w with its low 3 mantissa bits replaced by the pixel index and a "not an occluder" bit, so positions are rebuilt exactly with the camera rule
  (the x, y, w rows of ShaderPasses.effectiveViewProjection solved for the position; no other camera data).
- Normals: the sun trace's stable classification (axis face from the smaller-step depth normal, voxel behind the surface: plant id 26 or empty = plant with an up normal,
  27 = ground cover, leaf ids = leaf). Receivers: terrain with light data and block light below 15 (emissive untouched), caves included.
  Entities, block entities and anything else without light data get no AO of their own (their depth normals are noise and vanilla shades them) but do occlude terrain
  (contact AO under mobs). Plants do not occlude (grass fields would otherwise flicker); plants and leaves receive at half strength. The hand is drawn after P1.
- GTAO: horizon based, cosine weighted (the GTAO slice integral), normalized by the unoccluded integral per slice so open ground is exactly 1. 2 slices, 4 steps per side
  (all presets; High and Ultra ran 3 steps on a half resolution grid before 1.1.x perf work, now the quarter grid with its own downsample pass since the sun runs at
  half resolution there; Medium's downsample stays fused into the quarter grid sun trace), linear step spacing (block scale occluders sit near the radius). Directions and step offsets come from a 3x3 screen pattern (3 rotations x 3 offsets). Nearby rows stagger their radial offsets across columns to reduce bands along horizontal block seams. The stagger fades between projected radii of 40 and 20 AO texels to keep distant posts stable.
  The 3x3 filter expands vertically on nearby walls as the projected radius grows from 24 to 44 AO texels. The full 3x7 filter uses row weights
  1, 2, 3, 3, 3, 2, 1 to balance the three sampling phases when a shallow floor moves between rows. Face, plane and depth checks still exclude
  unrelated surfaces. This adds up to 12 taps on the quarter-resolution grid without changing the AO radius, strength or history.
  Constants: radius 1.25 blocks with the falloff over its outer 25 % (a roof one block away keeps 80 %); radius at most 192 full pixels (below about 8.6 blocks at 2940 x 1846
  the world radius shrinks); a sample must rise above the receiver's tangent plane by 0.03 x distance + 0.0005 x w (no self occlusion on flat ground at any angle);
  thickness: a visible surface within the radius behind an occluder decays the horizon by 0.15 per sample, samples beyond the radius never count. Fade by the radius in AO
  texels, smoothstep 4..8: at 2940 x 1846 Medium is full to about 51 blocks and gone at 103, High full to 103 and gone at 206 (shimmer comes from features smaller than an
  AO texel, so the fade follows the texel size, also at lower Render Scale). A second fade, smoothstep 1..2 on the radius foreshortened along the view (radius in texels
  x |N.V|), removes AO from surfaces seen at a grazing angle where it would span less than two texels: a floor 45 blocks away from eye height (one pixel row there is
  more than half a block deep) kept AO that changed by up to 0.13 at fixed world points under quarter pixel camera motion; with the fade it is stable (0.001).
- Indirect lighting (High and Ultra with AO and readable world color): the quarter-resolution horizon walk picks one facing terrain sample per side of each slice.
  The irradiance estimate uses its pre-relight RGB, the two face cosines, distance falloff and filtered sun visibility. The AO targets grow from R32Uint to
  RG32Uint (8 extra bytes per quarter-grid cell across both textures). The second word holds RGB10. The same surface-aware blur and four closest matching upsample taps
  filter the bounce. Poor matches fade out. There is no history, extra pass or offscreen geometry. Range is limited to the AO radius, fading out at 16 to 32 blocks
  of view depth. The relight shifts a portion of neutral fill toward the reflected hue, so it remains visible on bright receivers. High caps the fill at 0.20. Ultra keeps the same neutral fill cap,
  raises the color component cap to 0.26 and gives the outer horizon samples more weight without extra depth reads. Both scale by occlusion, daylight,
  skylight and the non-block light share. Very dark donors fade out below a peak channel of 0.24.
  Medium keeps R32Uint and specializes out the color gather. The AO test changes only the wall hue and checks floor response, range, jitter, night and cave isolation.
- Blur and upsample: the AO value texel (first 32 bits) packs AO x 1023, the flags and a half float plane key (coordinate along the face axis, or w for plants and leaves). The 3x3
  blur and the relight's upsample (one gather of the values and one of the depths) weight by class, plane key and view depth (tolerance 0.4 + 0.03 w), so AO never comes
  from another surface or from far along a grazing plane. When the 2x2 match weakens (total weight below 0.35) the 12 texels around join in through four more gathers,
  with a weight that starts at 0 (continuous onset), a Gaussian of the screen distance and half the surface tolerances; the result fades continuously to 1 as the total
  weight drops below 0.15. No switch, so a mob or a thin silhouette moving across the grid does not pop.
- Apply (relight): ambient factor = max(1 - 0.6 x k x (1 - AO), 0.6), k = 0.5 on foliage. It scales the ambient share only and is applied after the soft knee, as
  R = mix(knee(amb + sun) / shade - (1 - factor) x amb x kf / shade, 1, wB), with kf the knee's own scale of ambient plus sun computed without AO: the sun's contribution
  does not depend on AO, and the block light share wB keeps its value, so torch light is protected continuously (the darkening scales with 1 - wB: sky 8 with block 13,
  wB 0.68, darkens the corner by 0.05 against 0.27 without the torch). Caves (sky light 4 or less) take R = 1 - (1 - factor) x (1 - wB): AO on vanilla's own minimum
  ambient and little sky light, strong torch light untouched (cave corner 0.27, with block 13 0.04). Cave pixels skip all sun work in the relight (they only read the
  nearest shadow texel's class) and the trace adds nothing for them beyond the AO downsample. Double darkening, measured at an inside corner
  (floor beside a wall, Medium): AO 0.60 within a quarter block of the wall, 0.76 at 0.25..0.5, 0.94 at 0.5..1, 1.0 beyond 1; the ambient factor at the contact line is 0.76.
  Vanilla's baked AO is about 0.6 at that corner vertex and 0.8 half a block out, so in full shade the product is about 0.46 (vanilla alone 0.6) at the line and 0.77 (0.8)
  half a block out, and in sunlight AO touches only the ambient share (about a third). Shaded floor at the corner ends at 0.73 of the AO-off relight.
- Debug view -Dpuremetal.shadersDebug=ao: the upsampled AO (white = unoccluded, 1 where AO does not apply). PASS-TIMING lines carry "ao" and "ao blur" (the downsample is
  inside "sun trace"); the reserved tail of the pass table grew to 10 keys.
- Cost on this Mac at 2940 x 1846 (realistic scene of test_perf, GPU time per pass, AO on minus AO off, after the review fixes): Medium about 0.6 ms
  (trace +0.08, ao 0.22, blur 0.05, relight +0.2 to +0.25), High about 1.5 ms (trace +0.2, ao 0.86, blur 0.17, relight +0.25 to +0.3), over the 1.2 ms target.
  The same scene as a cave (PM_SUN_CAVE=1: sky light 0..4 everywhere): Medium about 0.85 ms (trace +0.09, ao 0.22, blur 0.05, relight +0.51, which skipped cave
  pixels before), High about 1.7 ms. The in-game cost is not measured yet.
- Tested offline (both presets, Metal 3 and 4): corner and shelter get AO, open floor none (also at grazing angles from 0.6 to 6 blocks above it, lowest 0.9995), a pole
  3 blocks before a wall leaves the wall, the pixels beside its silhouette and its own face at 1.0, a pole 1 block before only darkens within the radius, four sub-pixel
  jitters move the profile at the wall foot by 0.006 to 0.007, emissive, no light data and sky pixels are bit identical with AO on and off, garbage depth stays finite.
  Moving thin silhouettes (three fence posts 45 blocks away with the pixel size of 2940 x 1846, eight quarter pixel camera offsets, AO compared at fixed world points):
  floor mean change 0.0001 / 0.0002 (Medium / High), post faces mean 0.0055 / 0.003 with 3.7 % / 1.0 % of points changing by more than 0.05 (largest 0.097 / 0.089: the
  posts are under two AO texels wide, so their own 3x3 blur cannot hold the whole pattern). Torch and cave light as above; AO off or the explicit release also forgets an
  AO allocation failure, so a preset toggle retries.
- Known limits (screen space): occluders seen at a grazing angle (a ceiling from below, a floor strip at the far foot of a wall) cover less than an AO texel and give
  weak AO (shelter back wall under the ceiling 0.77 Medium, 0.83 High); a roof two blocks up gives none with this radius; floors far away at a grazing angle get none
  (the stability fade); no AO underwater (the Nether and End get an AO only sun pass since phase 9). Not verified without the game: the look and strength against real textures, shimmer while moving in grass
  and leaves, the in-game cost, Sodium and Distant Horizons together, MetalFX Temporal on AO edges.

### Phase 5 speed round (no visible change)

- Benchmark (tools/test_shaders_sun.m test_perf, now realistic by default): grass cells drawn as crossed cutout quads and cutout leaves in the CPU ray cast (silhouettes
  in the depth buffer; the voxels and every shadow trace are unchanged), light data in 40 x 40 pixel patches, PM_SUN_PRESET=medium or high, PM_SUN_CAVE=1. At
  2940 x 1846 it now matches the in-game split (Medium 3.39 ms: trace 1.02, filter 0.14, AO 0.22, blur 0.05, relight 1.96; High 6.97 ms).
- Image compare: tools/test_shaders_speed_compare.sh [base revision] builds the test against the base native source and the working tree, renders Medium, High and
  both caves on Metal 3 and 4 and compares the final color, visibility and AO views (tolerance one RGBA16F step below 1.0, never two 8-bit steps).
- Kept (interleaved medians, GPU ms per frame, base -> new): relight specialized with function constants (debug view 0, all flags, AO on or off; generic pipeline for
  debug views and test flags) and the filter's tap count as a constant (unrolled loop, the reciprocal stays the runtime one); DDA tracks the crossed axis instead
  of normal vectors, contact shadows test the entity flag before rebuilding the surface, the AO downsample rebuilds the nearest position only when it is compared, one
  plane read per filter tap. Medium 3.39 -> 3.31 (relight 1.96 -> 1.89), High 6.97 -> 6.83 (relight 2.06 -> 1.98, filters -0.015 and -0.02 each, trace -0.02),
  caves 1.75 -> 1.67 and 4.00 -> 3.87. Output: visibility and AO views bit identical; color within one RGBA16F step in 11 to 42 of 16 million channels (the
  specialized relight folds constants differently), 3 to 6 channels in the caves cross an 8-bit rounding boundary by that step.
- Rejected after measuring: shadow texels packed in R32Uint with one gather in the relight (+0.13, unpacking costs more than the reads); the plant wall test made
  lazy (+0.1) or gated by same-block plant texels (+0.06); AO upsample early-outs (all four 1023: +0.05, beyond the fade: +0.02; divergence); uniform 8 x 8 tile
  skipping in the filter (filter -0.11 and -0.14 at High but the reduce and dilate passes cost +0.22; Medium a net loss); the AO ring loop kept rolled (+0.05); the
  trace specialized on the divisor (-0.01 to -0.03, but at Medium fast math fused the pixel position math differently and 1600 channels moved by more than one
  8-bit step). Not built: AO downsample as its own pass (it is 0.1 / 0.28 of the trace and a pass would redo its reads and classification); plant second rays on
  idle SIMD lanes (texel class map: 1.096 -> 1.04 trace rounds per group at Medium, at most about 5 % of the trace); half precision, incremental neighbour
  positions, polynomial acos and baked disc radii (they move values beyond one RGBA16F step or flip classifications); a compute relight (ShaderWrite on the world).
- Visible trade-offs, measured on the benchmark (for the owner; none applied): no second plant trace -0.29 Medium / -0.51 High; one filter pass on High -0.67; AO
  upsample without the 12-texel ring on Medium -0.17; contact shadows off -0.08 / -0.18; AO off -0.76 / -1.74; High AO on the quarter grid about -0.8 (the AO
  passes cost 0.27 there against 1.05). RGBA8 world on Medium: the relight is unchanged (1.88 against 1.89); any gain is in the rest of the frame (game only).
- Not verified without the game: the in-game timings with the specialized pipelines.

### Far foliage flicker fix (Medium and High)

- Cause (measured, tools/test_shaders_flicker.m: a forest 40 to 120 blocks away, the pixel size of 2940 x 1846, the camera turning in quarter pixel steps): mostly not
  the shadows but the leaf faces. A leaf texel's face came from the depth normal of one pixel, which across cutout holes flips between faces (or misses the leaf voxel
  and reads as a plant), and the relight copied that face to the pixels around it: the relight WITHOUT shadows moved 8 x 8 block means of far foliage by 0.0225
  (Medium) where vanilla's own geometry moves them by 0.0031. Second, a quarter resolution texel often lands on another leaf layer seen through a hole and the relight
  took its visibility. The leaf coverage detail was not a factor (mean coverage everywhere changed nothing). Phase 5 (da71095) and the speed round give the same numbers.
- Fix: leaves are full cubes, so a leaf pixel's face follows from its own position (the coordinate nearest a whole block, the normal toward the camera, confirmed by a
  leaf voxel behind it: sun_leaf_face), in the trace and per pixel in the relight. Leaf pixels take visibility only from leaf texels of their face on their own plane;
  with none, the old texel search (the pixel keeps its exact face). Leaf traces start from a world locked point: on the face plane, the in-plane coordinates snapped to
  a grid of at least twice the shadow texel's footprint (1/16 block close up, up to a block far away: sun_leaf_anchor).
- Change between steps over far foliage (8 x 8 block means of the final luminance, Medium / High): 0.0191 / 0.0135 before, 0.0102 / 0.0079 after (vanilla 0.0031,
  relight without shadows 0.0045 / 0.0048 after); visibility block means 0.067 / 0.048 before, 0.050 / 0.036 after.
- Cost (realistic bench, 2940 x 1846, GPU ms): Medium trace 1.00 -> 0.97, relight 1.85 -> 1.94; High trace 2.36 -> 2.38, relight 1.92 -> 1.99 (about +0.06 and +0.1
  per frame). Filter and AO unchanged.
- Tried and rejected: a per pixel trace for leaf pixels with no texel on their plane (8 x 8 change 0.0062 / 0.0066, the best, but relight +0.8 / +0.65 ms: those pixels
  are scattered, so almost every SIMD group in a canopy pays one trace); a 4 block trace for them (+0.46); the 12 texels around (+0.65 with the trace); depth weighted,
  bilinear or "neighbours agree" fallbacks (no better than the old search); fading the leaf mask to its mean coverage by footprint (no change). A world space cache of
  leaf cell visibility written by the trace would give the per pixel quality cheaply; not built.
- Not verified without the game: the look in a real forest (real leaf masks, mipmapped cutouts, sky light under canopies), whether the remaining flicker is still visible.
- Review fixes: near a block edge two planes can qualify for the exact face; the one with no leaf or solid block right in front wins (the other put the receiver in
  the neighbouring leaf, which then shadowed the real one). The relight classifies like the trace (sun_classify_normal when the exact face test fails: inset leaf models
  stay foliage) and also tests the exact leaf face of thin canopy edges between non-leaf texels. Leaf plane matching (relight and filter) is capped at 0.45 blocks, so
  two leaf layers one block apart never blend at a distance; a leaf pixel with no texel on its plane among the four searches the 12 around before the generic search.
  Tests (tools/test_shaders_flicker.m review cases, Medium / High): wall face pixels self-shadowed at block edges 23 -> 0 of 2453; back leaf layer at 190 blocks lit
  2289 -> 108 / 72 of 3093; lone far leaves with a wrong face 48 -> 33 / 5 of 565 (the rest are block edges where both faces are exposed); the fixture must contain lit
  and shadowed foliage and at least one backend must run. Far foliage 8 x 8 change 0.0102 / 0.0079 -> 0.0079 / 0.0072. Cost against the first fix: relight +0.1 to
  +0.14 ms (Medium about 2.0 -> 2.1, High 2.0 -> 2.14; the 12 texel search is most of it, five texels saved nothing and lost quality), trace unchanged.
- In-game isolation key (the fix did not remove the flicker in game; the offline test misses the real cause): with -Dpuremetal.shadersDebug set (any value), F3 + K
  cycles 0 normal, 1 AO off, 2 sun shadows off (visibility 1, AO on), 3 both off, 4 leaf exact face off (sun flags bit 8: face from the depth normal, no world
  locked leaf trace origin; close to, not exactly, the pre-48e1bc1 behavior), 5 sun visibility view, 6 AO view, 7 relight face normal view. Each change is logged
  ("SHADERS-ISOLATE mode N: name"), shown as a debug chat line and on the F3 Shaders line. Mode 0 is bit identical to fd11d2e; modes 2 to 7 use the generic relight.
  The key mixin is not applied without the property. Tests: the review cases now require 0 self-shadowed wall faces and at most 37 / 8 wrong lone leaf faces.

### Far foliage, face independent (Medium and High)

- Cause (seen in game with the isolation key, 2026-12-05): modes 1 to 4 did not stop the flicker; mode 7 showed every far tree as a per pixel mix of top, side,
  bottom and inner faces changing every frame, mode 5 a black canopy with white salt and pepper. Fancy leaves keep the faces between leaves, so through cutout holes a
  far pixel sees inner faces (unlike the offline voxel raycast), and the relight lit each pixel by its face (N.L, face shade undo, side ratio, translucency) and
  took a per hole visibility: face noise became brightness noise, and the many bottom and inner faces made the far canopy darker.
- Fade: sun_far_t, over the full resolution pixel footprint in leaf texels from 0.2 to 0.4 (a one texel hole spans 5 down to 2.5 pixels; a Medium shadow texel 0.8
  to 1.6 leaf texels): 16.5 to 33 blocks at 2940 x 1846, fovy 70, nearer at lower render scales. Nearer pixels take exactly the old path.
- Class: a far pixel is foliage when the voxel right behind its surface along the view ray is a leaf (no normal; the exact face test only for grazing silhouettes),
  and it is lit as the FRONT block of that run of leaf blocks (up to 6 back toward the camera, sun_far_leaf_block): an inner face seen through a hole takes the
  canopy surface block in front of it. In the fade range the relight uses the pixel's own leaf class (no voxel search), the trace the view ray class.
- Visibility: one trace per far leaf block. sun_far_anchor starts at the centre and moves 0.48 blocks along each axis toward the open side when the
  opposite side touches a leaf or solid cube. Equal sides cancel. This keeps the ray fixed when the camera crosses a diagonal and keeps the trace near
  the surface of layered canopies. Far texels are stored as
  class 6 + leaf with the block key in td.x (negative, never a plant id); the filter only merges texels of the same block. The relight takes the texels of the
  pixel's block (bilinear, then the 12 around), else the far leaf texels of other blocks at its depth. In the fade the trace origin slides from the leaf face anchor
  to the block origin (one trace, no switch). The far classification skips sun_classify in the trace.
- Lighting: every face dependent term (sky hemisphere, bounce, wrap, vanilla's face shade divided out) is replaced by its average over the three camera facing
  faces weighted by projected area, faded in with sun_far_t; the color keeps vanilla's own per pixel face shade, as Low shows it. The AO of far foliage fades out the
  same way (it followed the depth of whatever hole a pixel hit). The normal view (mode 7) fades to grey there.
- Tests (tools/test_shaders_flicker.m, Medium / High): far forest 8 x 8 luminance change 0.0079 / 0.0072 -> 0.0043 / 0.0042 (vanilla 0.0031), visibility blocks
  0.038 / 0.032 -> 0.011 / 0.011. New random face case (every far leaf pixel moves per frame to the entry face or an inner face up to three blocks deeper, with its
  vanilla face shade): 8 x 8 change relative to the mean luminance 2.74 / 2.46 x Low before, 1.22 / 1.21 x Low after (limit 1.4), visibility blocks 0.055 / 0.046 ->
  0.011 / 0.011 (limit 0.02). Far canopy mean luminance against Low: random faces 0.850 / 0.849 -> 1.000 / 0.998, entry faces 0.957 / 0.952 -> 0.999 / 0.998 (no
  longer darker). Review cases changed meaning: the back leaf layer at 190 blocks now takes the front layer's light (2 of 3093 off), lone far leaves show the face
  independent grey (0 of 565). Near range (image compare of the realistic bench below 16 blocks, PM_SUN_REF_MAXW=16): identical except about 50 silhouette
  pixels of 5.4 million in front of far foliage that have no shadow texel of their own (they took another texel's value before too); final colors of the cave
  variants identical; the High cave visibility view differs on about 700 near entity pixels (trace code generation, the color is identical).
- Cost (realistic bench, 2940 x 1846, GPU ms, measured while another game used the GPU, interleaved, best of 4): Medium trace 1.335 -> 1.363 (+0.03), relight
  2.93 -> 3.07 (+0.14, median +0.2), filter and AO unchanged; High too noisy to read (relight +0.1 to +0.6). Cut on the way: one trace in the fade instead of two,
  no sun_classify for far texels, no AO upsample for far foliage, no voxel search in the fade; the relight's far block search and its 12 texel ring are the
  remaining cost (the ring alone about 0.1; without it the far 8 x 8 change rose 0.0043 -> 0.0046). Needs a clean timing run.
- Review fixes: the production trace no longer reads flag 8 (function constant 13, set only on the debug trace pipelines, spec 3, chosen when the flag is sent);
  isolation views 5 to 7 render when neither sun nor moon gives light; holding F3 + K no longer repeats (keyPress records the action, only a press cycles). Mode 4
  now turns off both leaf fixes (exact face and far foliage).
- Not verified without the game: the look and stability in a real forest (MetalFX, mipmapped cutouts, real sky light), and whether the uniform far canopy (holes no
  longer darker in the sun term) reads well.
- Beyond the voxel window (in game 2026-12-05, mode 7 at XYZ 67.7 / 73 / 16.9 facing south: "nothing changed"): only the trees up to the far lake shore
  (about 120 blocks out) were grey, the hill behind kept the per face mix. The window ends 8 chunks past the camera chunk (z 144 there, about 127 to 140 blocks
  along the view), where sun_probe reads 255 (unknown) and the far path ended. Reproduced offline (review case d: trees in unknown columns at about 130 blocks,
  heightmap without leaves like MOTION_BLOCKING_NO_LEAVES): 8109 of 8109 far leaf pixels not grey, 3 of 8109 with the columns known. Fix: in an unknown column the
  heightmap decides, a surface more than one block above it is foliage (canopies; short grass, flowers and snow stay below), lit as the block right behind its
  surface: 40 of 8109 not grey (bottom faces at the height limit). Not checked in game yet.
- Review fixes (2026-12-05): far texels of blocks with the same key (keys alias every 16 blocks in x and z, 8 in y) no longer match: td.y of a far texel is
  its block's distance from the camera (sun_far_dist, equal for all texels of a block), and the key match needs it within 2 blocks (such blocks are at least
  about 8 apart when their texels are neighbours). A leaf pixel at a grazing edge whose view ray leaves into a log right away tests the block behind its face
  plane (one voxel read) instead of being dropped. Ground or a trunk seen through a gap with only far leaf texels around took visibility 1 below about 44 blocks
  (the 1e9 plane penalty lost to the initial best score); it now takes the nearest texel like it already did beyond 44 (case e checks shadowed ground in canopy
  gaps at 145 blocks: 0 of 350 lit; near range below 16 blocks: about 35 Medium and 7 High silhouette pixels in front of far foliage with only far texels in
  reach now take the nearest of them instead of 1). The game-like flicker check has a real limit (1.4 x Low; 1.16 x measured).

### Far plants (Medium and High)

- After daylight relighting, isolated bright terrain pixels fade toward the local brightness limit between 24 and 52 blocks of view depth.
  Opposite neighbours preserve lines. Block planes, sky, unmarked pixels and block light 10 or higher bypass the filter. It reads the fused water snapshot
  when available, otherwise a temporary R8 luminance target. This costs one extra fullscreen draw, or two without the snapshot.

- As a 16-texel blade texture drops from four to about 1.5 pixels per texel, upright plants fade from wrapped sunlight to the ground's diffuse response.
  This keeps the original texture and shadow visibility while reducing contrast when a pixel alternates between a blade and the ground.
  The moving-camera test counts these switches separately because matching only the same surface skips them.

- Known upright plants (26) now keep both base rays at a fixed bias. Increasing the bias with view depth let one ray clear a terrace or start inside its wall.
  In the offline dead bush test at 72 and 48 blocks, mean luminance changed from 0.354 and 0.204 to 0.204 at both distances. The two rays still give one
  shared shadow per plant. Near contact AO can still darken the base slightly. Flat cover (27) follows the ground.
- Earlier far foliage treatment (grass, flowers and leaf litter flickering a little when moving at distance): a far plant pixel took its class from the noisy depth
  normal and its light from the face it showed. At that time sun_far_leaf_block also accepted the plant ids 26 (upright) and 27 (flat cover) as the block right behind the surface, so
  far plants took the whole far foliage path: one visibility per block from its camera facing anchor, face independent light, faded in with sun_far_t. Beyond the voxel
  window (unknown columns, the far hillsides in the second report) the heightmap fallback only counted surfaces more than a block above the ground, so every plant there kept
  the per face light (block change 0.043 on the test field); it now counts everything above the ground surface (a ground pixel's own point lies below the top face): 0.0014.
  The test field has grass, sparse flowers and crop rows, and runs known and unknown.
- Test (tools/test_shaders_flicker.m, a grass and ground cover hillside with stone pillars, 40 to 120 blocks, Medium / High, 8 x 8 block change): relight without shadows
  0.0031 / 0.0015 -> 0.0006 / 0.0006, final luminance 0.0041 / 0.0026 -> 0.0014 / 0.0013, blocks above 0.02 5.4 / 2.1 % -> 0.8 / 0.7 %, visibility 0.0123 / 0.0104 ->
  0.0073 / 0.0068. The checks fail on the code before the fix.
- Not verified without the game: the look of far grass (real quads and mipmapped cutouts).

### Far terrain beyond the voxel window (1.2.0)

- Report (Ultra, 2026-12-12): a terraced hillside lost and regained its shadows as the camera flew toward and away from it. Cause: the receivers beyond the voxel
  window (8 chunks around the camera chunk) took only the coarse heightmap walk, which starts 2.5 + 0.02 x distance blocks out and lets a ray pass 1.35 below a
  column's top: the riser right behind a tread never shaded it, so a stair-stepped slope under a low sun was lit beyond the window and shadowed inside it, and the
  boundary moved over the hill a chunk at a time with the camera.
- Fix: a receiver beyond the window at or near its column's top (at most a block below it) first walks the first 12 columns its ray crosses exactly, each tested at
  the ray's lowest point in it, with a tolerance equal to the receiver's own depth below its column's top (slabs, paths and snow layers, whose stored top is the
  whole block) plus 0.01; then the old coarse walk. Receivers deeper under their column (overhangs, caves) keep the old walk. sun_height_near.
- Test (tools/test_shaders_sun.m far terraces: 960 x 600 at the pixel angle of 2940 x 1846 at fovy 70, Ultra, sun 30 degrees from behind the hill, camera flying back
  32 blocks in half block steps while the window leaves the hill): hill mean visibility in the volume 0.130 (exact 0.116), beyond it 0.239 -> 0.136, worst jump
  between two steps 0.098 -> 0.010. Sun 18 degrees: beyond 0.032 -> 0.013 (exact 0.012).
- Cost (realistic bench, High, 2940 x 1846, PM_SUN_FAR=1: every receiver beyond the window, the upper bound): trace 1.17 -> 1.27 ms on Metal 3 and 4; nothing changes
  for receivers inside the window (the normal bench).
- Shimmer on the same far terraces (before sun_refine_edge above): the lit strip on each tread is narrower than a shadow texel, so the half resolution grid point
  samples it, and the relight then gives a tread pixel the face and visibility of whichever texel lies near (often the riser). Measured (sun 30 degrees, 128 steps,
  Metal 3 and 4 equal): the visibility of the same world point changes by more than 0.25 between half block steps on 5.2 % of hill pixels (exact point samples
  1.6 %; tops 9.6 %), the final luminance by more than 10 % on 9.1 %, 4 x 4 block patch means by 0.022 (exact 0.013). Tried and rejected: world locked trace
  origins on far solid faces (cell centres, anisotropic footprint, cells capped at a block: 5.2 -> 4.9 %, hill mean 0.130 -> 0.188 against exact 0.116), the
  pixel's exact cube face from the voxels in the relight with texels of that face (5.2 % unchanged alone), a wider far filter across parallel planes (radius x 4,
  plane tolerance 3 blocks, from 0.1 to 0.2 block texels; free: per pixel 5.2 -> 3.5 %, luminance 9.1 -> 5.9 %, but the patch moire stays 0.021 and the hill mean
  rises to 0.136 / 0.150). The patch level moire needs more samples of each tread (area coverage of the near steps), which costs more than 0.1 ms; not built.
- Relight face flicker (Medium+, MetalFX Temporal still camera, Bilinear while moving; stayed with the sun trace off): at a block edge the relight took the face
  of whichever nearby shadow texel matched best, often the perpendicular face (a riser texel for a tread pixel), and which texel won flipped with the jitter and
  sub-pixel motion. Fix: a pixel off its texel face's block planes, or nearer another block plane, takes the face of the block plane it lies on (its own
  position; a shape off the whole planes keeps the texel's face). Test (tools/test_shaders_sun.m relight face flicker, terraces with 1 x 1 stalks, 960 x 600 at
  the 2940 x 1846 pixel angle, same block face matched between frames, share changing luminance by more than 10 %): relight only, Halton jitter, Medium 2.36 ->
  0.09 %, High 1.82 -> 0.12 %; moving 0.51 -> 0.04 % and 0.27 -> 0.06 %; full (trace on) 3.69 -> 1.66 % and 3.68 -> 2.12 % (the rest is shadow sampling).
  Hill beyond the voxel window: 2.50 -> 0.25 %. Cost about +0.085 ms relight at 2940 x 1846 Medium. Rejected: an exact voxel walk along the view ray (0.01 %,
  but +0.1 ms and blind beyond the window without a heightmap path).

## Volumetric clouds (P1)

- Rendered in P1 so water, glass, particles and rain draw in front naturally and water reflections see them. Vanilla cloud
  rendering is suppressed only when ours are active, the vanilla cloud option is not Off, and in the Overworld.
- Curved slab (large radius) at the dimension's cloud height so clouds reach the horizon; weather map + tiled 3D noise,
  histogram-spread so coverage is linear; more and darker clouds in rain.
- March clamped to [slab enter, min(slab exit, terrain distance)] so clouds wrap around peaks and work from above.
- Lighting: 3-6 light steps, multiple-scattering octaves, Henyey-Greenstein forward + silver lining + back lobe, powder term,
  light from the sky model at cloud altitude (sunsets linger).
- Reconstruction: unjittered trace at reduced resolution with a floor (half res at Render Scale <= 75 %, at least 480 x 270),
  per-pixel hash offsets (IGN alone combs), step cap ~48 blocks (horizon stripes), history reprojected with the cloud hit
  position + wind, rejected on disocclusion, resize, Auto Scale change, camera cut, time jump, weather jump or preset change.
- Stores radiance, transmittance and depth; transmittance feeds light shafts and the reactive mask.

## Water (T + P1.5)

- Water surfaces: patched translucent terrain writes atomic max of the fragment depth into an R32Uint sideband buffer when the
  sprite is water (still/flow atlas rects, known at runtime). No extra attachment, works on classic and OIT; merged LOD water
  tops included.
- P1.5 shades only water pixels whose current depth is not nearer than the water depth (glass and boats in front are left
  alone): wave normals (several baked octaves plus fine ripples; time from a real-time clock with seamless wrap), Beer-Lambert
  absorption by water thickness (seabed from P1 depth), Hi-Z SSR (reverse-Z max pyramid built once in P1) with bisection and
  edge fade, fallback to a small per-frame sky + cloud hemisphere map, Fresnel, GGX glint widening only at grazing angles.
  Vertical and downward faces and underwater views skip reflections.
- Medium: waves, absorption, sky/cloud reflection and glint (no SSR). High: adds SSR.

### Phase 8 as built (water)

- Medium and High only (`Shaders.water()`, `-Dpuremetal.shadersWater=false` for A/B, F3+K "water off", "view water normals", "view water reflection";
  `-Dpuremetal.shadersDebug=water` shows the mark). Off and Low run no water code (Off dumps byte identical to 55bebf7). Gate: the phase 6 sky runs this frame
  (Overworld, not in a fluid, no blindness) and MetalFX Temporal is the scaler. Underwater: vanilla fog; since phase 9 a slim pass shades the underside
  (Snell's window, see Phase 9 as built).
- T: WaterMarkPatch patches the MSL of vanilla core/terrain and Sodium block_layer_opaque in every non-opaque shape (classic translucent, the three OIT
  stages; Fast Terrain math kept). The variant is built on a worker on first use and drawn only inside the water window (P1 prep to P1.5). A fragment whose UV is
  in the still, flow or overlay water sprite does an atomic max of its depth bits into a 2-word-per-pixel buffer (buffer 28) and, when it holds the max, writes
  an info word (biome tint, sky and block light, face, flowing). The buffer is in raster order group 0 in the terrain variants and in P1.5, so overlapping
  fragments at one pixel access it in draw order: the info word always belongs to the depth winner, and the classic P1.5 (same encoder as the marking draws)
  sees every mark without a barrier (measured: no cost). LOD water tops go through the same pipelines. OIT stage variants also discard the water (P1.5 draws it
  first in the composite pass) and run the depth test before the shader (the stages write no depth): the boat water mask lives only in the OIT stages' depth,
  not in the main depth P1.5 tests against, so masked water must never mark. The transmittance and accumulate stages have a depth output under the game's
  explicit depth invariance (gl_FragDepth = gl_FragCoord.z), which Metal refuses with early tests: the variant turns it into a local (with depth writes off it
  only fed the test the fragment's own depth); any other depth write refuses the variant, and the OIT water then never arms. tools/DumpTerrainMsl.java dumps
  the vanilla and Sodium OIT stages with the device macros the game compiles with, and test_shaders_water compiles every patched stage with Metal (the first
  build's offline dumps lacked the OIT includes and the macro, so this was only seen in game). The discard decision is made once per frame when the water window opens, for all
  three stages: the last OIT frame had no miss and shaded, every discarding variant requested so far is built, and this frame's P1.5 shading pipelines (both
  color and depth formats) and depth state exist; a frame whose P1.5 does not run disarms the next. Residual: a pipeline first seen after arming draws its
  water plain for one frame while the others discard.
- P1 (classic segment and OIT standalone): after the sun pass a snapshot of color and depth (seabed and SSR source, without the clouds) and the mark clear when
  needed ("water mark"); after the clouds the 256x256 sky and cloud hemisphere map ("water sky", 24 cloud steps) and on High the Hi-Z max pyramid at half size in
  two alternating R32F textures, up to 7 levels ("water ssr"). The Hi-Z passes draw through a GPU written gate (an indirect draw block, no CPU readback): the
  hemisphere pass updates it from the last frame's shading (any water shaded restarts a 30 frame countdown); with the countdown at 0 the passes draw nothing
  (2940 x 1846: 0.24 to 0.01 ms with no water on screen) and the shading reflects the sky only, never the stale pyramid. Water coming back into view after 30
  frames without any gets one sky-only frame, a sliver flickering at the screen edge keeps the pyramid. The snapshot and the hemisphere map still run every
  prepared frame: the first frame with water needs both (refraction, sky reflection), and nothing tells the prep before the terrain draws whether water comes.
- P1.5 is drawn inside the open world pass (classic: right after the translucent terrain and the reactive alpha clear; OIT: first in the composite pass), as a
  fullscreen triangle with programmable blending, depth out = the water's depth and test greater-or-equal, so glass, boats and anything nearer keep their pixel
  with no depth texture read. It clears the mark words it reads. The pass state is replayed afterwards (MetalRenderPass.inPass). A separate pass cost 0.75 ms of
  load and store alone; in the pass it is 0.08 ms.
- Waves: 4 drawn layers of one baked 256^2 slope tile (|k| 4..12, 1/k^2 spectrum, mipped), each mapped by an integer matrix (k from (24,7) to (300,-125),
  slopes 0.20 to 0.07) so the camera wrap at 1024 blocks is seamless; drift on a real-time clock kept as fractional offsets. Layers fade by footprint (3 to 6
  texels per wavelength), and the lost slope variance widens the glint (Toksvig style) instead of sparkling; the two finest layers of the first build ((680,420),
  (-1300,1330)) are not drawn, only counted as lost variance (a calmer, readable mirror). Still 0.32, flowing 0.7, the finest drawn layer 0.35, rain adds 0.45.
  Waves only on upward faces (face up or sloped). The flow direction is not used (the mark has no direction): flowing water only gets rougher.
- Light: Fresnel 0.05 + 0.95 (1 - cos)^3.3 for the water surface; reflection = hemisphere map times sky
  visibility from the sky light (no bright sky in caves), blurred by four extra taps in rain (overcast sheen, no cloud blotches); High mixes in Hi-Z SSR (96
  steps, thickness 0.6 + 0.03 per block, 5 bisection steps, edge and length fades, rays back toward the camera fade out, 96 blocks). GGX glint (a = 0.06
  widening at grazing angles) from the sun color at the ground (orange at sunset), zero below the horizon, in rain and under the cloud shadow map (else the
  hemisphere's cloud transmittance); the glint sees the resolved waves at 0.3 of their slope and the rest of their variance as roughness, and the macro surface
  for its light angle (a continuous soft sun column); moon 0.30 by phase, zero at new moon.
  The water body uses Beer-Lambert attenuation with sigma = 0.11 * -ln(biome tint) + 0.012. The seabed weight is the
  product of view transmission and downward transmission (0.28 times vertical depth). Scattered light gets the remaining
  weight. The golden-hour lake test checks the composite over camera heights of 60 to 230 blocks and the isolated light separately. Floor at night and in rain:
  the body never darker than vanilla's water (0.66 of vanilla's lightmap at full sky light per tint, plus 0.27 of the seabed, the share vanilla's alpha lets
  through); test night water mean sRGB (19, 28, 56) vs vanilla (19, 28, 55). Vanilla fog on top, then the clouds are recomposited over the water. MetalFX reactive alpha = max(alpha, min(1, 1.5 F + 0.25 glint) * 0.6), classic path only (OIT keeps the mask zero); the weight is decided at P1.5,
  after this frame's alpha clear (it was read at frame start before, when the clear had not run yet, so it was always zero). Only the up facing surface
  reflects: vertical and downward faces are the body alone, at full weight.
- Cost at 2940x1846 (M5, standalone bench with a large water area): Medium 1.8 ms (snapshot 0.22 to 0.27, sky 0.07 (Metal 4 0.15; 0.03 and 0.06 with the
  96^2 map), T marking 0.30, P1.5 1.2), High 5.9 ms (Hi-Z 0.47, P1.5 4.8 with the full 96 step SSR). Over the 0.6 and 1.5 ms targets; all optimization waits
  for the final pass after the last shader phase (candidates: half resolution SSR with 24 steps, 4 bisection steps, 64 blocks; a half resolution snapshot). P1.5 has no pass timing label of its own (it is part of the
  world pass).
- Look pass fixes (root causes): the sunset glint broke into hard blobs because the narrow lobe on the full wave normal lit only where a long swell facet hit the
  mirror angle (cloud gate and sky visibility measured uniform there); the bright shoreline line, the white patch by the pillar base and the short pillar
  reflection came from the SSR confidence fade by R.y, which handed every near-horizontal ray (exactly the reflections of banks and bases) to the bright horizon
  of the hemisphere map, and from the speed round's F > 0.035 gate and 48 steps, which dropped SSR on the near water; night was darker because nothing kept the
  body at vanilla's brightness; the rain blotches were the wave normals scattering sharp light and dark patches of the overcast hemisphere.
- Known limits: under OIT, translucents behind the water are composited over it; the sun glint's cloud gate only covers the 1024 block cloud shadow map; on
  Medium (no SSR) a grazing view of a low bank still reflects the hemisphere's horizon. Classic path: translucent entities drawn before the translucent terrain
  without depth writes (executeTranslucent, for example ENTITY_TRANSLUCENT_EMISSIVE) are replaced where they overlap water in front of it (vanilla blends its
  water over them, P1.5 replaces the pixel). The refraction's single validity tap lets the bilinear sample bleed one texel of a foreground silhouette (four
  per-tap tests cost 0.09 to 0.2 ms on Medium, deferred to the optimization pass). Distant Horizons water keeps the DH look: DH draws into its own targets
  before the world pass, and its default fade blends raw DH colour back in at the MC/DH border after our water pass. Shading it needs DH-internal hooks (its
  uniform layout and fade shader), so it is not done.

## Reflective Materials (P1, after the sun)

High and Ultra only (`Shaders.reflections()`; the toggle is greyed out below High). Metal and gem blocks softly mirror their surroundings.

- **Blocks** (`visual/voxel/ReflectiveBlocks`): polished metal iron, gold; satin metal netherite, copper, cut and chiseled copper; gems diamond, emerald. Waxed
  blocks count as their unwaxed form; exposed, weathered and oxidized copper do not reflect. Matched by registry name, so mod blocks are never touched.
- **Material volume** (`MetalVoxels.TARGET_MATERIAL`): R8Uint 256 x 256 x 96, 2 bits per block, 4 blocks in y per texel, 6.3 MB, fed by `VoxelFeed` with the voxels.
- **Passes** (`pm_shaders_reflect`): after the sun pass, before the water snapshot and the clouds. A pixel reflects when its world position lies on a block or half
  block plane whose block has a level. Trace (half resolution): the mirror ray through the voxel volume; a hit the camera also sees takes its color from the
  world, any other hit a neutral surface under the light level here, a miss the sky (Water's hemisphere map with last frame's clouds when it is drawn, else the
  analytic sky). Blur (half resolution): 24 samples on the same face; width by roughness and by how far the mirrored thing is. Composite (full resolution).
- **Strength** head on / grazing: polished 24 / 58 %, satin 13 / 36 %, gem 8 / 50 %. The first build (52 / 92 %, no blur) read as glass in game.
- **Skipped entirely** when no section with a reflective block is within 110 blocks and in the frustum. The pipeline builds on a worker when first needed.
- **Limits**: entities and plants show only where the camera sees them at the hit; water never shows (it is drawn later); surfaces off screen have no color of their own; entities never reflect.
- **Cost** (M5 Air, 2940 x 1846, offline): 0.49 ms fixed plus the rays and the blur, about 1.4 ms in all with 31% of the screen reflective.
- **Debug**: `-Dpuremetal.shadersDebug=materials` (levels), `=reflections` (the reflection alone); `-Dpuremetal.shadersReflective=false` forces it off.
- **Test**: `tools/test_shaders_reflect.m` (Metal 3 and 4, debug layer).

## Water ripples (High and Ultra)

Swimming players, mobs and boats leave rings and wakes (`Shaders.waterRipples()`, with Water Effects; `-Dpuremetal.shadersRipples=false` turns them off).

- **Waves** (`WaterRipples`, no Minecraft classes): the wave equation on a 64 x 64 block field around the camera, 60 steps a second, 4 cells per block on High and 8 on
  Ultra. A body lifts the water where it was and lowers it where it is, so rings and wakes need no special cases; strokes add rings to slow swimmers and to
  whoever treads water, and falling in punches a dent that closes at once (a ring by the speed of the fall). Waves run 2 blocks per second: a boat is faster and draws a V. Banks reflect, the border absorbs.
- **Feed** (`WaterRippleFeed`): entities at the surface, and the water height per column closest to the camera's height (224 columns per update). The steps run on
  their own thread, and only while something moves in the water or waves are left.
- **Shading**: `pm_shaders_water_ripples` uploads the slopes (RG16Float, four textures in turn). `wa_ripples` adds them to the wave slope, so reflection, refraction
  and glint follow, also seen from below. Ultra samples them with a cubic filter. Rings fade out before they get under a few pixels.
- **Limits**: one water surface per column; items, arrows and fishing bobbers make no ripples; Distant Horizons water has none.
- **Cost** (offline): about 0.13 ms GPU on Ultra at 2940 x 1846 with ripples in the whole view. On the worker thread about 0.2 ms per step on High and 0.8 ms on Ultra.
- **Tests**: `tools/TestWaterRipples.java`, `PM_WATER_ONLY=ripples` in `tools/test_shaders_water.m`.

## Shoreline (water pass, from above)

`wa_shoreline` draws a thin soft line where water meets a bank. The distance to the block edge is exact (world grid), so the line has the same width on every
bank. A bank on the camera's side stands a ninth of a block over the water and hides where they meet; there the line follows its top edge. Only the question whether the next cell is a bank comes from the opaque depth (`wa_bank`): two looks into that cell have to
agree, and the scene there has to lie on a face or the top of the block. Falling water is not opaque, so waterfalls get no line. It is patchy (a drifting pattern), neutral in color and mostly a share of the
brightness already there, so it stays dim in the shade. Where a bank faces the camera, the first 1.6 blocks of
the way through the water also take the water's color (`edge` in `wa_shade`): the block goes on under clear water and in its mirror image, and the line alone looked
painted on it. It is half as strong on flowing water
and fades out below a pixel's width and between 24 and 44 blocks. Test: `PM_WATER_ONLY=shoreline`. Only the bank's own wall gets it (the point behind the water lies on the side of a block, less than a block down): on seagrass and shallow sand it looked bleached. Both the color and the line brighten a sunlit block less, so sand does not turn white.

**Reflections beside a stepped bank** (`wa_ssr`): a ray running along a wall can use up its 48 steps before it meets the next one, and showed the sky: ragged pale lines.
Such a ray now looks on in up to 20 growing steps, then the usual refinement and checks decide. Test: `PM_WATER_ONLY=ragged`.

## Underwater light (P2a composite, mode 3)

- **Shafts** (`uw_shade`): sunlight is a pattern over the point where it enters the surface, a sum of 14 moving waves. A sample is lit by the entry point found by
  following the refracted sun up to the surface, so shafts are fixed in the world and pass the camera with parallax. The integral along the view ray has a closed
  form: no steps, no noise. It ends at the surface and at the first solid pixel; land over the entry point blocks it (the `WaterFloor` roof map, see Shade).
- **Caustics**: on what the light falls on, by sky light and depth, fading with distance and fog; walls get about half of what the ground gets, undersides none.
  The pattern runs down at a slant under any sun, so it continues around block edges and does not smear into stripes.
- **Daylight with depth** (`uw_shade`, `fall`): what the terrain shows gets darker with its depth, red first, and walls and undersides are darker than the ground, since the
  light comes from above. It starts at the surface, stops growing at 24 blocks, and block light takes most of it back, so lamps keep their look.
- **Settings**: haze and water color follow Glow and Light Shafts. Sun shafts, caustics and landing beams need Water Effects too (they belong to the waves of the shaded surface); with it off, `dim2.y` = 1 fits vanilla's purple surface to the water's color.
- **Shade edge**: `uw_sun_soft` blends caustics and landing beams out over about 3 to 4 blocks (cubic weights over 4 x 4 columns); picture: `underwater_shade.png` of `tools/test_shaders_atmos.m`.
- **Landing beams**: `uw_shade` evaluates the beam waves again where the light hits, for a faint bright patch (up to 24 %) on ground and walls; about 0.1 ms at 2940x1846.
- **Shade**: `WaterFloor` maps the highest solid block of each column around the camera (seen through water); `WaterShade` turns that into a shade height per column for the sun of the moment (near to far, about 0.3 ms per frame at most; until then a column only shades what is straight below its roof) and `uw_sun` compares the view ray (16 shares of equal light, then one halving and a linear cut at the crossing; with 6 the shade of a few blocks fell between two of them and left patches that moved with the camera) and the lit surface with it. So sun shows exactly where it gets to, also from inside a cave. `OpenWater` finds the surface: the height most columns with full sky light within 12 blocks agree on, so a hole in the ice does not move it (test: `tools/TestOpenWater.java`).
- **Depth**: beams do not depend on vanilla's light level, and caustics compare a pixel's light with open water at its depth (water takes one level
  per block), so both reach deep open water and stay out of caves.
- **Players**: on the classic path the player model draws after the water's snapshot; `pm_shaders_water_features` adds it before the water (only in frames with a
  translucent model). Test: `PM_WATER_ONLY=player`.
- **Time of day**: `AtmosModel.waterTint` (same curves as `dayU` in `wa_shade`): deep blue at night, muted teal with a low sun, clearer and greener at noon; the beams turn golden with a low sun.
- **Body**: vanilla's raw water fog is exchanged for the body color, darker looking down and after sunset (30 %; the surface shader uses the same curve).
- **At the surface**: a pixel whose depth is still the one from before the translucent draws is never the surface (dark dashes along the water line; test: `test_underwater_line`). Of the rest only faces looking down count as the surface; walls ending under it get the body color like any other (they showed a purple edge). Shafts
  weaken in front of a bright sky.
- **Water walls**: inside a tall column the search follows connected water up to eight levels down and twelve blocks sideways.
  Two open cells at the same level identify the lake for haze and rays. The base of a nearby wall blends into that surface when viewed from below.
  At lake level the wall keeps its vertical normal and uses a single bounded projection of the shore.
  Near the wall, the atmosphere pass compares depth before and after translucent draws so caustics land on opaque terrain.
  The water still scatters light along the path to the eye.
- **Air pockets**: water at a pocket or tunnel below the surface shows the water's own look and is not see-through; the sides of a waterfall, which get more daylight, stay clear.
- **Through the surface**: scenery is looked up along a calmer normal (30 % of the ripple) and vanilla's water fog is taken out of it. What stands under water
  (plants, the shore) never counts as scenery; where it hides the scenery, the shader checks the unbent view instead. The underside uses a single projection limited to 2.5% of screen height. Test: `PM_WATER_ONLY=under`.
- **Edges**: next to something nearer (a fish) the composite takes the slope from the neighbors on the same surface, or the surface's fog was exchanged twice.
- **Ice**: a flat underside at a whole world height is a block, not the surface. The water's underside right under ice is left out of the chunk meshes while Water
  Effects are on (`IceCeiling`; chunks are built again when that changes).
- **Sides from above**: a water side has no sun glint and mirrors the sky only where the reflected ray goes up; it drew bright streaks along flowing water.
- The pattern repeats after 256 blocks and 4096 s. Cost about 3.5 ms at 2940 x 1846 (M5 Air, offline; 2.9 ms with 6 shares). Test: `test_underwater_light` in tools/test_shaders_atmos.m.

## Atmosphere (P2a)

- Analytic sky on sky pixels in P1: Rayleigh/Mie single scattering (small per-frame LUT), sun and moon corona, matched to
  vanilla sky and fog colors and weather; reused for reflections and cloud lighting.
- Aerial haze by distance and height, tapered by vanilla fog; sky glow around the sun.
- Light shafts: march at reduced resolution using a low-res sun-visibility volume (derived from the voxel volume) and cloud
  transmittance, not a voxel DDA per step; per-texel step offsets, depth-matched history taps, unjittered final pass (flicker
  lessons from the reference).
- Dimension looks: Nether ember haze and glow, End violet ambient; no sun features there.

### Phase 9 as built (haze, shafts, bloom, Nether, End, underwater)

- One native entry, pm_shaders_atmos, at P2a (GameRendererMixin.puremetal$prepareTemporal, before the hand and the upscaler) on the RGBA16F world, Medium and
  High only (both run the same passes). Model: visual/AtmosModel.java (PMAtmosParams, 416 bytes); Java side: ShaderPasses.captureAtmosphere and atmosphere.
  Order: bloom chain, shaft mask and blur, then one full screen composite (haze, shafts, bloom mix, dimension looks). Deviation from the design above: bloom
  runs at P2a with the rest, not P2b, so the hand is drawn over the halo and gets no bloom of its own; MetalFX, render scale and HDR Highlights see the result
  like any world pixel.
- Haze: exponential height fog integrated along the view ray (density 1/600 per block at y 64, scale height 60; rain x (1 + 3 rain + 1.5 thunder)),
  toward vanilla's fog color (the phase 6 sky at the horizon is that color) plus a forward glow of the sun (0.45 x HG 0.72, weaker in rain). It is tapered by
  vanilla's own fog, (1 - vanilla fog), so the render distance edge and the sky are exactly vanilla's (test: pixels at 98 %+ vanilla fog change by 0); DH far
  terrain gets it only where DH leaves a depth (see the shafts limits). Clear mornings add ground mist (0.018 per block at y 62, scale height 9, sun -8..22 degrees in the east). Pixels
  with low sky light (caves, under roofs) fade it out by smoothstep(3, 13, sky light); pixels without light data use the camera's smoothed sky light (re-seeded on a level change). Limit: behind glass or water the haze uses the light data
  of the opaque surface behind it (a depth match against the opaque snapshot cost 0.03 to 0.07 ms, deferred).
- Shafts: quarter resolution mask (sky share of each 4x4 footprint x the phase 7 cloud transmittance), three radial blur passes of 8 taps toward the tilted
  sun's screen position (computed natively from the view-projection with w 0), added as sun color x strength x phase x (1 - exp(-distance / 40)). Strength
  0.55 at a low sun, 0.22 at noon, 0 below 0.5 degrees and from rain 0.85, faded out when the sun is off screen by more than 0.1..0.6 of the screen.
  Overworld only (none underwater). The mask uses the opaque depth of P1 (the phase 8 water snapshot) when it exists this frame:
  the OIT composite writes the nearest translucent depth for any coverage (vanilla oit_composite.fsh) and classic translucents write depth too, so the main
  depth would make a glass pane against the sky block shafts like a wall. Limits: no OIT transmittance is available natively, so stained glass and water in
  front pass the shafts fully; without the snapshot (the water gate: not MetalFX Temporal, Shaders water off) the main depth is used as before. Distant
  Horizons: if DH terrain leaves the MC depth at 0 (not verified; phase 6 needs depth > 0 there), it counts as sky in the mask and gets no haze. DH coverage
  is not available without DH internals (like the DH water of phase 8), so this is a limit, not handled.
- Bloom: 6 levels; half resolution prefilter = 13 taps with the Karis weight per 2x2 group (no fireflies) plus a capped boost of emissive blocks (block light
  15, and 14 where the pixel is not on a block boundary: a torch, not the ground beside a fire; `at_emits`; x7) and HDR values above 1 (x2); 13-tap downsamples, tent upsamples mixed at 0.62; in the Overworld and underwater the composite adds 0.06 times the difference between bloom and the original scene, preserving haze and shafts. Only the unboosted filter
  conserves energy (test: mean within 0.3 %, a lone HDR pixel's halo energy within 0.3 % over 32 positions with its centroid within 0.2 px, NaN and
  infinity do not spread); the boosts add light on purpose (test: a flat HDR 3 image gains x1.12, a flat emissive image x1.42).
- Nether: denser uniform haze (1/90) toward the biome fog color tinted warm (1.25, 1, 0.8), lava glow rising toward y 31, tapered by vanilla fog. End: a
  dark violet sky with a nebula and stars (3D star grid, energy normalized per pixel so stars do not flicker) on sky pixels, violet haze (1/260). Both keep
  AO: the sun pass runs AO only there (no sun, no ambient, relight flag only), which also replaces the "no AO in the Nether and End" limit of phase 5.
- Underwater: per channel extinction from the biome water fog color (0.0045 x -ln(fog color) + 0.0015 per block, reds first), blended toward that color x
  1.8 (in-scatter gain 0.8: same tint, lighter far water); no shafts. The first build (0.012, 0.004, gain 0) read too dark in game (navy, far seabed near
  black); now +26 % luminance at 8..24 blocks on the test seabed (test bound +22..38 %). Lava and powder snow keep vanilla (bloom only); blindness and
  darkness skip the pass.
- Looking up through the surface uses one refracted projection so gaps in leaves cannot repeat at each ray step.
  Waterfall sides keep the depth march. Classic and OIT add diffuse daylight to
  sky-backed waterfall sides. The fill fades at low sun angles and over highlights to preserve the reflected gradient.
  Snell's window refracts the sky and scene inside the critical angle (48.6 degrees). Outside the window, total internal reflection
  shows water that darkens toward the bottom. Two ripple layers fade with pixel footprint. Near the critical angle the underside uses
  a gentler slope and eases transmission over a discriminant range of 0 to 0.085 to limit shimmer as the camera moves.
  Classic and OIT use the same optics for the underside and waterfall sides. The side transition is broader.
  The offline water suite checks the critical angle, fog, refracted scenery, side color and depth agreement, half-pixel camera motion
  and twelve wave phases. In-game appearance and timing require a separate check.
- Flags: -Dpuremetal.shadersHaze=false, -Dpuremetal.shadersShafts=false, -Dpuremetal.shadersBloom=false; F3+K (isolate) modes 16..19 "haze off",
  "shafts off", "bloom off", "view bloom"; -Dpuremetal.shadersDebug=shafts shows the shaft visibility. PASS-TIMING: "Pure Metal haze" (the composite),
  "Pure Metal shafts", "Pure Metal bloom".
- Cost offline at 2940x1846 (Metal 3 and 4, median): composite 0.50..0.65 ms, bloom chain 0.82..1.00 ms, shafts 0.18 ms; about 1.4..1.6 ms total, over the
  0.6 / 1.0 ms targets (left for the final speed round; a 4 tap prefilter saved only about 0.1 ms and halved small highlights, rejected).
- Tests: tools/test_shaders_atmos.m (looks, haze edge and banding, bloom energy and boost gains, shafts with aligned sub-pixel residuals per 8x8 block and
  the opaque snapshot, state switching, cost; PM_ATMOS_SNAP=1 benches with the snapshot), tools/TestAtmosModel.java. Not verified without the
  game: real fog colors and DH depth, the AO only pass in the Nether and End, the look against real textures, bloom and haze on the phase 8 notes (sunset
  cloud banding, dark backlit foreground).

### Phase 10 tuning (look pass after the in-game check of phases 4 to 9)

Each item changes only its own scene; Off is byte identical (test_shaders_off_identity dumps equal to 9fe66cd) and the above water output is bit identical apart
from the reflected clouds of item 3 (raw dumps compared with that item's change reverted). Test images: before and after per item.
1. Nether: the haze was close to vanilla because it was tapered by (1 - vanilla fog), thin (1/90) and the lava glow only tinted that thin haze. Now density 1/100
   plus a denser low layer (1/45 at y 34, scale height 22: depth layering), taper by (1 - vf^2) (the edge at vf 1 is still exactly vanilla's), the warm tint lifted
   x1.35 (same hue as the biome fog), lava glow 0.22 -> 0.50 weighted by the pixel's own block light (0.35 + 0.65 smoothstep(4, 15)), and a horizon glow
   (0.08 x exp(-8 max(y + 0.2, 0))) on the sky and on the fogged share of terrain, a function of the direction alone, so the edge stays seamless. Test: the
   Nether scene's mean change 0.0025 -> 0.022 (bound 0.012). Cost: no change measured (composite 0.58 -> 0.58 ms).
2. Shafts and bloom: shafts strength 0.55 -> 0.85 low, 0.22 -> 0.32 noon; the radial mask goes through a smoothstep (rays read against the veil), the phase lobe
   mix is 0.6 HG(0.70) + 0.4 HG(0.35), sky pixels get 0.6 of the veil. Bloom: mix 0.06 -> 0.085, emissive boost 7 -> 10, HDR boost 2 -> 4. Test (golden hour, trees
   and clouds): shafts on vs off +5.1 % -> +6.4 % mean and visibly streaked, sun ring +0.1 % -> +2.1 %, lit terrain within 1 %. The energy and gain checks read the
   constants from the block. Cost within noise (total 1.54 -> 1.58 ms).
3. Sunset cloud banding. Root cause (reproduced at 2940 x 1846, sun low ahead; the old image shows hard contour discs and blotches): the light march has 4 steps of
   12, 48, 94 and 146 blocks, and at a low sun its path runs along the slab and crosses many puff edges, each sampled with the hard density edge (ramp 24) at one
   point per step, so one sample entering a puff changed the light by up to e^-12 (not the 8-bit or fp16 precision of the history, not the grading). A 16 step
   reference of the same function is smooth. Fix: cl_light_density, a symmetric edge as wide as the step (ramp clamp(200 / dl, 1.5, 24), 0.5 on the support's
   edge), so the mean light is kept (x1.026 of the reference, was x1.162) and a sample varies smoothly with position. Test (test_banding in test_shaders_clouds.m,
   sunset and golden, Medium vs the 16 step reference): mean relative error 0.172 -> 0.086, hard steps 0.0032 -> 0.0007 (reference 0.0008), luminance ratio within
   12 %. Cost -0.04 ms (trace 0.843 -> 0.834 ms, no detail noise in the light march).
4. Near-black backlit foreground. Cause (measured with SunModel): the sky ambient at a low sun was level 0.28 with blue 1.30, so an up facing pixel in shadow (the
   ground behind what stands toward the sun) or lit at a grazing angle got 0.30 of vanilla (lit ground 0.33 to 0.38 at 3 to 8 degrees); the relight's AO and the
   grading's contrast take it lower. Now AMB_LEVEL_LOW 0.40 and AMB_LOW {0.86, 0.86, 1.22}: shadowed ground 0.39 at every elevation from 3 degrees up, lit ground
   0.42 to 0.49 at 3 to 8 degrees, still cooler than the sun and darker than the lit side. Test: TestSunModel (ambient luma 0.37 or more, lit ground 0.42 or more up
   to 12 degrees). The sun pass test and the exposure bounds still hold. No GPU cost (constants). Not changed: the AO strength.
5. Water underside ripples were invisible because the two swell layers it drew (41 and 16 blocks, slope 0.20 and 0.15) ran at 0.5 x 0.32 of their slope, about 1.5
   degrees of tilt, and the refracted hemisphere sky is smooth. Now layers 3 and 4 of the lattice (8 and 3 blocks, same footprint fade and cost) at 1.4 x the
   wave amplitude, the sun's image through the facets (a lobe of 6500 per unit of 1 - cos, 1.6 x the sun color, breaks into a wobbling patch) and a soft caustic like
   modulation (1 + 1.8 slope toward the sun's azimuth, clamped 0.7..1.35). The edge of the window ripples, the interior has texture. Stability: half pixel move
   0.003 -> 0.035 max, 0.025 worst 8x8 block (bounds 0.05 and 0.03, mean 0.0013 against 0.005): a rippled edge is a real edge. Cost +0.04 ms (underside 0.716 -> 0.756 ms).
Review fixes (one round): shafts on terrain converge to the sky's 0.6 share as vanilla's fog takes over (`mix(1 - exp(-d/40), 0.6, at_vfog)`), so a fogged
ridge no longer outlines against the sky; the cloud light density fades to zero with the slab profile (`saturate(prof * 12)`), so no contour appears at the profile
edge at other sun angles; the emissive bloom boost is weighted by the emissive share of the 2x2 footprint (0.15 + 0.85 x share), a lone emissive pixel's halo is
1.30 x its plain twin (was 1.85 x), flat emissive and HDR gains unchanged; the underwater sun lobe is widened by the pixel's refracted footprint with its energy kept;
turning Shader Shadows off no longer disables the pipeline (ShaderPasses.enabled() is any preset but Off, AO and shadows stay gated at their own passes), and the
voxel feed is gated on effective shadows. Tests: the env switches no longer weaken any assertion, the banding test pins Medium to 4 steps, measures the graded
8-bit output over 5 sun and view angles and fails on the old hard edge, the water test checks 12 wave phases with the sun in the window.
Needs the game: the Nether in each biome (crimson, warped, soul sand valley, basalt deltas), real forest shafts and bloom on the real sun and glint, the sunset clouds
at the owner's spot, shadowed sand and grass at a low sun, the underside's look and shimmer with the real water.

## Post (P2b) and grading

- Bloom: 6 levels, Karis-averaged first level, 13-tap down, tent up, energy-conserving composite; sources are the emissive
  light data (block light 7), the sun and the HDR range above 1.0.
- Filmic curve with toe preserved, white balance per time of day (warm sunrise/sunset, neutral noon, cool night), gentle
  saturation, optional slow auto exposure; triangular dither once into 8 bits.

### Phase 6 as built (analytic sky and grading)

Sky (all presets, overworld only):
- Where: folded into the P1 light pass (its 16F load and store are paid anyway), on sky pixels (depth exactly 0). Pass label "Pure Metal sky" (PASS-TIMING
  "sky" = the light pass with the sky in it).
- Vanilla's sky disc and sunrise fan are cancelled (SkyRendererSkyMixin). Stars, sun, moon, the dark disc and clouds stay vanilla. A sky pixel becomes
  analytic sky + (pixel - clear color): vanilla's additive sprites and the dark disc survive exactly, and the sun and moon sprites stay where the tilt puts them.
- Model (visual/SkyModel.java, CPU, 0.7 us per frame): a 64-bin table over the view elevation (u = 0.5 + 0.5 sign(s) sqrt|s|).
  - Single scattering: Rayleigh + Mie, Chapman optical depth, ozone and planet shadow.
  - Stored relative to the zenith as hue^0.3 x luma^0.06 (luma 0.3 for the Mie profile), so vanilla's sky color stays the zenith color and only the shape
    is physical (the raw profiles were too bright and pale). Tables are cached per whole degree of light elevation (-4..90) and lerped.
  - Night uses the moon table, blended over a sun elevation of -10..-4.
- Shader pm_sky_color(dir, k) (reusable for reflections and cloud lighting):
  - zenith color x profile, blended to the fog color with vanilla's sky disc fog made smooth: weight k / (s^4 + k^4)^(1/4), where k = 16 / sky fog end
    clamped to 0.015..0.15. It is 1 at and below the horizon, so the horizon is seamless.
  - Sun corona: 0.55 HG(0.82) + 0.30 HG(0.45), strength 0.35, fading in over sun elevation -6..4 and dimmed by weather. Moon: HG(0.86), 0.10 x phase.
  - Sunrise and sunset glow: vanilla's sunrise color and alpha, around the sun azimuth (exp(3 (cos - 1))), hugging the horizon (exp(-6 s)).
  - Rain: desaturates 0.35 (thunder +0.2) and dims the corona and glow; thunder darkens 15 %.
- Vanilla sky is kept underwater, in lava and powder snow, with blindness or darkness, and in the Nether and End (logged once).
- -Dpuremetal.shadersSky=false turns the sky off.
- Cost work: the view ray comes from two homogeneous points the vertex stage interpolates (no per-pixel matrix or divides). The lobes use one rsqrt. The
  ramps use constant reciprocals: the library is safe math, which keeps every divide. The corona, moon, glow and desaturation terms sit behind uniform
  branches. Together this cut the all-sky cost from about +1.0 ms to +0.3 ms. Fast math and half-precision lobes measured no further gain.

Grading (P2b resolve, all presets, world only; the hand is in the world target, while GUI, F1 and the pause menu are drawn after the resolve):
- White balance: luma-normalized gains (luminance kept). Warm {1.07, 1.00, 0.88} at sunrise and sunset, neutral at noon, cool {0.90, 0.97, 1.12} at night.
  Rain pulls it toward neutral. Outside the overworld it is neutral.
- Saturation: 1.08 day, 0.88 night, 0.92 rain, 1.04 other dimensions.
- Cool shade tint {0.86, 0.97, 1.22} x 0.55, only on dark (luma below about 0.5), not black and not warm pixels, so torch light keeps its amber.
- Filmic shoulder: identity up to the knee 0.8 (toe and midtones untouched), then a quadratic shoulder to the white point 1.2 (curve(1.0) = 0.95).
- No auto exposure. The existing TPDF dither (+-1 LSB, shared across channels, not at exactly 0 or 1) is the only dither.
- HDR Highlights uses the graded FP16 scene before the tone curve and dither when the resolve folds into the world/HUD boundary.
  The brightest channel controls a smooth ramp from 0.76 to 1.30. Luminance scales its strength so saturated colors can glow without every
  bright channel reaching the display ceiling. Scene peaks from 1.30 to 2.0 use the remaining quarter of the range. This preserves intensity
  differences even when several lights all resolve to white. The 8-bit RGB grade stays the same. Inverse highlight weight travels in alpha,
  so HUD coverage attenuates the effect before the final linear EDR pass. The display limit stays at 2x SDR white or the screen limit if lower.
  With grading off the existing white and warm highlight mask remains in use.
- -Dpuremetal.shadersGrading=false turns it off. PASS-TIMING "grading" = the whole graded resolve, which is not folded while pass timing is on.
- Both labels time whole passes, not only the new work: "sky" includes the light pass's own 16F load and store (its label without the sky is "Pure Metal
  shaders light"), and "grading" includes the whole 16F read and 8-bit write of the resolve. The added cost is the difference to a run with
  -Dpuremetal.shadersSky=false (compare to "shaders light") or -Dpuremetal.shadersGrading=false (the plain resolve is folded and not timed on its own).
- After scaling, the mask starts with the inverse tone curve of the resolved RGB. Where a channel approaches clipping (0.975 to 1.0),
  it recovers missing brightness from a bilinear sample of this frame's FP16 world using the grade's white balance and contrast.
  This approximates the native result because upscaling can shift edges and the recovery omits vibrance and shade tint.
  Only clipped channels receive the correction. A bright source behind a dark output pixel leaves that pixel alone.
  The deferred stretch retains the source until the draw or cancellation. Direct MetalFX output uses the existing alpha pass.
  Vanilla post effects and unavailable sources fall back to the inverse curve alone, which stops at 1.30.
  No new render target or pass is required. The 8-bit RGB path still limits color precision.
- F3+K adds isolate modes 8 "grading off" and 9 "view sky (under relight, water, clouds)" (the sky on every pixel of the light pass; later passes still draw over it).

Low gets both: the sky is ALU in a pass that already runs, and the grading is ALU in the resolve. Off is byte-identical: tools/test_shaders_off_identity.m
dumps every shared pass against the previous revision.

Tests:
- tools/TestSkyModel.java: layout, continuity over the day and the elevation, corona and glow inputs, and the grading block.
- tools/test_shaders_sky.m (Metal 3 and 4, API validation, 0 messages):
  - Colors at noon, sunset, night and rain, continuous across the horizon and the sun.
  - The real light pass: sky + vanilla residual, ground unchanged.
  - No banding: local-mean step 0.14 LSB.
  - Grading: monotonic, finite, stable black and white.
  - HDR weight, cost bench and look PNGs.

Cost at 2940 x 1846, all sky (worst case), clean GPU, interleaved medians:
- Sky: +0.29 ms at noon, +0.35 ms at sunset (light pass 0.19 -> 0.48 / 0.54 ms).
- Grading: +0.10 ms (resolve 0.20 -> 0.30 ms).
- The cost scales with the sky fraction; about 0.25 ms in total at half sky. That is over the 0.2 ms Low target at half sky and over 0.3 ms looking up.
  The next lever would be a lighter Low sky (one sun lobe) or a texture-filtered table.

Needs the game:
- Mixin points (disc and fan suppression), tilted sprites against the analytic sun, and real vanilla colors across biomes, weather and sunrise.
- Distant Horizons pixels must have depth > 0 at P1.
- The pop when blindness or darkness switches to the vanilla sky.
- OIT path, MetalFX, HDR Highlights on an HDR screen, and in-game cost.

### Phase 6 bolder look (art direction, 2026-12-05)

The first look was too close to vanilla to see in game. The art direction (zenith tint and floor, a strong halo, a layered sunset band, rain gradient,
per-time grading) was applied with these changes from its starting numbers, each checked in the offline tests and images:
- Zenith = vanilla sky x T + F by sun elevation (anchors -14, -7, 1, 12, 30 degrees: night, blue hour, sunset, golden hour, noon). Noon zenith (0.235,
  0.498, 0.960) for plains; night floor (0.020, 0.032, 0.075) x (0.6 + 0.4 moon phase), halved in rain. Rain blends T to a grey {0.70, 0.72, 0.75}
  (vanilla already greys its rain sky; the clear-sky blue tint made rain too blue).
- Profile: HUE_GAMMA 0.65, LUMA_GAMMA 0.30, PROFILE_MAX 2.2. Table bins below the horizon repeat the first bin above it: the ground-hit integral jumped
  there, which the stronger corona made visible (a step at the horizon).
- Horizon band k = 10 / sky fog end clamped to 0.012..0.07 (was 16 / end, 0.015..0.15), so the gradient above it reads. The seam rule is now exact:
  at and below the horizon the sky is the fog color. The corona, moon halo and gold layer rise from 0 at the horizon over about 6 degrees, and
  the weather desaturation and thunder darkening fade with the fog weight (test: rows below -0.375 degrees equal the fog color within 0.002).
- Sun corona: 0.50 HG(0.90) + 0.45 HG(0.76) + 0.20 HG(0.55), strength 0.45 at noon and 0.68 at 0..10 degrees. That gives +0.33 at 6 degrees from the
  noon sun, with the center above 1. The suggested wide lobe HG(0.40) x 0.30 at strength 1.0 washed the whole noon sky white (+0.08 at 40 degrees).
  Corona color by elevation 0 / 10 / 30: {1, 0.66, 0.34} / {1, 0.85, 0.60} / {1, 0.97, 0.90}. Horizon cut 0.2 below 10 degrees, 0.6 at noon. Below
  -2 degrees only the wide lobe x 0.4 (afterglow). Rain: only the wide lobe, 0.15, white.
- Moon: 0.20 (not 0.30; 0.30 gave +0.17 next to the sprite) x max(phase, 0.35), 0.6 HG(0.92) + 0.4 HG(0.70), {0.62, 0.76, 1.00}.
- Sunset band: alpha = vanilla sunrise alpha^0.6 x smoothstep(-9, -1, sun elevation) x (1 - 0.75 rain).
  - Gold {1, 0.66, 0.28} (sunrise {1, 0.74, 0.40}): 2^(-15 s), azimuth exp(2.6 (cos - 1)).
  - Peach-pink {0.96, 0.52, 0.42}: 2^(-10 s) - 2^(-25 s), peak at s 0.09. The suggested 2^(-5 s) - 2^(-14 s) painted pink up to 40 degrees. Azimuth
    exp(1.3 (cos - 1)). Sunrise x 0.8. Rain: dusty rose, no gold.
  - Belt {0.62, 0.48, 0.60} x 0.35 opposite the sun, same height.
  - One exp2 per term (powers of 2^(-5 s)).
- Weather: desaturation 0.55 rain + 0.15 thunder toward a cool grey {0.93, 0.98, 1.08}; thunder darkens 35 %.
- Grading (12 floats; rows at the same anchors):
  - White balance: {0.80, 0.93, 1.22} {0.86, 0.95, 1.18} {1.16, 0.98, 0.76} {1.12, 1.00, 0.80} {1.03, 1.00, 0.96}. The night has a 1.12 gain, and
    the red gain is capped at 1.12 on strong colors (chroma > 0.6).
  - Vibrance (1 + (S - 1)(1 - chroma)): S 0.80 / 1.00 / 1.15 / 1.20 / 1.25, capped at 1.25.
  - Contrast on luma around 0.40: 1.00 / 1.05 / 1.08 / 1.10 / 1.12.
  - Shade tint {0.86 0.95 1.20} x 0.20 / x 0.40, {0.88 0.86 1.30} x 0.75, {0.78 0.90 1.32} x 0.80, {0.80 0.94 1.28} x 0.70. The upper ramp of the shade
    weight is 0.10..0.60.
  - Rain: white balance 70 % toward {0.96, 1, 1.05}, S 0.85 (thunder 0.75), contrast 0.95, shade x 0.5.
  - Knee 0.70 (white point 1.3, curve(1) = 0.925).
- Relight (SunModel): AMB_LOW {0.80, 0.84, 1.30} (violet shade at a low sun) is applied. SUN_INTENSITY_LOW stays 0.70: 0.90 (and 0.80 with the
  violet ambient) breaks the exposure model's lit-ground floor at a low sun (TestSunModel: 0.355 at 8 degrees, floor 0.38). The exposure gain shrinks,
  so the ground gets darker, not warmer.
- Tests: the scenes use the 26.3 day timeline colors (data/minecraft/timeline/day.json) at noon 6000, golden 11902 (12 degrees), sunset 12493 (4),
  night 18000 and rain. A night sky gradient with the night grading keeps a local-mean step of 0.14 LSB with dither (1.0 without). Near the sun
  (16 degrees) the continuity bound is 0.08 per 0.25 degrees (the halo is steep by design).
- Cost at 2940 x 1846, all sky, clean GPU, p10 of interleaved runs:
  - Sky: noon +0.33 ms (was +0.28), sunset +0.43 ms (was +0.34).
  - Grading: +0.14 ms (was +0.10).
  - In the sunset sky, the corona costs 0.09 and the band 0.10. A normalizing divide in a merged band blend cost +0.12 (safe-math divides are slow),
    and fast exp2 gave nothing.
- Needs the game: the look across biomes (jungle, badlands, cherry, mushroom, swamp) and real weather fog colors. The offline rain fog is an
  approximation, and with the darker sky the bluish fog band shows more. Also the blue hour and sunrise, and the violet ambient on Medium and High.

### Phase 7 as built (volumetric clouds and cloud shadows)

- Medium and High only (`Shaders.clouds()`, `-Dpuremetal.shadersClouds=false` for A/B). Off and Low run no cloud code: no native call encodes, nothing is
  allocated (Off and Low dumps byte identical to 7fe0e37; Medium and High without clouds bit identical in the sun pass compare).
- Gate (ShaderPasses.captureFrame): the phase 6 sky runs (Overworld sky, atmospheric fog, no blindness or darkness), the vanilla cloud option is not Off, the
  extracted cloud color is not transparent, Pure Metal is the backend and the noise is built. Then this frame's `cloudColor` loses its alpha, which makes vanilla
  skip its clouds (it tests the alpha); the next extraction restores it. Otherwise vanilla draws its clouds as before.
- Order in P1 (classic segment and OIT standalone): light pass (sky), cloud shadow map, sun pass (relight reads it), clouds (trace, temporal, composite).
- Shape: camera centered planet (R 40000), slab from the dimension cloud height, 256 blocks thick. Noise built once on a worker: shape 64^3 R16
  (Perlin-Worley, 1024 blocks horizontally, 512 vertically), detail 32^3 (inverted Worley, 128 blocks), weather 128^2 (8192 blocks). Every horizontal slice of the
  shape is rank equalized through its own bilinear filter, so the covered fraction equals the weather value (test: worst error 0.011 over 0..1). Coverage clear
  0.36, rain 0.86, thunder 0.96; extinction 0.08 per block clear, 0.12 rain. Detail only lowers density inside the support (keeps coverage linear).
- Wind: 2.5 blocks/s (5 in rain) from `System.nanoTime`, carried as an offset that wraps at 8192 blocks (a multiple of every noise tile).
- March: [slab enter, min(slab exit, terrain distance)], coarse steps at most 48 blocks (Medium 48 steps, High 64); at the first density the march steps back
  and continues with fine steps (a quarter, 4 to 8 blocks) until 12 empty steps. Light: 4 (Medium) or 6 (High) quadratic steps over 400 or 300 blocks at fixed
  positions (a jittered light march was the main noise source: 15 times the frame to frame change), 3 scattering octaves (0.68^i, extinction 0.48^i), phase =
  HG 0.55 forward + 0.97 silver lining + back lobe, capped; powder; ambient from `pm_sky_color` (zenith and toward the light), half desaturated.
- Sun or moon light color: SkyModel.sunDepth at 2500 m (sunsets linger), faded across the planet horizon; the moon (0.11, blue) once the sun is gone.
- Reconstruction: unjittered camera (`captureBaseProjection`: the level projection before the temporal jitter, with the effective view rotation), trace at a
  quarter (Medium) or half (High) of each axis with a 480 x 270 floor, and each frame only one pixel of every 2x2 block (Bayer order) is traced. Per pixel hash
  offset plus golden ratio per frame. Temporal: reprojection with the weighted cloud distance plus camera delta and wind, Catmull-Rom history, rejected when
  the march limit changed (terrain disocclusion) and on the CloudModel resets (first frame, time jump, preset, High toggle, camera jump over 32 blocks, sun
  over 1 degree, rain or thunder over 0.05, cloud height, trace or full size). The neighbourhood clamp only where the reprojection is uncertain (parallax
  between the first hit and the weighted distance): a full clamp wiped thin clouds that the jittered march finds only in some frames. Traced pixels blend 0.2.
- Composite (full resolution, programmable blend): 4 trace texels weighted bilinearly and by march limit (log distance), texels that marched past this pixel's
  terrain count only with their part in front of it, early exits for terrain below the slab and texels without cloud (exactly the old pixel: halo test 0 changed
  terrain pixels). Haze: distance fade (9000 blocks) and the phase 6 horizon fog weight beyond the render fog end, so the horizon meets the fog color.
- Cloud shadows: 256^2 R16F over 1024 blocks, origin snapped to 4 block texels (test: sub texel camera moves change nothing, a one texel move shifts exactly),
  two staggered sub-texel rays per texel (0.5 block of wind changes a texel by at most 0.07), strength 0.8 x smoothstep(4, 10 degrees) of sun elevation,
  multiplies only the direct sun term in the specialized relight (function constant 14, specs 5 and 6).
- Debug: `-Dpuremetal.shadersDebug=clouds` (clouds alone over grey), F3+K modes 10 clouds off, 11 cloud shadows off, 12 view cloud transmittance. Pass timing
  labels: Pure Metal cloud shadow, Pure Metal clouds, Pure Metal clouds temporal, Pure Metal cloud upsample.
- Cost at 2940 x 1846 (offline, M5, golden hour bench, medians of 7 interleaved rounds, spread under 10 %): Medium shadow 0.16 + trace 0.80..0.87 + temporal
  0.11 + composite 0.49 = about 1.6 ms; High 0.16 + 2.0 + 0.4 + 0.52 = about 3.1 ms. Over the 0.6 / 1.0 ms targets. Levers not taken yet: fold the composite
  into the relight (saves the 0.18 ms full screen load and store), distance LOD for the light steps, a 3x3 interleave on High.
- Review fixes: sky pixels map into the trace as directions (w 0) and the temporal pass starts rays at the matrix's camera center, so the view bob does not
  move the clouds (test: 0.06 %); the march limit is the farthest of the four corners of the pixel's footprint grown by one pixel (the depth is jittered, the
  trace is not); the history also resets when the sun direction (not only its elevation) jumps; after staged clouds were not drawn (a failed allocation)
  vanilla's clouds are not suppressed for 240 frames and the native side retries the allocation after 240 frames; Low or Off frees the cloud targets even
  while the clouds were paused.
- Look pass and moving shadows (after the first in-game test; values above are superseded where they differ): many small puffs instead of a few large
  blobs: shape 512 / 256 blocks, edge ramp x24 (shadow map x10: a shadow has a penumbra), flat base profile `saturate(hn x 14) x (1 - smoothstep(0.30, 0.95,
  hn))`, coverage clear 0.27 (0.30 before the second in-game check: puffs overlapped) / rain 0.94 / thunder 1.0, weather spread 0.75, detail 1.0 eroding edges harder plus top erosion above 30 % of the slab (relief
  seen from above). Light: sun 1.05, ambient 0.8 x (1 - 0.45 rain - 0.2 thunder) and 0.6 at the horizon to 1 at 20 degrees, low sun boost x(1 + 0.6) below 5
  degrees fading out by 30, bottom ambient 0.35 (0.5 in rain), powder 0.8, ambient desaturation 0.65, silver lobe g 0.90 weight 0.05, phase cap 8, first
  light step at most 12 blocks; moon 0.08 {0.55, 0.68, 1.0}. Horizon: haze 5000, max distance 9000, far coverage x(1 - 0.35 smoothstep(3000, 8000)).
  Wind 4 blocks/s (7 in rain). Shadow strength x(1 - 0.75 rain).
- Why the shadows looked still: the wind clock is real time and the map is redrawn every frame, but in rain the deck covers everything, so the ground was
  evenly dim (offline at /time set 10000: rain gives a ground factor 0.22 with spread 0.12 and 3.8 % of the ground changing over 9.5 s; clear gives spread
  0.36 and 19 %). Now rain fades the shadow to 0.2 (evenly overcast), clear days get patchy drifting shadows (test: spread 0.36, 25 % of the ground changes).
- Look pass cost cuts (the small puffs alone made the trace 1.5x): coarse steps 2/3 of 48 where the step count allows (also fixes a sparkle of small puffs
  skipped at some jitters), fine steps 3 blocks near and 8 empty steps to exit, no fine stepping beyond 2500 blocks, half the light steps beyond 1500
  blocks, stop at transmittance 0.02. Interleaved against b978c5b (3 rounds, spread about 5 %): Medium 1.74 -> 1.61 ms, High 3.31 -> 2.61 ms.
- Known limits: water and other translucents drawn after P1 cover the clouds behind them when seen from above (phase 8 recomposite); no MetalFX reactive
  mask yet; single pixels can still change by up to 18 % between frames at cloud edges during a pan (test bound 25 %).
- Tests: tools/test_shaders_clouds.m (coverage, stripes and flicker, history, halo, views, rain, night, NaN, shadow map, cost, look images), tools/TestCloudModel.java,
  test_cloud_shadow in tools/test_shaders_sun.m.

## MetalFX Temporal

A shader reactive texture (R8) collects water (Fresnel and glint weighted), cloud parallax, shafts and bloom; the motion /
reactive kernel combines it with max on both classic and OIT paths. Water motion uses the water depth instead of the seabed.
History resets on preset change (Shaders.generation()).

## Presets and budget

Target, base M-series GPU, 2560 x 1440 render resolution, shader cost on top of the game (measure, then adjust):
- Low (~2 ms): relight with sky fill and grading, half-res GTAO, bloom, analytic sky, water waves + sky reflection.
- Medium (~4 ms): adds voxel sun shadows + contact shadows, haze and sky glow, cloud shadows.
- High (~6-8 ms): adds volumetric clouds, water SSR, light shafts, foliage scatter detail.
Cost per feature is recorded in docs/BENCHMARKING.md; whole-frame p95 and CPU upload spikes are tracked, at native and at
reduced Render Scale.

## Edge cases that must hold

Day, sunrise, sunset, night, rain, thunder, snow; underwater; lava; powder snow; Nether; End; blindness; darkness; spectator;
F1; F5; screenshots; panoramic screenshots; pause menu background; window resize; live preset change; Render Scale 50-100 %
and Auto; MetalFX Spatial and Temporal; Native AA; HDR Highlights; Sodium; Distant Horizons; Metal 3 and Metal 4; Fast
Terrain; Brightness Moody to Bright; teleport and chunk loading; very large coordinates.

## Verification

Offline native tests per pass (synthetic scenes, NaN checks, identity when off). In game: fixed spots (noon, sunset, night,
rain, forest, cave, village, ocean, mountain, Nether, End), still and moving captures for flicker, A/B against Off; owner
approves each feature visually. Performance with pass timing and whole-frame GPU time.

## Phases

0. Settings (c1d13d5). Pass segment, probe, projection capture (e1e78d5, 166cfbf). Pending: review, in-game check.
1. RGBA16F world target with Shaders on; P2b tone map and dither; frame data; debug views.
2. P0 light packing patch (vanilla + Sodium, Fast Terrain proof) and the neutral relight.
3. Voxel volume (3D textures, feed, uploads, coarse grid, heightmap). Built, offline tests pass; in-game check of the debug views pending.
4. Sun shadows (trace, contact, filter) and full relight; moon; foliage. Built, offline tests pass; in-game check and the 2 ms target pending.
5. GTAO (built, offline tests pass; in-game check pending). 6. Analytic sky and grading (built, offline tests pass; in-game check pending). 7. Volumetric clouds and cloud shadows (built, offline tests pass; in-game check and the cost target pending). 8. Water (sideband, P1.5, SSR; built, offline tests pass; in-game check and the cost target pending).
9. Haze, shafts, bloom, dimension looks, underwater (built, offline tests pass; in-game check and the cost target pending). 10. Presets, tooltip (rewritten from what ships and short enough to fit Sodium's
tooltip box; the phase 0 text is cut off there and still says colors stay vanilla), tuning, performance, full review, owner sign-off.
Phase 1 also adds a one-time Java log line when the segment first runs (the phase 0 stats line needs device labels and NSLog,
so the 2026-12-03 launch could not prove the probe ran; the image was unchanged).
Each phase: implement, offline test, in-game owner check, review, local commit.

## Optimization pass: clouds and atmosphere

Exact-output GPU optimization pass on the phase 7 cloud passes and phase 9 atmosphere passes (tested on Metal 3 and Metal 4 with GPU API validation, offline HDR reference comparison at 2940x1846 in `tools/bench_clouds_atmos.m`, plus `test_shaders_clouds`, `test_shaders_atmos`, `test_shaders_off_identity`, and `test_shaders_water`):
- **Cloud march (`pm_cl_trace_fs`)**: moved the two invariant `pm_sky_color` ambient evaluations, multiple-scattering normalization, and all light-march step tables (`tm`, `dl`, `ramp` for full and far-half step counts, eliminating per-hit `pow` and `log2`) to CPU (`PMClFrame`); specialized `fc_cl_nl == 4` (Medium and High) to unroll the light march; kept the entire march and light-march arithmetic in FP32 to avoid graded-code drift in motion; skipped the second `detail` tap on coarse entry (`!fine && t < 2500`, provably positive modulation) and skipped horizon haze math when `wsum == 0`.
- **Cloud temporal (`pm_cl_temporal_fs`)**: precomputed camera center `C` on CPU while keeping exact FP32 `cl_ray` per pixel (avoiding interpolator drift under Catmull-Rom temporal feedback); guarded the 4-neighbor `curD` search with `best > 0.01`; moved the 3x3 `cur` neighborhood clamp loop inside `if (clampW > 0.0)` and deferred `cur.read(bestQ)` so untraced pixels with valid history skip `cur` reads.
- **Cloud upsample (`pm_cl_upsample_fs`)**: interpolated `k.invViewProj * float4(ndc, 0.0, 1.0)` in `pm_cl_up_vs` for exact 1-FMA terrain reconstruction (`in.a + invViewProj[2] * z`, preserving full precision up to 65536-block far planes); added a CPU-computed conservative reverse-Z `zSafe` early discard for terrain below the slab; switched from programmable blending to hardware premultiplied alpha blending (`1 * cl.rgb + cl.a * dst.rgb`) with `discard_fragment()` on empty pixels; added an exact FP32 4-tap bilinear fast path (skipping `hdep.read`/`log2`/`exp2`) for pure sky pixels (`min(hdep.y) >= 59999`); specialized `fc_cl_dbg0` for production (`cl_composite` signature kept unchanged for water).
- **Cloud shadow (`pm_cl_shadow_fs`)**: linear UV stepping and interleaved sub-texel rays (`s = 0, 1`) in one loop for better 3D texture cache locality.
- **Bloom (`pm_at_bloom_pre_fs`, `pm_at_bloom_down_fs`, `pm_at_bloom_up_fs`)**: switched to a zero-varying vertex shader (`pm_at_simple_vs`); in prefilter, reused the 4 exact reads for the center tap `e` (averaging before `at_sane` clamp to match hardware bilinear order), shared outer and inner bilinear taps across 2x2 pixel quads via `quad_shuffle_xor` / `quad_broadcast` (`at_13_quad`, reducing 13 bilinear taps to 5.25), specialized `fc_at_light`, and skipped `light.read` when pixel luma <= 0.30.
- **Light shafts (`pm_at_mask_fs`, `pm_at_shaft_blur_fs`)**: replaced 64 per-pixel `depth.read` calls in the 8x8 tent mask with 16 hardware `depth.gather` calls (4x fewer texture instructions, exact); precomputed normalized radial blur weights on CPU (`PMAtBlurP`) and specialized unrolled 8-tap (Medium/High) and 12-tap (Ultra) pipelines (`fc_at_taps`) with `pm_at_simple_vs`.
- **Haze composite (`pm_at_composite_fs`)**: specialized Overworld production pipelines (`fc_at_ow`, `fc_at_shafts`, `fc_at_bloom`) to strip Nether/End/Underwater/Debug code; interpolated `p.invVP * float4(ndc, 0.0, 1.0)` in `pm_at_vs` for exact 1-FMA reconstruction (`in.a + invVP[2] * z`); precomputed height-fog `rhoEff`, `fogInv`, and `shaftCol` on CPU (`PMAtCompEx`); reused `vf` across haze and shafts, skipped haze work when `vf >= 1.0` or `vis == 0.0`, and fast-pathed sky pixels when shafts are inactive.

## Optimization pass: water and sun (no visible change)

Offline measurements at 2940 x 1846 on the M5 (Metal 4), interleaved A/B, minimum of the run medians (the GPU is shared with other work, so medians are
noisier). The water scene is `tools/test_shaders_water.m` with `PM_WATER_FOREST=14 PM_WATER_YAW=0.05`: a lake with a tree covered shore and rolling hills
(the plain scene has too little geometry for the SSR to be representative). The sun numbers are `tools/test_shaders_sun.m` (`PM_SUN_PERF_ONLY=1 PM_SUN_BIG=1`).

Water, what changed (the look is the approved one: see the check below):

- **Body sky light once per frame**: the 9 upward and 4 sun side hemisphere taps of the water body, and the cloud transmittance taps toward the sun and the moon, were
  evaluated for every water pixel. They are the same for all of them, so `pm_wa_vs` (a vertex stage with 3 invocations) evaluates them (same sampler, directions and
  accumulation order) and hands them to the fragment stage flat. The hemisphere map is bound to the vertex stage too (texture 3, buffers 0 and 1). Water
  pass (forest scene, 3 interleaved repeats, minimum, Metal 4 / Metal 3): Medium 2.65 to 1.76 / 2.66 to 1.65 ms, High 8.07 to 6.02 / 7.24 to 6.07, Ultra 8.14 to 6.11 /
  7.09 to 6.32 (the High and Ultra gain also comes from the cheaper shading, not from the SSR march). The result can differ from the per pixel evaluation by one code on a few pixels (float
  rounding of the hoisted sum).

Rejected, because the graded output changed (the owner rule is no visible change):

- **SSR walk start four levels up with a 10 level Hi-Z pyramid**: about 2.6 ms faster on the High and Ultra water pass, but the 96 step cap and the per step
  offsets mean the start level changes which samples are taken. Graded 8-bit output, 2940 x 1846, six frame moving sequence: Ultra 128 to 170 pixels per frame at
  3 or more codes (max 197), High 84 to 120 (max 205), and the positions move every frame, so it sparkles in motion.
- **Early out for rays heading back to the camera**: exact on paper, but it changes the generated code and with it some hit decisions (Ultra: up to 109 codes).
- **A taller Hi-Z pyramid with the walk start unchanged (8, 9, 10 levels)**: faster, but not exact (see the table below). The pyramid stays at 7 levels.

Look check (`tools/test_shaders_water.m` with `PM_WATER_SEQ=dir`, `PM_WATER_FOREST=14`, run once per build, then compare the .rgba8 files): graded 8-bit output at
2940 x 1846, six frame moving sequence (pan and pitch), golden hour and rain, Medium, Ultra and High, Metal 3 and Metal 4, against the build before this pass:
maximum 1 code and 0 pixels at 2 or more codes on all 36 frames (at most 8 pixels differ by 1 code per frame, from the hoist). Hi-Z level count with the walk
start unchanged, same check, 2 or more codes over the 36 frames: 7 levels 0 pixels, 8 levels 520, 9 levels 676, 10 levels 684 (max 90 codes).

## Sun relight split pipeline (built, bit exact, rejected: slower)

Idea (from the offline challenger): the relight cost is register pressure from the rare leaf and general search paths, so a lean pipeline for the uniform, plant fast and
coplanar pixels plus the full one for the rest should win. Built and measured on the real shader: the lean relight is the same function with a function constant that
compiles out the leaf search, the general texel search and the far foliage walk, and discards those pixels (the far test is a prefix of `sun_far_leaf_block` that
returns false only when the full walk would). Both draws sit in one render pass; the lean draw marks the pixels it settled in a memoryless Stencil8 (tile memory, never
stored), the full draw runs where the stencil is not set.

- **Exact**: PM_SUN_REF_TOL=0 against the unsplit build, Medium, 2940 x 1846, Metal 3 and 4: 0 of 16281720 channels differ in the final color, the visibility view and the AO view.
- **Slower**: relight pass, 5 interleaved runs, Metal 3 / Metal 4 medians: Medium 2.29 / 2.29 ms unsplit vs 2.74 / 2.74 split (+19 %); High 2.44 / 2.42 vs 2.76 / 2.77 (+14 %).
- **Why**: the lean draw alone takes 1.55 ms (62 % of the unsplit 2.5 for 58 % of the pixels), the full draw on the rest 1.2 ms, so even with no overhead the sum (2.7) is
  above the unsplit pass. Per pixel the lean pixels are not cheaper than the average pixel; the cost is not occupancy. Ablations of the lean draw: return after the surface 0.15,
  after classification 0.96, plant path (wall test: 5 depth reads and a voxel probe) 0.4 of it, AO upsample 0.22, far walk prefix 0.05. Deferred pixels also pay the
  prelude twice (once per draw). A tile or indirect routing would not change this: the work per surviving pixel is the same.
- The patch is not kept in the tree. Next real levers are exact savings inside the leaf and general paths, not routing.

## Sun: profile (not optimized further in this pass)

Medium relight is 2.27 ms; ablations (sun bench): depth and surface reconstruction 0.23 (the full screen color read and write alone), classification and
visibility 0.6 to 1.1 (of which the four texel reads of the 2 x 2 shadow neighbourhood 0.27), the AO upsample 0.24 to 0.39, lighting arithmetic 0.4. A terrain with
no trees or plants costs 1.6 to 1.95 ms: the common path, not the foliage, dominates. The LUT lookup, the `pow`, the plane check read and the fog terms are each below
0.04 ms. High sun trace 2.46 ms: the voxel walk 1.48, contact shadows 0.26, classification and the AO downsample 0.7.

## Wind Strength

**Wind Strength** controls leaves, vines and plants together from Low through Ultra. The slider runs from Off (0%) to 200%, with 100% as the default.
Changing presets preserves the value. Legacy `shadersWaving=off` maps to zero, unless the saved preset is Off (up to 1.1.2 the Off preset also saved the toggle as off).
Both former enabled modes keep their saved strength. Saving a preset settles the legacy key into `shadersWindStrength` against the old preset.
Editing the slider saves `shadersWindStrength` and removes the legacy key. At zero, with Shaders Off or with `-Dpuremetal.shadersWaving=false`,
the renderer skips wind setup and uses the stock terrain pipelines.


- **Patch** (`WavePatch`, text patch of the SPIRV-Cross MSL, like `WaterMarkPatch`, so the GLSL Fast Terrain and canonical-shader proofs still see stock shaders):
  the vertex stage gets two buffers (the sprite class grid at 30, the per frame block at 27) and only the clip position changes,
  `float4(pos, 1.0)` to `float4(pos + pm_wave_offset(...), 1.0)`. Fog distance, light, color and texture coordinate keep their stock values, so the stock fragment
  stage (or the light packing one) is reused. Vanilla core/terrain and Sodium block_layer_opaque, the solid and cutout (plain no-blend) shapes; the translucent and
  OIT shapes never wave (leaves and plants are cutout). The variant is a second vertex function and state per pipeline (`MetalPipeline.waveState`, built on a
  worker like the light packing and water variants, never while Off; also built from the light packing functions in the packing window); until it is built the
  draw uses the stock state, so nothing is skipped or stalled. Compiled from the real translated shaders (tools/DumpTerrainMsl.java, the game's device macros;
  `TestWavePatch` patches all 17 vanilla and Sodium vertex stages, `test_shaders_wave` compiles them with Metal).
- **Identification** (`WaveSprites`): at runtime, per block state, the particle sprite of its model in the block atlas (a retextured pack just moves the
  rectangle). A leaf is a state in `#minecraft:leaves` (modded leaves that join the tag wave too); a plant is a `VegetationBlock` (not seagrass, kelp, fungi, roots,
  lily pads, dripleaves, petals, corals). The rectangles are rasterized into one byte per atlas texel (`WavePatch.paintRect`): 0x80 leaf, 0x40 + 6 bit height for a
  plant (63 at the top of the sprite, 0 at its base; a tall plant's lower half 0..31, upper half 32..63, so the pair bends as one stalk). The atlas keeps at least
  one padding texel between sprites, and the far edge texel is painted, so a quad corner exactly on the sprite edge reads its own sprite. Rebuilt after a
  resource reload. Blocks that are neither tagged nor vegetation (most modded blocks) stay still.
- **Wind** (`WaveWind`, the shader helper in `WavePatch.helperSource`): three travelling waves of world position (wavelengths 44, 20 and 15 blocks, 0.27, 0.55 and
  0.95 Hz) and a gust envelope (114 blocks, 0.10 Hz, 0.24 to 1.0), integer wave numbers per 256 blocks, so the field is periodic in 256 blocks and the shader only
  needs the camera position mod 256 (double precision on the CPU, exact at any distance from the origin). Mostly downwind (25 degrees), a little crosswind
  flutter. Peak sway at rest: leaves 0.045 blocks (plus 0.012 vertical), plant tips 0.09 plus a 0.25 lean (so up to 0.11), weight (height)^2 for plants. Rain
  and thunder scale only the amplitude: x(1 + 0.45 rain + 0.35 thunder), 1.8 at most; never a frequency or a phase, so weather never retimes the sway.
  Plant and leaf sway fades from 40 to 72 blocks. LOD meshes stay static.
- **Time**: the real time clock wrapped to 4096 s, every frequency a whole number of cycles per 4096 s, phases computed in double precision on the CPU, so the wrap
  is seamless (0.0025 blocks of change in 0.02 s at the seam, the same as anywhere) and the game time (paused, frozen, /time set) never matters.
- **Rigid blocks**: the offset is a continuous function of world position, so two vertices at the same point always move together: no gap opens between faces or
  between blocks, by construction. It is not piecewise constant per block (that would need a block id per vertex, which neither vanilla nor Sodium vertices carry):
  two vertices one block apart differ by at most 0.0076 blocks (17 % of the sway), a block shears by under a hundredth of its size.
- **Motion vectors (MetalFX Temporal), a limit**: the renderer builds motion vectors from the depth buffer and the previous view-projection only (camera motion,
  `pm_tx_motion`), there is no per vertex velocity attachment, so a swaying vertex has the motion of a still one. Using the previous frame's wind time would
  need a velocity target written by the terrain draws (a second color attachment on every terrain pipeline) or a class mask the motion kernel can read; neither
  exists and adding one touches every terrain pipeline, so it is not done. Mitigation: the sway is slow and small. Worst error per 60 Hz frame at 1080p, 70 degrees,
  in a thunderstorm (strength 1.8): leaves 1.61, 0.77, 0.38, 0.20, 0.10 px at 2, 4, 8, 16, 32 blocks; plant tips 3.11, 1.49, 0.72, 0.38, 0.19 px (half of that in
  calm weather). At render scale 100% there is no temporal scaler and none of this applies. Below 100% a plant tip within 3 blocks may show a faint soft edge.
- **Shadows** on Medium through Ultra use the same staged wind phases, weather strength, 1.5 leaf cap and 40 to 72 block distance fade as the vertex shader.
  Each nearby leaf block samples the wind at its centre. Projecting the displaced mask along the light ray and interpolating the four nearest mask bits
  moves the dapple smoothly. Mask motion fades out as the shadow footprint spans 0.9 to 2 leaf texels.
  On nearby terrain, a separate foliage ray moves the canopy outline while solid blockers stay fixed. It estimates the wind three blocks
  above the receiver along the light ray and fades the displacement from 20 to 32 blocks away. Individual leaf masks apply only the remaining
  difference in wind. Both filter passes carry the moving leaf flag with each contributing blocker, so the static edge check
  cannot sharpen just one side of the moving shadow. Leaf receivers retain their stable self-shadow sampling.
  Flat leaf litter (voxel 27) sits 1/64 block above the floor. The trace and relight give that layer the upward face and
  use the supporting plane for shadow tests to prevent side lighting at cutout edges when the sun is low.
  A missing sprite grid, disabled wind or missing frame flag uses static coverage. `PM_SUN_WIND_ONLY=1` in the sun test checks both trace paths.
- **Vertex cost** (excludes shadow tracing). `test_shaders_wave` bench, 3 million vertices of random position and sprite, a quarter of them waving, 1 pixel scissor: stock 12.33 ms,
  with Waving Leaves 12.33 ms (+0.001 to +0.009 ms, within noise), Metal 3 and Metal 4, so near zero per frame (a heavy frame is 1 to 2 million terrain vertices).
  The cost is one byte load from the class grid per vertex plus three sines for the waving ones.
- **Tests**: `TestShaderToggles` (option, presets, persistence, greying, Apply staging), `TestWaveWind` (clock wrap, strength, camera wrap, grid rasterizer),
  `TestWavePatch` (all real vertex stages patch, only the signature and the clip position change), `test_shaders_wave` (Metal 3 and 4 with the debug layer: compile,
  displacement zero on every other sprite and bounded on leaves and plants, anchored bases, rigidity, continuity in time and across the wrap, the 256 block
  period, motion error, an end to end draw of the real vanilla vertex stage through `pm_pass_bind_wave`, cost), and unchanged: `test_shaders_off_identity`,
  `test_shaders_sun`, `test_shaders_flicker`, `test_shaders_light`, `test_terrain_probe`, `test_shaders_water`.

## Optimization pass: sky, grading, underside (review fixes)

- The MLP compute GTAO and tiled AO blur (18eed36) were reverted: a different AO algorithm and 32 to 41 % slower on Metal 3.
- Underside TIR early-out. The wave tile is baked from a fixed seed; its largest per-texel slope magnitude is 2.6845 (water test: the bake is deterministic). A tile
  sample, whatever the filtering (bilinear, mip, anisotropic), is a convex combination of mip 0 texels (mips are box filtered), so |g| <= 2.6845 plus the half
  float rounding (2^-11 relative). The swell slope is the sum of two rotated tile samples times 0.10 amp f2 and 0.07 amp f3, so |slope| <= (0.10 f2 + 0.07 f3) amp
  2.6845 holds exactly; the shader uses the factor 2.75 (2.4 % margin) and the bake refuses the tile (water off, logged) if a texel ever exceeds it. The rotation back to
  world axes keeps the magnitude. The loose sum of all mode amplitudes (18.55) is not used.
- Sky LUT ring. The CPU writes a slot with replaceRegion, so the slot must be idle. Several sky draws can share one submit, and Java only caps the submits in flight,
  so the number of frames in flight is not a proof. Each slot now remembers the submit that last read it and is written only once pm_completed reached that index; with
  no idle slot a one-off texture is used (released at once, deferred past its last use by the command buffer on Metal 3 and the graveyard on Metal 4).
- tools/test_shaders_water.m adds the under water moving sequence (3 sequences of 8 frames at 2940 x 1846, graded 8 bit): PM_WATER_UNDER_SEQ_OUT writes it,
  PM_WATER_UNDER_SEQ_REF compares with another build and fails at any 2 code difference. PM_WATER_NODITHER=1 grades without dither. The L1 dither LUT (204e746) uses a
  different noise pattern than the old dither, so with dither on, two builds differ by up to 2 codes at some pixels (the dither is +-1); without dither the sequence is
  within 1 code of 974cde6 everywhere.
- tools/test_shaders_sun.m: the GPU span timing checks are warnings, so the image compare always runs.
