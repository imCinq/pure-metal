# Pure Metal

Pure Metal is a client-side mod that makes Minecraft Java run on Apple's Metal instead of OpenGL. On Apple Silicon Macs, that means a lot more FPS. It also comes with its own shaders, which are off by default, and works with Sodium and Distant Horizons.

**Download for Fabric and NeoForge:** [GitHub](https://github.com/imCinq/Pure-Metal/releases) · [Modrinth](https://modrinth.com/mod/pure-metal) · [CurseForge](https://www.curseforge.com/minecraft/mc-mods/pure-metal)

## Install

1. Download the Fabric or NeoForge jar and put it in your `mods` folder.
2. Leave Graphics API on Default.
3. Find the settings in Video Settings → Pure Metal, or on its page in Sodium.

| Requirement | Version |
| --- | --- |
| Mac | Apple Silicon (tested on M2 and M5) |
| macOS | 14 or newer. Fast Terrain needs 15, the optional Metal 4 mode needs 26 |
| Minecraft | 26.4 or 26.4.1. For 26.3, use [Pure Metal 1.1.1](https://github.com/imCinq/pure-metal/releases/tag/v1.1.1) |
| Mod loader | Fabric, or NeoForge 26.4.0.2-beta or newer |
| Java | 25 (ARM64, not Intel/Rosetta) |

## Performance

![Average FPS of Pure Metal, Vulkan and OpenGL: 528, 324 and 154 with Sodium, 486, 282 and 64 without. 1% lows: 261, 236 and 96 with Sodium, 256, 213 and 46 without](docs/gallery/1-sodium.webp)

Average FPS / 1% low (the frame rate of the slowest 1% of frames). Higher is better.

| Setup | Pure Metal | Vulkan | OpenGL |
| --- | --- | --- | --- |
| With Sodium 0.9.4 | **528** / **261** | 324 / 236 | 154 / 96 |
| Without Sodium | **486** / **256** | 282 / 213 | 64 / 46 |

Compared with Minecraft's own Vulkan renderer, that is 63% more FPS with Sodium and 72% more without it. The 1% lows are 11% higher with Sodium and 20% higher without it.

*Minecraft 26.4.1, Pure Metal 1.5.0, MacBook Air M5 on battery, 2940x1846 fullscreen. Default settings, render distance 16, VSync off, no FPS cap, Improved Transparency off. Same seed and flight route: a 35 second warm-up, then 30 seconds measured. Median of two runs each, three for OpenGL with Sodium.*

**[Benchmark your Mac](docs/BENCHMARKING.md#benchmark-your-mac)**

## Shaders

Video Settings → Pure Metal → **Shaders**. You don't need Iris or a shader pack, and you can switch presets without restarting.

![Pure Metal Shaders: cherry grove at sunset with light shafts](docs/gallery/0-shaders-cherry.webp)

| Preset | Effects | FPS cost |
| --- | --- | --- |
| **Off** | Vanilla | None |
| **Low** | Atmospheric sky, color grading and ambient occlusion (AO) | Low |
| **Medium** | Low, plus sun shadows, volumetric clouds with cloud shadows and shaded water | Medium |
| **High** | Medium, plus sharper shadows, bloom, haze and light shafts, water and metal block reflections, water ripples, underwater sun rays and caustics, indirect and colored block lighting, auroras, rainbows and wet ground | High |
| **Ultra** | High, plus smoother shadows, sharper water reflections and sunlight colored by stained glass | Very high |

Shaders work in every dimension and with all other Pure Metal settings, Sodium and Distant Horizons, but not with Iris or other shader mods.

**Shader Settings**

| Setting | What it does |
| --- | --- |
| **Shader Shadows** | Sun and cloud shadows, contact shadows and AO. High and Ultra add indirect light, where nearby walls and floors tint each other, and wet ground in rain |
| **Volumetric Clouds** | 3D clouds that cast shadows. Off uses vanilla clouds |
| **Water Effects** | Ripples, lighting and reflections. High and Ultra also reflect the land, and players, mobs and boats leave ripples and splash rings. Underwater, it adds sun rays and moving light patterns (these also need Glow and Light Shafts) |
| **Reflective Materials** | High and Ultra: iron, gold, diamond, emerald, netherite and clean copper blocks reflect the world around them |
| **Glow and Light Shafts** | Bloom, distance haze and light shafts. Underwater, it makes the water change color with the time of day |
| **Colored Block Lighting** | High and Ultra with Shader Shadows on: torches, lanterns, exposed ores and other light sources tint the blocks around them. 60% by default, 0% turns it off |
| **Wind Strength** | How much leaves, vines and plants sway, and how plants bend as you walk through them. 0% turns both off, 200% is the strongest |

**Pure Metal vs [Metal Shaders](https://github.com/GaelQuinta/minecraft-metal-shaders) (M5 Air, 2940x1846)**

| Renderer | Avg FPS | 1% low |
| --- | --- | --- |
| Pure Metal 1.0.0 + Sodium | **54.9** | **50.1** |
| Pure Metal 1.0.0 | 48.0 | 42.5 |
| Metal Shaders 2.0.1-alpha | 41.6 | 35.3 |

*Ultra in both, native resolution (no dynamic resolution), VSync off, Improved Transparency on, render distance 16. Same world, same 20 second flight and time of day, one run each. Metal Shaders runs without Sodium, since the two are incompatible.*

## Features

### On by default

- **Fast Terrain** (macOS 15+): cuts the GPU work per frame roughly in half. The game looks the same. On a MacBook Air M2, FPS went from 157 to 294 with Sodium and from 86 to 154 without it, switched on and off at the same spot. It turns itself off if a resource pack or mod changes the terrain shaders, and F3 shows whether it is on.
- **Terrain LOD:** at render distance 16+, simplifies distant terrain, leaves, plants and water. Nearby terrain and glass stay unchanged.
- **Hidden Terrain Culling:** skips terrain hidden behind hills and mountains, with and without Sodium. About 11% more FPS when standing still with Sodium and Shaders off.
- **Smoother chunk loading** (without Sodium): matches background chunk building to your Mac's cores and temperature, and uploads terrain between frames instead of in the middle of one. Sodium already handles both itself.
- **Sound priority:** keeps sound playback from causing brief hitches when the CPU is busy, with and without Sodium.

### Render Scale

Off by default. Draws the 3D world at fewer pixels and scales it up. Menus, chat and the HUD stay sharp.

- **Render Scale:** Native, or 50 to 100%.
- **Auto Render Scale:** lowers the scale when your GPU can't reach your FPS target and raises it when it can (100, 85, 70 or 60%).
- **Upscaler:** Bilinear (fastest), MetalFX Spatial (sharper) or MetalFX Temporal (sharpest, least flicker). At 100%, MetalFX Temporal shows as "Native + AA" and smooths jagged edges.
- **MetalFX Output Size:** Half (default, fastest) or Full (sharper, more GPU time), for large displays without HiDPI, like a 4K monitor at native resolution.

### Optional

- **HDR Highlights:** makes the sun, lava and glowing blocks brighter on HDR displays. Menus and the HUD stay at normal brightness. Does nothing while Battery Saver is on.
- **Battery Saver:** caps FPS at 60, dropping to 30 when your Mac runs hot. A lower Max FPS you set is kept.
- **Faster World Generation** (singleplayer): caps FPS while nearby chunks are still loading, so they build faster.
- **Smooth Frame Pacing** (needs VSync): shows frames at an even pace.
- **Allow Tearing** (VSync off): shows frames as soon as they are ready for lower input delay. May tear.
- **Color Space:** Display P3 gives more saturated colors on wide-gamut screens. sRGB is the default.
- **Metal API:** Metal 3 (default, recommended) or Metal 4, Apple's newer graphics API (macOS 26). Both run at about the same speed. You can switch while playing, without restarting.

## Distant Horizons

Runs on Metal on Fabric and NeoForge, on by default. Keep DH's rendering engine on **AUTO**. Distant terrain may take time to generate.

- **With Shaders on:** distant terrain gets sun and sky light, and distant water gets animated waves, sky reflections and sun glints. With volumetric clouds on, they replace DH's blocky clouds.
- **Versions:** DH **3.4.1** and **3.5.0** have been tested. Other versions run too as long as they keep the parts Pure Metal relies on, and F3 then shows an "untested version" note.
- **If distant terrain flickers:** turn off Anti-Aliasing in Distant Horizons' settings.
- **If DH can't use Metal:** the game falls back to its default renderer while DH is installed, and F3 shows why. To keep Metal, remove DH.

![Distant Horizons](docs/gallery/3-distant-horizons.webp)

## Troubleshooting

- **Iris and other shader mods aren't supported.** Use the built-in Shaders instead.
- **Metal can't start:** Minecraft falls back to its default renderer. You can also switch to OpenGL or Vulkan in Video Settings at any time.
- **Another mod turns Metal off or crashes it:** the settings screens name a mod that turned Metal off. If a mod calls OpenGL directly and crashes the game, Pure Metal names it on the next launch. Shaders are unavailable while Metal is off.
- **Found a bug?** [Open an issue](https://github.com/imCinq/Pure-Metal/issues) with the Pure Metal line from F3 and your `latest.log`.
- **Privacy:** no network access and no telemetry.

<details>
<summary><b>JVM options</b> (add to your launcher's JVM arguments and restart)</summary>

| Option | Effect |
| --- | --- |
| `-Dpuremetal.fastTerrainMath=off` | Turns Fast Terrain off |
| `-Dpuremetal.experimentalDistantHorizons=false` | Turns Distant Horizons support off (the game runs without Metal while DH is installed) |
| `-Dpuremetal.disableChunkBuildPacer=true` | Turns chunk-build pacing off (without Sodium) |
| `-Dpuremetal.maxChunkBuildThreads=N` | Sets a fixed chunk-build worker limit instead of automatic pacing |
| `-Dpuremetal.disableEarlyTerrainUpload=true` | Turns end-of-frame terrain uploads off (without Sodium) |
| `-Dpuremetal.disableThreadQos=true` | Turns sound thread priority boost off |
| `-Dpuremetal.residentModels=true` | Experimental (Metal 3 only): keeps closed chest and shulker box geometry on the GPU |
| `-Dpuremetal.terrainTrim=true` | Experimental (without Sodium or Shaders): trims hidden groups of vanilla terrain faces |

</details>

<details>
<summary><b>Build from source</b></summary>

```
./gradlew build
```

Needs Xcode 26 or newer, or its command line tools (the Objective-C bridge is built with the system `clang` against the macOS 26 SDK; the result still runs on macOS 14+) and a Java 25 toolchain. The Fabric jar ends up in `build/libs` and the NeoForge jar in `neoforge/build/libs`.

Developer benchmarks (`tools/bench.py`) and building the benchmark JAR (`./gradlew benchmarkJar`) are in [docs/BENCHMARKING.md](docs/BENCHMARKING.md).

</details>

## More

[Changelog](CHANGELOG.md) · [Design notes](docs/DESIGN.md) · [Shader notes](docs/SHADERS.md) · [Benchmarking](docs/BENCHMARKING.md)

Pure Metal is an independent project, not affiliated with Mojang, Microsoft or Apple. Apache License 2.0, see [LICENSE](LICENSE).
