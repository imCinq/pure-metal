# Shaders: design

Status: design v3, 2026-12-03. Merges design review 1 (GPT-6.2 Sol), v2 reviews (GPT-6.2 Sol, Gemini 4 Neon) and research
of the reference repo github.com/GaelQuinta/minecraft-metal-shaders (ideas, parameters and documented pitfalls only; none of
its code is copied; every shader here is written for Pure Metal). Target release 1.0.0. Setting: Visuals > Shaders
(Off/Low/Medium/High, default Off).

## Goal and bar

The look of top shader packs (Complementary/BSL class): real sun shadows, warm sunlight with cool sky fill, water with
reflections, volumetric clouds, a real sky, color grading, plus AO, glow, haze and light shafts. Bar: "must be perfect".
No shimmer, crawling noise, halos, banding, ghosting, light leaks, acne or peter-panning; correct in every dimension,
weather and time of day; stable at every Render Scale and with MetalFX Temporal; Off is byte-identical to today with zero
cost. The old "textures and colors stay vanilla" tooltip is dropped; the final tooltip is written from what ships.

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
| P3 | HdrHighlights.endWorld (after upscale) | HDR mask uses the pre-tonemap weight from P2b plus the bloom halo |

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
  stage after the cutout discard, write alpha = packed value: bit 7 = 0, 4 bits sky (0..15), 3 bits block (0..7, 7 = 14..15).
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
- block3 = block >= 14 ? 7 : (block * 6 + 6) / 13, so 7 means exactly 14..15 (emissive); decoded block = 15 for 7, else (block3 * 13 + 3) / 6 (error 1).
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
- Respect the Brightness (gamma) option so shadow contrast stays consistent from Moody to Bright.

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

### Phase 4 as built (differences from the design above)

Code: visual/SunModel.java (sun and moon direction, color, fades), visual/SunPass.java (native parameter block, 304 bytes), ShaderPasses.captureFrame /
prepareSun (per frame inputs), backend/MetalShaders.segmentLight / standaloneLight (sun overloads), native pm_shaders_sun_pass in puremetal.m (four passes:
half resolution trace, two filter passes, full resolution relight). Medium and High only: Shaders.shadows() is false at Off and Low, so there is no
captureFrame, no prepareSun and no native call, only flag checks (-Dpuremetal.shadersShadows=false forces it off for A/B). Overworld only (OVERWORLD skybox,
sky light, atmospheric or no fog); the Nether and the End keep today's image. Tests: tools/test_shaders_sun.m (Metal 3 and 4, debug layer, 16 million checks),
tools/TestSunModel.java (a full day, tilt, fades, moon, weather, parameter layout).
- Normal: from depth differences (the neighbor with the smaller view depth step on each axis, so edges do not smear), snapped to the axis when one component
  exceeds 0.93 (voxel worlds are mostly axis aligned). Bias: 0.015 + 0.0006 w along the normal and 0.005 + 0.0003 w toward the sun (w = view depth), so the
  receiver never starts inside its own voxel; the start voxel of a full cube is skipped by tMin (no acne at 2, 3, 6 and 15 degrees, tested), leaves start from
  their own voxel exit so a leaf does not shade itself.
- Trace: the shared vox_trace_ex (coarse grid, then the volume, shape boxes) up to the volume edge, then the heightmap (R16Uint, 112 steps of at least 1.5
  blocks, blocked when the ray is more than 0.35 below the stored height; it only starts 2.5 + 0.02 w blocks out so the receiver's own column never shades
  it). Unknown (unloaded) columns count as empty (they never block) and flag the pixel in the trace output. Leaves use a world-locked hash mask (hash of the
  world voxel and a 4x4x4 sub-cell, 62 % of the sub-cells solid, sub-cells along the entry axis collapsed), so the dapple never crawls with the camera or the jitter.
- Contact shadows: 8 depth steps over 2.6 blocks toward the sun, per world cell hash jitter (stable per position, not per screen pixel), only where the voxel
  trace found the pixel lit (min() with the voxel result), strength 0.85. A blocker is accepted only when it is nearer than the receiver and the voxel at its
  place is empty (the voxels already hold the rest), or the pixel is an entity (no light data).
- Filter: the design said A-Trous 5x5; as built it is 3x3 at steps 1 and 2 (measured 4x cheaper than 5x5; the radius cap is 3.5 half resolution pixels,
  so the reach is the same as before the clamp). Radius = blocker distance x 0.021 (effective sun tangent) x pixels per unit / distance x 0.25, at least 0.6
  and at most 3.5 half pixels: sharp at the contact, softer far away. Weights: plane distance, normal^8, sky light, and a per tap radius gate. The upsample
  is joint bilateral over the 4 nearest half resolution texels (plane, normal, sky light), with a plain bilinear fallback when every weight is 0.
- Relight (ratio form, so the Brightness option and the vanilla lightmap stay exact): the pass evaluates vanilla's own lightmap function (ambient, sky, block,
  night vision, darkness, boss, gamma curve) with the pixel's sky and block level, once as vanilla did (Lold) and once as the new light (Lamb + sun), and
  multiplies the world color by R = (Lamb + sun x shadow x max(N.L, 0)) / Lold x face fix. The gamma curve is applied to the ambient part only, so the sun
  term can exceed 1 (RGBA16F). Ambient: sky fill scaled by 0.10 + 0.10 (N.y 0.5 + 0.5) (hemisphere) and tinted (0.90, 0.97, 1.08) by dayness. Face shade
  fix: 80 % of the axis shade undone times dayness, but only where block light does not dominate (weight wB = block luma / old light luma), so torches keep
  their vanilla look. Gates: sky light smoothstep(4, 9) for the sun term, smoothstep(0, 6) for the whole relight (sky 0 is unchanged to the last bit, tested),
  and (1 - vanilla fog factor from the same environmental and render distance fog the shader reproduces).
- Foliage: leaf voxels (flag stored in the half resolution normal's w channel) get wrapped diffuse (ndl + 0.4) / 1.4 and forward scatter pow(dot(V, L), 4) x
  0.6 with a yellow green tint.
- No light data (entities, block entities, hand later): the shadow from the trace and the neutral relight, with the sky exposure estimated from the
  heightmap column (open when the pixel is within 0.25 blocks of the stored height, unknown outside the heightmap means unchanged).
- Review fixes (second round): (1) the upsample never falls back to samples of another surface: when every tap is rejected, the nearest tap on the pixel's own
  plane (within 1.5 tolerances, normal agreeing) is used, otherwise that pixel is traced at full resolution (about 1.2 ms in the dense benchmark scene). (2) The
  sun/moon switch happens only while both lights are exactly 0: the moon is gated by the sun's elevation (0 above -3 degrees, full 5 degrees lower), weather cannot
  move the switch, so no direction or shadow floor pop at dusk and dawn. (3) The heightmap stores the first free layer + 1 (VoxelFeed: getHeight is the highest
  occupied block, so +1 for the top face; the extra +1 keeps 0 as the unknown sentinel and an empty loaded column reads 1); the shader subtracts 1. (4) The heightmap
  lookups floor the window-local coordinate first and add the integer window origin afterwards (tested at X 29,999,872). (5) The relight corrects the surface part
  of the framebuffer only (surface = color - fog color x fog factor; the fog color is in the parameter block, 320 bytes): the fog contribution is untouched, tested.
  (6) A heightmap hit before the volume reports its real distance (blur radius follows it). (7) WorldHdr.prepareFrame releases the sun targets when Shaders stays on
  but shadows turn off (Medium to Low), with the deferred native release.
- Soft shoulder: values above 0.92 compress with 0.08 (1 - exp(-over / 0.08)) in the relight pass itself (never darker than the input); the resolve stays
  a clamp.
- Constants (SunModel): tilt 0 degrees by default (design value 30, test it with -Dpuremetal.sunTilt=30; see the tilt note below), minimum trace elevation 2, fade -3..+5 degrees, sun intensity 1.05 (sunlit top face about 1.1
  with the fill, about 4 to 5x the sky fill), moon 0.12 x phase brightness (0.25..1), moon shadow floor 0.75, cool moon color (0.55, 0.68, 1.0), sun color
  from (1.0, 0.52, 0.24) near the horizon to (1.0, 0.94, 0.82) above 35 degrees, extinction 0.45..1 over 0..25 degrees, weather (1 - 0.85 rain)(1 - 0.4 thunder).
- Tilt: the vanilla sun sprite stays on the untilted path until the analytic sky of phase 6 draws the disc itself, so a tilted shadow path would disagree with
  the visible sun by up to 30 degrees at noon. The default tilt is therefore 0 for now. Phase 6 must raise SunModel.DEFAULT_TILT_DEGREES to 30 when it draws the
  sun from SunModel (same direction as the shadows).
- Temporal stability: no temporal accumulation (not needed). The shadow depends on world position only (the leaf hash is world locked, contact
  jitter is per world cell), so under projection jitter the edge stays put (tested offline with 4 sub-pixel jitters: edge spread 0.03 blocks).
- Debug views: -Dpuremetal.shadersDebug=shadow (visibility, white lit), normals (rgb = n * 0.5 + 0.5), relight (R x 0.5).
- GPU timing: each pass has its own label ("Pure Metal sun trace", "sun filter", "sun relight") in the pass timing path (-Dpuremetal.passTiming); a debug
  only once per second line logs the encode cost.
- Measured on an Apple M5 at 2560 x 1440 on a dense synthetic terrain with 400 trees, sky light 15 everywhere (corrected benchmark: the packed light alpha is restored
  before every sample; the first version measured the no-light-data path by mistake and reported 5.3 ms): trace 1.8 ms (voxel trace and contact), filter 0.9 ms
  (two passes), relight 4.5 to 4.8 ms, about 7.3 ms in total on Metal 3 and 4. The target of about 2 ms is NOT met. As built after the review: the final filter pass
  writes one 128 bit texel per half resolution pixel (visibility, sky, half float position, octahedral normal, leaf and valid bits) so the upsample does 4 reads
  instead of 12 (saves about 1.2 ms, which the full resolution fallback of fix (1) takes back in this scene); identity results return before the upsample (sky
  light 0, fully fogged, untagged pixels below the heightmap's open sky, relight flag off); the contact march rejects steps with the depth already read and only
  reconstructs a position for a step that passes the depth test. No look changing shortcut was taken.
- Memory at 1440p: five half resolution targets (RGBA16F x3, RGBA8Snorm, RGBA32Uint) about 41 MB, all released when shadows turn off.
- Not verified without the game: the look (constants are tuned by reasoning and the offline scenes only), MetalFX Temporal ghosting on shadow edges, behavior
  with real chunks loading (flicker of the unknown flag), rain and thunder values from the real level, the cost on real scenes and on a base M-series GPU, the
  OIT standalone path, Sodium and Distant Horizons together.

## Ambient occlusion

GTAO at half resolution on Medium and High, coverage-aware (nearest depth per 2x2, depth + normal rejection, full-res fallback
at discontinuities), radius 1.25 blocks, thickness heuristic, depth- and normal-aware blur, strength 0.6, never below 60 % of
the pixel (vanilla AO is already baked). Not on sky, emissive (block light 7) or far pixels.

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

## Atmosphere (P2a)

- Analytic sky on sky pixels in P1: Rayleigh/Mie single scattering (small per-frame LUT), sun and moon corona, matched to
  vanilla sky and fog colors and weather; reused for reflections and cloud lighting.
- Aerial haze by distance and height, tapered by vanilla fog; sky glow around the sun.
- Light shafts: march at reduced resolution using a low-res sun-visibility volume (derived from the voxel volume) and cloud
  transmittance, not a voxel DDA per step; per-texel step offsets, depth-matched history taps, unjittered final pass (flicker
  lessons from the reference).
- Dimension looks: Nether ember haze and glow, End violet ambient; no sun features there.

## Post (P2b) and grading

- Bloom: 6 levels, Karis-averaged first level, 13-tap down, tent up, energy-conserving composite; sources are the emissive
  light data (block light 7), the sun and the HDR range above 1.0.
- Filmic curve with toe preserved, white balance per time of day (warm sunrise/sunset, neutral noon, cool night), gentle
  saturation, optional slow auto exposure; triangular dither once into 8 bits.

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
5. GTAO. 6. Analytic sky and grading. 7. Volumetric clouds and cloud shadows. 8. Water (sideband, P1.5, SSR).
9. Haze, shafts, bloom, dimension looks. 10. Presets, tooltip (rewritten from what ships and short enough to fit Sodium's
tooltip box; the phase 0 text is cut off there and still says colors stay vanilla), tuning, performance, full review, owner sign-off.
Phase 1 also adds a one-time Java log line when the segment first runs (the phase 0 stats line needs device labels and NSLog,
so the 2026-12-03 launch could not prove the probe ran; the image was unchanged).
Each phase: implement, offline test, in-game owner check, review, local commit.
