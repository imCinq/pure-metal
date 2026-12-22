New releases may be available on [GitHub](https://github.com/imCinq/Pure-Metal/releases) before they appear on CurseForge due to moderation delays.

# Pure Metal ⚡

A native, client-side Apple Metal renderer for Minecraft Java on Apple Silicon Macs, available for **Fabric** and **NeoForge**. Same look, much higher FPS than OpenGL. Works with **Sodium** and **Distant Horizons**. Or turn on the built-in **Shaders** for real shadows, volumetric clouds and reflective water.

## Shaders ✨

![Cherry blossoms at sunset with Pure Metal shaders](https://raw.githubusercontent.com/imCinq/pure-metal/main/src/main/resources/assets/puremetal/gallery/pure-metal-shaders-sakura-2mb.jpg)

Video Settings → **Shaders**. No shader pack or Iris needed, and changes apply live.

| Preset                  | What you get                                                                                                              | FPS cost |
| ----------------------- | ------------------------------------------------------------------------------------------------------------------------- | -------- |
| <strong>Off</strong>    | The vanilla look                                                                                                          | None     |
| <strong>Low</strong>    | Realistic sky, color grading and soft corner shadows (AO)                                                                             | Tiny     |
| <strong>Medium</strong> | + sun shadows, volumetric clouds with cloud shadows, shaded water                                                                            | Moderate |
| <strong>High</strong>   | + sharper shadows, glow, haze and light shafts, water and metal block reflections, underwater sun rays and caustics, indirect and colored block lighting, auroras, rainbows, wet ground | Bigger   |
| <strong>Ultra</strong>  | Maximum quality, with sunlight colored by stained glass                                                                 | Highest  |

Each effect can also be changed on its own, including how strongly plants sway in the wind. Works in every dimension, with and without Sodium.

**[Pure Metal](https://github.com/imCinq/Pure-Metal) vs [Metal Shaders](https://github.com/GaelQuinta/minecraft-metal-shaders) (M5 Air, 2940x1846)**

| Renderer                  | Avg FPS               | 1% low                |
| ------------------------- | --------------------- | --------------------- |
| Pure Metal 1.0.0 + Sodium | <strong>54.9</strong> | <strong>50.1</strong> |
| Pure Metal 1.0.0          | 48.0                  | 42.5                  |
| Metal Shaders 2.0.1-alpha | 41.6                  | 35.3                  |

_Ultra in both, native resolution, VSync off, Improved Transparency on, render distance 16. Same world and 20 second flight, one run each. Metal Shaders doesn't support Sodium._

## Performance 📊

![Pure Metal vs Vulkan vs OpenGL with Sodium: 365 vs 262 vs 164 FPS average, 209 vs 151 vs 105 FPS 1% low](https://raw.githubusercontent.com/imCinq/pure-metal/main/docs/gallery/1-sodium.webp)

Average FPS / 1% low. Higher is better.

| Setup             | Pure Metal                                  | Vulkan    | OpenGL    |
| ----------------- | ------------------------------------------- | --------- | --------- |
| Without Sodium    | <strong>357</strong> / <strong>224</strong> | 246 / 107 | 68 / 46   |
| With Sodium 0.9.4 | <strong>365</strong> / <strong>209</strong> | 262 / 151 | 164 / 105 |

_Minecraft 26.4, Pure Metal 1.3.0, MacBook Air M5, 2940x1846 fullscreen. Default settings, render distance 16, VSync off, Improved Transparency off. Same seed and flight, one run each. [Benchmark your Mac](https://github.com/imCinq/pure-metal/blob/main/docs/BENCHMARKING.md#benchmark-your-mac)_

## Features 🚀

**On by default**

*   **Fast Terrain** (macOS 15+): about half the GPU work per frame, with the same look.
*   **Terrain LOD:** simplifies distant terrain at render distance 16+.
*   **Smoother chunk loading:** less stutter while flying and exploring without Sodium.

**Optional**

*   **Render Scale:** renders the world at 50 to 100% and upscales it with Bilinear, MetalFX Spatial or MetalFX Temporal. Includes automatic scaling and temporal anti-aliasing at 100%. The HUD stays sharp.
*   **HDR Highlights:** brighter sun, lava and glowing blocks on HDR displays.
*   **Battery Saver:** caps FPS at 60, or 30 while your Mac is hot.
*   **Faster World Generation:** builds nearby chunks faster in singleplayer by capping FPS while they load.
*   **Smooth Frame Pacing:** shows frames at an even pace with VSync on.
*   **Experimental:** Metal 4 (macOS 26+), Display P3 colors, High Refresh Boost for 200 Hz+ displays.

## Distant Horizons 🌄

Runs on Metal on Fabric and NeoForge, with sunlight and animated water in the distance when Shaders are on. Tested with DH **3.4.1**. Keep DH's rendering engine on **AUTO**.

If DH can't use Metal, the game runs without Metal while DH is installed, and F3 shows why.

If distant terrain flickers, turn off Anti-Aliasing in Distant Horizons' settings.

## Requirements

*   Apple Silicon Mac (M1 or newer), macOS 14 or newer
*   Minecraft 26.4 or 26.4.1 with Fabric, or NeoForge 26.4.0.2-beta or newer
*   Java 25 (ARM64, not Intel/Rosetta)
*   Optional: Sodium (recommended) and Sodium Extra

Iris and shader packs aren't supported. Still on Minecraft 26.3? Use [Pure Metal 1.1.1](https://github.com/imCinq/pure-metal/releases/tag/v1.1.1).

## Privacy and support 🔒

*   No network access and no telemetry.
*   If Metal can't start, Minecraft falls back to its default renderer. You can switch to OpenGL or Vulkan in Video Settings at any time.
*   Found a bug? Report it on [GitHub](https://github.com/imCinq/Pure-Metal/issues) with the Pure Metal line from F3 and `latest.log`.
