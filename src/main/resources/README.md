New releases may be available on [GitHub](https://github.com/imCinq/pure-metal/releases) before they appear on CurseForge due to moderation delays.

# Pure Metal

Pure Metal is a native Metal renderer for Minecraft Java on Apple Silicon Macs. It runs on **Fabric** and **NeoForge**, and supports **Sodium** and **Distant Horizons**.

By default the game looks like vanilla and runs much faster than on OpenGL. There are also optional built-in **shaders** with shadows, volumetric clouds and reflective water.

## Shaders

![Cherry blossoms at sunset with Pure Metal shaders](https://raw.githubusercontent.com/imCinq/pure-metal/main/src/main/resources/assets/puremetal/gallery/pure-metal-shaders-sakura-2mb.jpg)

Turn them on in Video Settings → Pure Metal → **Shaders**. You don't need Iris or a shader pack.

| Preset | Effects | FPS cost |
| ----------------------- | ------------------------------------------------------------------------------------------------------------------------- | -------- |
| <strong>Off</strong> | Vanilla | None |
| <strong>Low</strong> | Atmospheric sky, color grading and ambient occlusion (AO) | Low |
| <strong>Medium</strong> | Low, plus sun shadows, volumetric clouds with cloud shadows and shaded water | Medium |
| <strong>High</strong> | Medium, plus sharper shadows, bloom, haze and light shafts, water and metal block reflections, water ripples, underwater sun rays and caustics, indirect and colored block lighting, auroras, rainbows and wet ground | High |
| <strong>Ultra</strong> | High, plus smoother shadows, sharper water reflections and sunlight colored by stained glass | Very high |

Each effect can also be changed on its own, including wind strength for plants and leaves. Works in every dimension, with and without Sodium.

**[Pure Metal](https://github.com/imCinq/pure-metal) vs [Metal Shaders](https://github.com/GaelQuinta/minecraft-metal-shaders) (M5 Air, 2940x1846)**

| Renderer                  | Avg FPS               | 1% low                |
| ------------------------- | --------------------- | --------------------- |
| Pure Metal 1.0.0 + Sodium | <strong>54.9</strong> | <strong>50.1</strong> |
| Pure Metal 1.0.0          | 48.0                  | 42.5                  |
| Metal Shaders 2.0.1-alpha | 41.6                  | 35.3                  |

_Ultra in both, native resolution, VSync off, Improved Transparency on, render distance 16. Same world and 20-second flight, one run each. Metal Shaders doesn't support Sodium._

## Performance

![Pure Metal vs Vulkan vs OpenGL with Sodium: 365 vs 262 vs 164 FPS average, 209 vs 151 vs 105 FPS 1% low](https://raw.githubusercontent.com/imCinq/pure-metal/main/docs/gallery/1-sodium.webp)

Average FPS / 1% low.

| Setup             | Pure Metal                                  | Vulkan    | OpenGL    |
| ----------------- | ------------------------------------------- | --------- | --------- |
| Without Sodium    | <strong>357</strong> / <strong>224</strong> | 246 / 107 | 68 / 46   |
| With Sodium 0.9.4 | <strong>365</strong> / <strong>209</strong> | 262 / 151 | 164 / 105 |

_Minecraft 26.4, Pure Metal 1.3.0, MacBook Air M5, 2940x1846 fullscreen. Default settings, render distance 16, VSync off, Improved Transparency off. Same seed and flight, one run each. [Benchmark your Mac](https://github.com/imCinq/pure-metal/blob/main/docs/BENCHMARKING.md#benchmark-your-mac)_

## Features

**On by default**

*   **Fast Terrain** (macOS 15+): roughly halves GPU work per frame with no visible change.
*   **Terrain LOD:** simplifies distant terrain at render distance 16+.
*   **Hidden Terrain Culling:** skips terrain hidden behind hills and mountains.
*   **Smoother Chunk Loading:** less stutter while flying and exploring without Sodium.

**Optional**

*   **Render Scale:** renders the world at 50 to 100% and upscales it with Bilinear, MetalFX Spatial or MetalFX Temporal. Includes automatic scaling and temporal anti-aliasing at 100%. The HUD stays at native resolution.
*   **HDR Highlights:** brighter sun, lava and glowing blocks on HDR displays.
*   **Battery Saver:** caps FPS at 60, dropping to 30 when your Mac runs hot.
*   **Faster World Generation:** builds nearby chunks faster in singleplayer by capping FPS while they load.
*   **Smooth Frame Pacing:** reduces small stutters with VSync on.
*   **Allow Tearing:** lowers input delay with VSync off. The picture may tear.
*   **Color Space:** Display P3 gives more saturated colors on wide-gamut screens.
*   **Metal API:** Metal 3 (default) or Metal 4 (macOS 26+). Switch while playing, no restart needed.

## Distant Horizons

Runs on Metal on Fabric and NeoForge, with sunlight and animated water in the distance when Shaders are on. Tested with DH **3.4.1** and **3.5.0**. Keep DH's rendering engine on **AUTO**.

If DH can't use Metal, the game falls back to its default renderer while DH is installed, and F3 shows why.

If distant terrain flickers, turn off Anti-Aliasing in Distant Horizons' settings.

## Requirements

*   Apple Silicon Mac (M1 or newer), macOS 14 or newer
*   Minecraft 26.4 or 26.4.1 with Fabric, or NeoForge 26.4.0.2-beta or newer
*   Java 25 (ARM64, not Intel/Rosetta)
*   Optional: Sodium (recommended) and Sodium Extra

Iris and shader packs aren't supported. Still on Minecraft 26.3? Use [Pure Metal 1.1.1](https://github.com/imCinq/pure-metal/releases/tag/v1.1.1).

## Privacy and support

*   No network access and no telemetry.
*   If Metal can't start, Minecraft falls back to its default renderer. You can switch to OpenGL or Vulkan in Video Settings at any time.
*   Report bugs on [GitHub](https://github.com/imCinq/pure-metal/issues) with the Pure Metal line from F3 and `latest.log`.
