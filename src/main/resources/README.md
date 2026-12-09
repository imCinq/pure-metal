New releases may be available on [GitHub](https://github.com/imCinq/Pure-Metal/releases) before they appear on CurseForge due to moderation delays.

# Pure Metal ⚡

Pure Metal is a client-side performance mod for Minecraft Java on Apple Silicon Macs, available for **Fabric** and **NeoForge**. It replaces OpenGL with a native Apple Metal renderer and works with Sodium. The game looks the same, it just runs on Metal. Or turn on the built-in **Shaders** for real shadows, volumetric clouds and reflective water.

## Shaders ✨

![Cherry blossoms at sunset with Pure Metal shaders](assets/puremetal/gallery/pure-metal-shaders-sakura-2mb.jpg)

New in 1.0.0. Video Settings → **Shaders**. Built into Pure Metal, no shader pack or Iris needed.

| Preset                  | What you get                                                               | FPS cost |
| ----------------------- | -------------------------------------------------------------------------- | -------- |
| <strong>Off</strong>    | The vanilla look                                                           | None     |
| <strong>Low</strong>    | A real sky with sunrise and sunset glow, and color grading                 | Tiny     |
| <strong>Medium</strong> | + sun shadows and AO, volumetric clouds with cloud shadows, shaded water   | Moderate |
| <strong>High</strong>   | + sharper shadows, glow, haze and light shafts, the land reflects in water | Bigger   |
| <strong>Ultra</strong>  | Max quality everywhere                                                     | Highest  |

*   **Per-effect settings:** Shader Shadows, Volumetric Clouds, Water Reflections and Glow and Light Shafts follow the preset, and can be changed on their own.
*   **Waving Leaves:** leaves, or leaves and plants, sway gently in the wind (any preset from Low). Snow lying on leaves sways with them.
*   Works in the Nether, the End and underwater, with and without Improved Transparency and Sodium, on Metal 3 and Metal 4.

**[Pure Metal](https://github.com/imCinq/Pure-Metal) vs [Metal Shaders](https://github.com/GaelQuinta/minecraft-metal-shaders) (M5 Air, 2940x1846)**

| Renderer                  | Avg FPS               | 1% low                |
| ------------------------- | --------------------- | --------------------- |
| Pure Metal 1.0.0 + Sodium | <strong>54.9</strong> | <strong>50.1</strong> |
| Pure Metal 1.0.0          | 48.0                  | 42.5                  |
| Metal Shaders 2.0.1-alpha | 41.6                  | 35.3                  |

*Ultra in both, native resolution (no dynamic resolution), VSync off, Improved Transparency on, render distance 16. Same world, same 20 second spectator flight and time of day, one run each. Metal Shaders runs without Sodium, since the two are incompatible.*

![](https://media.forgecdn.net/attachments/description/1732201/description_a075e1a4-6360-4e5d-a779-a00624562d81.png)

## Performance 📊

Default settings, render distance 16, VSync off, no FPS cap. Every run starts at the same spot and view: 8 seconds of warm-up, then 20 seconds measured. Medians of 3 runs in alternating order.

**With Sodium (v0.6.0, M5 Air, 2940x1846)**

| Renderer   | Avg FPS              | 1-in-50 slowest frame (p98) | 1-in-200 slowest frame (p99.5) |
| ---------- | -------------------- | --------------------------- | ------------------------------ |
| Pure Metal | <strong>315</strong> | <strong>5.2 ms</strong>     | <strong>6.4 ms</strong>        |
| OpenGL     | 117                  | 11.0 ms                     | 11.9 ms                        |

**Without Sodium (v0.4.5, M2 Air, 3420x2148)**

| Renderer   | Avg FPS              | 1-in-50 slowest frame (p98) |
| ---------- | -------------------- | --------------------------- |
| Pure Metal | <strong>147</strong> | <strong>7.1 ms</strong>     |
| OpenGL     | 58                   | 25.0 ms                     |

**Pure Metal vs mcopt (v0.4.5, M2 Air, 1920x1080)**

| Renderer                       | Avg FPS              | 1-in-200 slowest frame (p99.5) |
| ------------------------------ | -------------------- | ------------------------------ |
| Pure Metal + Sodium, 50% scale | <strong>453</strong> | <strong>3.0 ms</strong>        |
| mcopt                          | 438                  | 3.2 ms                         |
| Pure Metal + Sodium            | 352                  | 3.3 ms                         |
| Pure Metal                     | 216                  | 5.0 ms                         |
| OpenGL (no Sodium)             | 60                   | 23.7 ms                        |

*mcopt runs without Sodium, since the two are incompatible.*

**Pure Metal on different Macs (more coming soon)**

| Mac           | Pure Metal | Avg FPS                 | 1-in-100 slowest frame (p99) | 1-in-1000 slowest frame (p99.9) |
| ------------- | ---------- | ----------------------- | ---------------------------- | ------------------------------- |
| M5 Max, 48 GB | 0.4.5      | <strong>1043.4</strong> | <strong>1.4 ms</strong>      | <strong>3.2 ms</strong>         |
| M3 Max, 36 GB | 0.4.5      | 669.3                   | 2.7 ms                       | 5.6 ms                          |
| M5 Air, 24 GB | 0.5.3      | 337.9                   | 5.2 ms                       | 9.7 ms                          |
| M2 Air, 16 GB | 0.4.5      | 200.7                   | 8.9 ms                       | 15.0 ms                         |
| M1 Air, 8 GB  | 0.4.5      | 182.2                   | 10.1 ms                      | 22.4 ms                         |

*Minecraft 26.3, no Sodium, render distance 16, fullscreen at each Mac's native resolution, VSync off, no FPS cap. M2 ran at 50% LOD, others at the default. Same seed and flight route for all: a warm-up lap, then 30 seconds measured. Results other than M2 Air and M5 Air were provided by third-party testers.*

[Benchmark your Mac](https://github.com/imCinq/Pure-Metal/blob/main/docs/BENCHMARKING.md#benchmark-your-mac)

## Render Scale 🎚️

Optional, off by default. Draws the 3D world at fewer pixels and scales it up. Menus, chat and the HUD stay sharp.

*   **Render Scale:** Native, or 50 to 100%. Since 0.5.0 the upscale is merged into the next pass, so lower scales cost less extra work.
*   **Auto Render Scale:** off by default. Lowers the scale when your GPU can't reach your FPS target and raises it when it can (100, 85, 70 or 60%). If a lower step doesn't make the game faster, it goes back up and waits before trying again.
*   **Upscaler:** Bilinear (fastest), MetalFX Spatial (sharper) or MetalFX Temporal (sharpest, steadiest image below 100%).
*   **MetalFX anti-aliasing:** with MetalFX Temporal at 100%, the world is drawn at full resolution and MetalFX smooths jagged edges and leaf and fence shimmer. Choose Bilinear to turn it off.

Find it on the Pure Metal screen in Video Settings or on the Pure Metal page in Sodium's settings.

## Fast Terrain 🚀

On by default, needs macOS 15. Terrain renders much faster on the GPU and looks the same.

*   **Benefit:** the GPU does about half the work per frame. On a MacBook Air M2 at fullscreen, FPS went from 157 to 294 with Sodium and from 86 to 154 without it, measured with Fast Terrain switched on and off in the same session at the same spot.
*   **Resource packs:** if a pack or mod changes the terrain shaders, Fast Terrain turns off on its own. Remove the pack and it comes back.
*   **Status:** the F3 screen and Pure Metal's settings show `Fast terrain: On` or `Off`.

## Smoother Chunk Loading 🧭

On by default. Keeps FPS steady while flying or exploring without Sodium, especially on fanless MacBook Airs.

*   **Chunk pacing:** scales background chunk builds to your Mac's cores and temperature so sudden terrain bursts don't cause stutters. Turns off during loading screens so worlds load at full speed.
*   **End-of-frame uploads:** finishes terrain uploads between frames instead of mid-frame, avoiding extra GPU work before the HUD.
*   **Sound priority:** keeps sound playback from causing brief hitches when the CPU is busy (works with and without Sodium).

*Sodium already handles its own chunk building and uploads, so only the sound improvement runs alongside it.*

## More options ⚙️

*   **Terrain LOD:** on by default at render distance 16+. Simplifies distant terrain, leaves, plants and water. Nearby terrain and glass stay unchanged.

**Miscellaneous**

*   **Faster World Generation:** off by default, singleplayer only. While chunks near you are still missing, FPS is capped at twice your refresh rate (up to 259 FPS), so the CPU can build chunks faster. Normal FPS returns once they have loaded.
*   **Battery Saver:** off by default. Caps FPS at 60, or your display's refresh rate if lower, to save battery and heat. If your Mac gets hot, it drops to 30 FPS and returns to normal after about 10 calm seconds. A lower Max FPS you set is kept.
*   **HDR Highlights:** off by default. On Mac screens with HDR headroom, the sun, bright sky, lava and glowing blocks shine brighter than normal white without boosting menus or the HUD. Toggles live without restarting, and turns itself off on screens without HDR and while Battery Saver is on.
*   **Smooth Frame Pacing:** off by default, needs VSync. Shows frames at an even pace.
*   **F3 screen:** shows the active renderer, GPU, upscaler, render scale, Fast Terrain, HDR status (when HDR is on), Distant Horizons status, and native F3 GPU % timing.

**Experimental**

*   **Metal 4:** off by default, needs macOS 26. Metal 3 is currently faster.
*   **High Refresh Boost:** off by default, for 200 Hz+ displays with VSync off. Shows frames as soon as they are ready instead of waiting for the next refresh. May tear.

## How it's built 🔧

*   Sodium works without patches or add-ons on both Fabric and NeoForge. Its terrain renderer runs natively on Metal.
*   VSync off removes the FPS cap without screen tearing by default.
*   The screen always shows the newest finished frame, so input stays responsive.
*   Built around how Apple GPUs work, cutting the memory traffic that slows them down.

## Privacy and safety 🔒

*   No network access and no telemetry.
*   If Metal can't start, Minecraft falls back to its default renderer. You can switch to OpenGL or Vulkan in Video Settings at any time.
*   If another mod calls OpenGL directly while Metal is active and crashes the game, Pure Metal checks the crash log on the next launch and reports which mod caused it.
*   If another mod turns Metal off at launch, the settings screens name that mod.

## Distant Horizons 🌄

**Distant Horizons** runs on Metal on **Fabric** and **NeoForge**, on by default. DH **3.4.1** has been visually tested. Other DH versions run too as long as they keep the parts Pure Metal relies on; F3 then shows an "untested version" note.

*   Keep DH's rendering engine on **AUTO**.
*   Distant terrain may take time to generate.
*   Not supported with Iris. Use the built-in Shaders instead.
*   If DH can't use Metal, the F3 screen shows why, and Pure Metal falls back safely to the normal graphics backend while DH is installed.
*   To turn the Metal path off, add `-Dpuremetal.experimentalDistantHorizons=false` to your launcher's JVM arguments. If DH remains installed, the game will run without Metal. Remove DH instead if you want to keep using Metal.

## Requirements

*   Apple Silicon Mac (M1 or newer), macOS 14 or newer (macOS 15+ for Fast Terrain)
*   Minecraft 26.4, Fabric or NeoForge (NeoForge 26.4 is still in beta), Java 25 (ARM64 / Apple Silicon build, not Intel/Rosetta)
*   Sodium is optional but recommended, Sodium Extra works with it

Iris and shader packs aren't supported. Use the built-in Shaders instead.
