# Pure Metal

A native Metal renderer for Minecraft on Apple Silicon Macs, now with built-in shaders. Vanilla visuals and much higher FPS on Apple's Metal API instead of OpenGL, or turn on **Shaders** for real shadows, volumetric clouds and reflective water.

[Shaders](#shaders) · [Install](#install) · [Performance](#performance) · [Requirements](#requirements)

![Pure Metal Shaders: cherry grove at sunset with light shafts](docs/gallery/0-shaders-cherry.webp)

- **[Shaders](#shaders):** Built in and optional, from Low to Ultra: real sun shadows, a real sky with sunsets, volumetric clouds with cloud shadows, reflective water, glow and light shafts. Plus **Waving Leaves**. Off costs nothing.
- **Faster terrain:** [Fast Terrain](#fast-terrain) (macOS 15+) and [Terrain LOD](#more-options) at render distance 16+, on by default. Fast Terrain cuts terrain GPU work roughly in half with the same visuals, and Terrain LOD simplifies distant blocks and foliage.
- **[Smoother chunk loading](#smoother-chunk-loading):** Cuts stutter while exploring and flying, plus optional **Faster World Generation** for singleplayer. Paces background chunk builds and finishes terrain uploads between frames.
- **MetalFX:** Optional [Render Scale](#render-scale) with MetalFX Temporal upscaling, an Auto mode, and MetalFX anti-aliasing at 100%.
- **HDR Highlights:** Makes the sun, bright sky, lava, and glowing blocks brighter on HDR Mac displays without boosting menus or the HUD (optional).
- **Frame pacing & battery:** Tear-free uncapped FPS by default (macOS shows only completed frames on each refresh), optional **Smooth Frame Pacing** with VSync, and **Battery Saver** to keep your Mac cooler.
- **Mod support:** Works on **Fabric** and **NeoForge** with **Sodium** and [Distant Horizons](#distant-horizons), including **Lite LOD Shaders** for distant terrain and water.
- **Metal 4 & F3 info:** Experimental **Metal 4** mode (macOS 26+) and native GPU % timing on the F3 screen.

![Pure Metal vs OpenGL with Sodium: 315 vs 117 FPS](docs/gallery/1-sodium.webp)

## Shaders

Video Settings → **Shaders**. Built into Pure Metal, no shader pack or Iris needed. Changes apply live.

| Preset | What you get | FPS cost |
| --- | --- | --- |
| **Off** | The vanilla look | None |
| **Low** | A real sky with sunrise and sunset glow, and color grading | Tiny |
| **Medium** | + sun shadows and AO, volumetric clouds with cloud shadows, shaded water | Moderate |
| **High** | + sharper shadows, glow, haze and light shafts, the land reflects in water | Bigger |
| **Ultra** | Max quality everywhere | Highest |

- **Per-effect settings:** Shader Shadows, Volumetric Clouds, Water Reflections and Glow and Light Shafts follow the preset, and can be changed on their own.
- **Waving Leaves:** leaves, or leaves and plants, sway gently in the wind (any preset from Low).
- **Lighting, clouds and water:** Softer lighting and less saturated colors, cleaner cloud edges with less ghosting, and steadier cloud shadows as the sun moves. Water has smoother ripples, reflections and shorelines, with more natural lighting underwater and on waterfalls.
- Works in the Nether, the End and underwater, with and without Improved Transparency and Sodium, on Metal 3 and Metal 4.

![Pure Metal Shaders: autumn forest at sunset with volumetric clouds](docs/gallery/4-shaders-sunset.webp)

**Pure Metal vs [Metal Shaders](https://github.com/GaelQuinta/minecraft-metal-shaders) (M5 Air, 2940x1846)**

*Ultra in both, native resolution (no dynamic resolution), VSync off, Improved Transparency on, render distance 16. Same world, same 20 second spectator flight and time of day, one run each. Metal Shaders runs without Sodium, since the two are incompatible.*

| Renderer | Avg FPS | 1% low |
| --- | --- | --- |
| Pure Metal 1.0.0 + Sodium | <strong>54.9</strong> | <strong>50.1</strong> |
| Pure Metal 1.0.0 | 48.0 | 42.5 |
| Metal Shaders 2.0.1-alpha | 41.6 | 35.3 |

## Performance

*Default settings, render distance 16, VSync off, no FPS cap. Every run starts at the same spot and view: 8 seconds of warm-up, then 20 seconds measured. Medians of 3 runs in alternating order.*

**With Sodium (v0.6.0, M5 Air, 2940x1846)**

| Renderer | Avg FPS | 1-in-50 slowest frame (p98) | 1-in-200 slowest frame (p99.5) |
| --- | --- | --- | --- |
| Pure Metal | <strong>315</strong> | <strong>5.2 ms</strong> | <strong>6.4 ms</strong> |
| OpenGL | 117 | 11.0 ms | 11.9 ms |

**Without Sodium (v0.4.5, M2 Air, 3420x2148)**

| Renderer | Avg FPS | 1-in-50 slowest frame (p98) |
| --- | --- | --- |
| Pure Metal | <strong>147</strong> | <strong>7.1 ms</strong> |
| OpenGL | 58 | 25.0 ms |

**Pure Metal vs mcopt (v0.4.5, M2 Air, 1920x1080)**

*mcopt runs without Sodium, since the two are incompatible.*

| Renderer | Avg FPS | 1-in-200 slowest frame (p99.5) |
| --- | --- | --- |
| Pure Metal + Sodium, 50% scale | <strong>453</strong> | <strong>3.0 ms</strong> |
| mcopt | 438 | 3.2 ms |
| Pure Metal + Sodium | 352 | 3.3 ms |
| Pure Metal | 216 | 5.0 ms |
| OpenGL (no Sodium) | 60 | 23.7 ms |

**Pure Metal on different Macs (more coming soon)**

*Minecraft 26.3, no Sodium, render distance 16, fullscreen at each Mac's native resolution, VSync off, no FPS cap. M2 ran at 50% LOD, others at the default. Same seed and flight route for all: a warm-up lap, then 30 seconds measured. Results other than M2 Air and M5 Air were provided by third-party testers.*

| Mac | Pure Metal | Avg FPS | 1-in-100 slowest frame (p99) | 1-in-1000 slowest frame (p99.9) |
| --- | --- | --- | --- | --- |
| M5 Max, 48 GB | 0.4.5 | <strong>1043.4</strong> | <strong>1.4 ms</strong> | <strong>3.2 ms</strong> |
| M3 Max, 36 GB | 0.4.5 | 669.3 | 2.7 ms | 5.6 ms |
| M5 Air, 24 GB | 0.5.3 | 337.9 | 5.2 ms | 9.7 ms |
| M2 Air, 16 GB | 0.4.5 | 200.7 | 8.9 ms | 15.0 ms |
| M1 Air, 8 GB | 0.4.5 | 182.2 | 10.1 ms | 22.4 ms |

**[Benchmark your Mac](docs/BENCHMARKING.md#benchmark-your-mac)**

## Requirements

- macOS 14 or newer on Apple Silicon (tested on M2). Fast Terrain needs macOS 15. The optional Metal 4 mode needs macOS 26.
- Minecraft 26.3 with Fabric or NeoForge
- Java 25 (ARM64 / Apple Silicon build, not Intel/Rosetta)
- Sodium (optional)

## Install

Download the Fabric or NeoForge jar from the [releases page](https://github.com/imCinq/Pure-Metal/releases) and put it in your `mods` folder. Leave Graphics API on Default. Find Pure Metal settings in Video Settings or on its page in Sodium.

## Fast Terrain

On by default, needs macOS 15. Terrain renders much faster on the GPU and looks the same.

- **Benefit:** the GPU does about half the work per frame. On a MacBook Air M2 at fullscreen, FPS went from 157 to 294 with Sodium and from 86 to 154 without it, measured with Fast Terrain switched on and off in the same session at the same spot.
- **Resource packs:** if a pack or mod changes the terrain shaders, Fast Terrain turns off on its own. Remove the pack and it comes back.
- **Status:** the F3 screen and Pure Metal's settings show `Fast terrain: On` or `Off`.

To turn it off, see [JVM options](#jvm-options).

## Smoother Chunk Loading

On by default. Keeps FPS steady while flying or exploring without Sodium, especially on fanless MacBook Airs.

- **Chunk pacing:** scales background chunk builds to your Mac's cores and temperature so sudden terrain bursts don't cause stutters. Turns off during loading screens so worlds load at full speed.
- **End-of-frame uploads:** finishes terrain uploads between frames instead of mid-frame, avoiding extra GPU work before the HUD.
- **Sound priority:** keeps sound playback from causing brief hitches when the CPU is busy (works with and without Sodium).

*Sodium already handles its own chunk building and uploads, so only the sound improvement runs alongside it.* To turn any of these off, see [JVM options](#jvm-options).

## Render Scale

Optional, off by default. Draws the 3D world at fewer pixels and scales it up. Menus, chat and the HUD stay sharp.

- **Render Scale:** Native, or 50 to 100%. Since 0.5.0 the upscale is merged into the next pass, so lower scales cost less extra work.
- **Auto Render Scale:** off by default. Lowers the scale when your GPU can't reach your FPS target and raises it when it can (100, 85, 70 or 60%). If a lower step doesn't make the game faster, it goes back up and waits before trying again.
- **Upscaler:** Bilinear (fastest), MetalFX Spatial (sharper) or MetalFX Temporal (sharpest, steadiest image below 100%).

## More options

- **Terrain LOD** (on at render distance 16+): simplifies distant terrain, leaves, plants and water.
- **F3 screen:** shows the renderer, GPU, render scale, Fast Terrain, HDR status and the Distant Horizons path.

Miscellaneous:
- **Faster World Generation** (singleplayer): caps FPS while nearby chunks are still loading, so they build faster.
- **Battery Saver:** caps FPS at 60, or 30 while your Mac is hot.
- **HDR Highlights:** makes the sun, bright sky, lava and glowing blocks brighter than normal white on screens with HDR headroom, without boosting menus or the HUD. Toggles live without restarting, and turns itself off on screens without HDR and while Battery Saver is on.
- **Smooth Frame Pacing** (needs VSync): shows frames at an even pace.

Experimental:
- **Metal 4** (macOS 26): Metal 3 is currently faster.
- **High Refresh Boost** (200 Hz+ displays, VSync off): shows frames as soon as they are ready. May tear.

## Distant Horizons

**Distant Horizons** runs on Metal on **Fabric** and **NeoForge**, on by default. DH **3.3.4** has been visually tested. Other DH versions run too as long as they keep the parts Pure Metal relies on; F3 then shows an "untested version" note. Keep DH's rendering engine on **AUTO**. Distant terrain may take time to generate.

**Lite LOD Shaders:** Pure Metal's built-in shaders light distant terrain with sun and sky light, and give distant water animated waves, sky reflections and sun glints. These are lighter versions of the nearby effects. With volumetric clouds on, Pure Metal draws its own clouds instead of DH's blocky clouds.

If a DH version changes those parts, Pure Metal falls back to the normal backend and doesn't use Metal while DH is installed. To turn the support off, see [JVM options](#jvm-options).

![Distant Horizons](docs/gallery/3-distant-horizons.webp)

## Known limitations

- Iris and other shader mods are not supported, including together with Distant Horizons. Use the built-in [Shaders](#shaders) instead.
- Shaders need the Metal renderer; they are unavailable while another mod has turned Metal off.
- Metal 4 is optional and off by default. Metal 3 is the recommended mode and is currently the faster one.
- Pure Metal is an independent project and is not affiliated with Mojang, Microsoft or Apple.

## JVM options

Add these to your launcher's JVM arguments and restart.

| Option | Effect |
| --- | --- |
| `-Dpuremetal.fastTerrainMath=off` | Turns Fast Terrain off |
| `-Dpuremetal.experimentalDistantHorizons=false` | Turns Distant Horizons support off (`FALSE` and `False` also work) |
| `-Dpuremetal.disableChunkBuildPacer=true` | Turns chunk-build pacing off (without Sodium) |
| `-Dpuremetal.maxChunkBuildThreads=N` | Sets a fixed chunk-build worker limit instead of automatic pacing |
| `-Dpuremetal.disableEarlyTerrainUpload=true` | Turns end-of-frame terrain uploads off (without Sodium) |
| `-Dpuremetal.disableThreadQos=true` | Turns sound thread priority boost off |

With Distant Horizons support off, the game runs without Metal while DH stays installed. To keep Metal without DH, remove the DH mod instead.

## Build from source

```
./gradlew build
```

Needs Xcode 26 or newer, or its command line tools (the Objective-C bridge is built with the system `clang` against the macOS 26 SDK; the result still runs on macOS 14+) and a Java 25 toolchain. The Fabric jar ends up in `build/libs` and the NeoForge jar in `neoforge/build/libs`.

Developer benchmarks (`tools/bench.py`) and building the benchmark JAR (`./gradlew benchmarkJar`) are in [docs/BENCHMARKING.md](docs/BENCHMARKING.md).

## Docs

- [Design notes](docs/DESIGN.md)
- [Benchmarking](docs/BENCHMARKING.md)
- [Changelog](CHANGELOG.md)

## Issues

Bug reports go to the [issue tracker](https://github.com/imCinq/Pure-Metal/issues). Include the Pure Metal line from F3 and `latest.log`.

## License

Apache License 2.0, see [LICENSE](LICENSE).

## Coming soon

- Sodium Extra support
- Wind Strength for Waving Leaves

Plans can change.
