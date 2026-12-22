# Pure Metal

A native Metal renderer for Minecraft on Apple Silicon Macs with built-in shaders. Vanilla visuals and much higher FPS on Apple's Metal API instead of OpenGL, or turn on **Shaders** for real shadows, volumetric clouds and reflective water.

[Shaders](#shaders) · [Install](#install) · [Performance](#performance) · [Requirements](#requirements)

![Pure Metal Shaders: cherry grove at sunset with light shafts](docs/gallery/0-shaders-cherry.webp)

- **[Shaders](#shaders):** Built in and optional, from Low to Ultra: real sun shadows, a real sky with sunsets, volumetric clouds with cloud shadows, reflective water, glow and light shafts. High and Ultra add aurora nights, rainbows after rain, wet ground and colored block lighting. Off costs nothing.
- **Faster terrain:** [Fast Terrain](#fast-terrain) (macOS 15+) and [Terrain LOD](#more-options) at render distance 16+, on by default. Fast Terrain cuts terrain GPU work roughly in half with the same visuals, and Terrain LOD simplifies distant blocks and foliage.
- **[Smoother chunk loading](#smoother-chunk-loading):** Cuts stutter while exploring and flying, plus optional **Faster World Generation** for singleplayer. Paces background chunk builds and finishes terrain uploads between frames.
- **MetalFX:** Optional [Render Scale](#render-scale) with MetalFX Temporal upscaling, an Auto mode, and MetalFX anti-aliasing at 100%.
- **HDR Highlights:** Makes the sun, bright sky, lava, and glowing blocks brighter on HDR Mac displays without boosting menus or the HUD (optional).
- **Frame pacing & battery:** Tear-free uncapped FPS by default (macOS shows only completed frames on each refresh), optional **Smooth Frame Pacing** with VSync, and **Battery Saver** to keep your Mac cooler.
- **Mod support:** Works on **Fabric** and **NeoForge** with **Sodium**, **Sodium Extra** and [Distant Horizons](#distant-horizons), including **Lite LOD Shaders** for distant terrain and water.
- **Metal 4 & F3 info:** Experimental **Metal 4** mode (macOS 26+) and native GPU % timing on the F3 screen.

## Shaders

Video Settings → **Shaders**. Built into Pure Metal, no shader pack or Iris needed. Changes apply live.

| Preset | What you get | FPS cost |
| --- | --- | --- |
| **Off** | Vanilla | None |
| **Low** | A real sky with sunrise and sunset glow, color grading and soft corner shadows (AO) | Tiny |
| **Medium** | + sun shadows and AO, volumetric clouds with cloud shadows, shaded water | Moderate |
| **High** | + sharper shadows, glow, haze and light shafts, the land reflects in water, aurora nights, rainbows, wet ground in rain, colored block lighting | Bigger |
| **Ultra** | Maximum quality everywhere | Highest |

- **Per-effect settings:** Shader Shadows, Volumetric Clouds, Water Effects, Reflective Materials (High and Ultra) and Glow and Light Shafts follow the preset, and can be changed on their own.
- **Indirect lighting** (High and Ultra with Shader Shadows on): nearby walls and floors softly reflect their color onto each other in daylight. The tint reaches farther on Ultra. Only surfaces visible on screen contribute.
- **Stained glass** (Ultra with Shader Shadows on): sunlight takes on the color of the glass it passes through.
- **Colored Block Lighting** (High and Ultra with Shader Shadows on, 60% by default): torches, lanterns, exposed ores and other light sources tint the blocks around them. Above 60%, the slider emphasizes color contrast. Set it to 0% to turn it off.
- **Glowing ores** (High and Ultra): only the colored veins glow (neutral stone stays dark at night).
- **Wind Strength** adjusts how much leaves, vines and plants sway on Low through Ultra, and how plants bend as you walk through them (first and third person). With Shader Shadows on, the dappled light under trees moves with the leaves. Set it to 0% for Off (disables both wind sway and plant bending), 100% for default movement or up to 200% for stronger wind.
- **Lighting, clouds and water:** Soft lighting, natural colors and volumetric clouds that cast shadows. Water has ripples, reflections and lighting that responds to the surface, from calm pools to flowing streams and waterfalls.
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

![Pure Metal vs Vulkan vs OpenGL with Sodium: 365 vs 262 vs 164 FPS average, 209 vs 151 vs 105 FPS 1% low](docs/gallery/1-sodium.webp)

**Minecraft 26.4, Pure Metal 1.3.0, MacBook Air M5, 2940x1846 fullscreen**

**365 / 209** = 365 FPS average, 209 FPS 1% low (the frame rate of the slowest 1% of frames). Higher is better.

*Default settings, render distance 16, VSync off, no FPS cap, Improved Transparency off. Same seed and flight route as the [benchmark JAR](docs/BENCHMARKING.md#benchmark-your-mac): a 50 second warm-up flight, then the same route measured for 30 seconds. One run each.*

| Setup | Pure Metal | Vulkan | OpenGL |
| --- | --- | --- | --- |
| Without Sodium | <strong>357</strong> / <strong>224</strong> | 246 / 107 | 68 / 46 |
| With Sodium 0.9.4 | <strong>365</strong> / <strong>209</strong> | 262 / 151 | 164 / 105 |

With Sodium, Pure Metal averages 39% more FPS than vanilla Vulkan. Without Sodium, it averages 45% more. 1% lows are more than twice as high as Vulkan without Sodium and 39% higher with Sodium, so flying and exploring feel smoother.

**[Benchmark your Mac](docs/BENCHMARKING.md#benchmark-your-mac)**

## Requirements

- macOS 14 or newer on Apple Silicon (tested on M2). Fast Terrain needs macOS 15. The optional Metal 4 mode needs macOS 26.
- Minecraft 26.4 or 26.4.1 with Fabric or NeoForge (NeoForge 26.4.0.2-beta or newer; NeoForge 26.4 is still in beta)
- Java 25 (ARM64 / Apple Silicon build, not Intel/Rosetta)
- Sodium and Sodium Extra (optional)

## Install

Download the Fabric or NeoForge jar from the [releases page](https://github.com/imCinq/Pure-Metal/releases) and put it in your `mods` folder. Leave Graphics API on Default. Find Pure Metal settings in Video Settings or on its page in Sodium.

Still on Minecraft 26.3? Use [Pure Metal 1.1.1](https://github.com/imCinq/pure-metal/releases/tag/v1.1.1).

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

- **Render Scale:** Native, or 50 to 100%. Upscaling runs as part of the next render pass.
- **Auto Render Scale:** off by default. Lowers the scale when your GPU can't reach your FPS target and raises it when it can (100, 85, 70 or 60%). If a lower step doesn't make the game faster, it goes back up and waits before trying again.
- **Upscaler:** Bilinear (fastest), MetalFX Spatial (sharper) or MetalFX Temporal (sharpest, steadiest image below 100%). At 100%, MetalFX Temporal shows as "Native + AA".
- **MetalFX Output Size:** Half (default) or Full, for large displays without HiDPI, like a 4K monitor at native resolution. Half keeps MetalFX Temporal below 100% faster than native there.

## More options

- **Terrain LOD** (on at render distance 16+): simplifies distant terrain, leaves, plants and water.
- **F3 screen:** shows the renderer, GPU, render scale, Fast Terrain, HDR status and the Distant Horizons path.

Miscellaneous:
- **Faster World Generation** (singleplayer): caps FPS while nearby chunks are still loading, so they build faster.
- **Battery Saver:** caps FPS at 60, or 30 while your Mac is hot.
- **HDR Highlights:** makes the sun, bright sky, lava and glowing blocks brighter than normal white on screens with HDR headroom, without boosting menus or the HUD. With Shaders on, highlights of every color respond to scene brightness. Native rendering and upscaling can retain differences between lights that look equally white in SDR. Toggles live without restarting, and turns itself off on screens without HDR and while Battery Saver is on.
- **Smooth Frame Pacing** (needs VSync): shows frames at an even pace.

Experimental:
- **Color Space:** sRGB keeps Minecraft's standard colors. Display P3 can bring back the more saturated look from before 26.2 on wide-gamut screens.
- **Metal 4** (macOS 26): about as fast as Metal 3 with shaders off since 1.3.1. Still experimental.
- **High Refresh Boost** (200 Hz+ displays, VSync off): shows frames as soon as they are ready. May tear.

## Distant Horizons

**Distant Horizons** runs on Metal on **Fabric** and **NeoForge**, on by default. DH **3.4.1** has been visually tested. Other DH versions run too as long as they keep the parts Pure Metal relies on; F3 then shows an "untested version" note. Keep DH's rendering engine on **AUTO**. Distant terrain may take time to generate.

**Lite LOD Shaders:** Pure Metal's built-in shaders light distant terrain with sun and sky light, and give distant water animated waves, sky reflections and sun glints. With volumetric clouds on, Pure Metal draws its own clouds instead of DH's blocky clouds.

If a DH version changes those parts, Pure Metal falls back to the normal backend and doesn't use Metal while DH is installed. To turn the support off, see [JVM options](#jvm-options).

![Distant Horizons](docs/gallery/3-distant-horizons.webp)

## Known limitations

- Iris and other shader mods are not supported, including together with Distant Horizons. Use the built-in [Shaders](#shaders) instead.
- Shaders need the Metal renderer; they are unavailable while another mod has turned Metal off.
- Metal 4 is optional, experimental and off by default. Since 1.3.1 it is about as fast as Metal 3 with shaders off; Metal 3 stays the recommended mode.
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
| `-Dpuremetal.residentModels=true` | Experimental (Metal 3 only): keeps closed chest and shulker box geometry on the GPU |
| `-Dpuremetal.terrainTrim=true` | Experimental (without Sodium or Shaders): trims hidden groups of vanilla terrain faces |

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
