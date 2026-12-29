# Pure Metal: design notes

Pure Metal adds a native Apple Metal backend to Minecraft 26.3 (Fabric or NeoForge). Render Scale and Terrain LOD trade
distant detail or rendering resolution for performance. Terrain LOD defaults on at RD16+ with an 80% full-detail
radius; it can be disabled. In the outer band it also merges plain leaf blocks and calm water tops and skips small
plants; glass is unchanged. Auto Render Scale (off by default) steps the scale between 100, 85, 70 and 60% to keep up
with the FPS target. Smooth Frame Pacing (off by default, VSync only) evens out when frames are shown.

## How it plugs in

Minecraft 26.3 splits rendering into a shared frontend (`com.mojang.renderpearl.frontend`) and swappable backends
(`backend.opengl`, `backend.vulkan`). The frontend validates every call, builds pipelines and compiles GLSL to
SPIR-V. A backend only implements `GpuBackend` + `GpuDeviceBackend` and the objects they create.

Pure Metal is a third backend modelled on the vanilla Vulkan one:

- **Entry point:** a mixin on `PreferredGraphicsApi.getBackendsToTry` puts Metal first. If Metal fails to start, the
  next backend in the list (vanilla) is used. Further mixins hook the vanilla or Sodium section mesher for terrain LOD,
  the settings screens (a Pure Metal screen opened from Video Settings, and a page in Sodium's settings), startup recovery, the F3 screen and the
  benchmark. None of them alter entities.
- **Shaders:** the frontend's SPIR-V is translated to MSL with SPIRV-Cross (LWJGL `spvc`, already shipped with the
  game), vertex Y flipped so render targets have the same memory layout as Vulkan. The final present flips back,
  like `VulkanGpuSurface.blitFromTexture`.
- **Native bridge:** a small Objective-C library (`src/main/native/puremetal.m`) called through Java's FFM API.
  Metal enums are mapped by name in C, never by hard-coded numbers in Java.
- **Memory:** Apple Silicon has unified memory, so every buffer is `MTLStorageModeShared`. Transient allocations
  use Mojang's `TransientBlockAllocator`, rotated per submit with 2 submits in flight (same as Vulkan).
- **Small textures:** a driver outside the Metal 3 family can have a fixed number of GPU allocations (Project Malum's for the
  Raspberry Pi 5), and Minecraft makes one texture per sprite while it fills its atlases. There, sampled textures up to 64 x 64
  are slices of shared array textures. `PUREMETAL_PACK_TEXTURES=0|1` overrides it; Metal 4 encoding never uses it.
- **Ordering:** all copies/clears are encoded into the command buffer in call order (blit encoders), so a write
  issued between two draws is seen only by the later draw, matching Vulkan semantics.

## Feature flags we report (and why)

| Feature | Value | Reason |
|---|---|---|
| multiDrawDirectSeparate | true | Sodium's non-Vulkan terrain path (`GLDrawBatch`) uses it. Ciderlight lacks it, so it must block Sodium. |
| multiDrawDirectInterleaved | true | Looped in native code, one FFM call per batch. |
| drawIndirect / multiDrawIndirect | true | Metal `drawIndexedPrimitives:indirectBuffer:`; Vulkan and Metal indirect structs have the same layout. |
| persistentMapping | true | Shared memory is always mapped. |
| nonZeroFirstInstance / shaderDrawParameters | true | Metal supports base instance and base vertex. |
| wireframeFillMode | true | `MTLTriangleFillModeLines`. |
| isExplicitDepthRequired hint | true | Same as vanilla Vulkan on Apple Silicon (invariant depth). |

## Risks we expect, and the plan for each

| Risk | Where others hit it | Plan |
|---|---|---|
| Mods that call OpenGL directly (no GL context exists) | JourneyMap native crash on Metallum | `StartupGuard` + `DirectGlCrashAttribution` inspect recent `hs_err_pid*.log` files on the next launch, report the likely mod or calling class when identifiable, and recover Graphics API cleanly. |
| Mods with their own renderer setting | Better Clouds needed OPENGL→METAL by hand | Core vs fail-soft optional mixins (`puremetal.mixins.json` / `puremetal.optional.mixins.json`) with post-apply `MixinHooks` gating. |
| Core-shader resource packs that fail to translate | Metallum #3 | Shader failures are logged with the pack/shader name; the frontend's fallback rules decide, no hard crash. |
| Using a resource after it is closed / freed too early | Essential "Color texture 0 is closed" | Command buffers retain resources; destruction is deferred two submits like Vulkan. |
| Writes racing the GPU | Visual artifacts reports | Never memcpy into a buffer the GPU may be reading; ordered blit from staging. |
| TRIANGLE_FAN (no Metal equivalent) | – | Converted to an indexed triangle list. |
| 3-component texture formats (RGB8, RGB16, RGB32) | – | No Metal pixel format; reported clearly if a mod asks for one. Vertex formats are fine. |
| Timestamp queries / F3 profiler | Metallum F3+1 crash | `MetalQueryPool` and GPU timestamp calibration report frame-level GPU timing on Metal 3 and Metal 4. |
| Device loss / GPU error | – | Command buffer errors are captured and surfaced as `GpuDeviceLossException`, not a JVM crash. |
| Intel Macs / old macOS | – | Requires an ARM64 Mac on macOS 14 whose GPU reports the Metal 3 family or builds MSL 3.0 render and compute pipelines; otherwise Pure Metal stays off. |

## Privacy and safety

- No network access, no telemetry, no analytics.
- The native library is extracted to the game's own directory under `.puremetal/`, named by content hash.
- The mod does not publish or upload anything.
