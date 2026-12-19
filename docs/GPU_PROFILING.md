# GPU profiling

## Identify translated shaders

Add `-Dpuremetal.profileShaderNames=true` to the client JVM arguments for a diagnostic run. Loom accepts this via `-PjvmExtra=-Dpuremetal.profileShaderNames=true`. The default is off.

Match the Metal function name in the shader timeline to every `PM-SHADER` line with that name in the same run. The name encodes a source hash prefix, math mode, optional boolean specialization and original entry point. Identical functions can serve multiple pipelines. The log lists all their labels. Ignore capture-local numeric suffixes such as `(121)`. Older traces cannot be relabeled using those numbers.

Naming changes the compiled source and can affect compiler caches. Keep it off for release measurements. The original source hash and function cache key stay unchanged. Native handwritten shaders already have their own entry names.

## Check the profiling setup without launching Minecraft

From the repository root on macOS 15 or newer with Xcode installed, use a fresh output directory.

```sh
out=$(mktemp -d)
clang -fobjc-arc -O2 -Wall -Wextra -Werror -framework Foundation -framework Metal \
    tools/probe_gpu_counters.m -o "$out/pmprobe"
MTL_CAPTURE_ENABLED=1 "$out/pmprobe" "$out/probe.gputrace"
open -a Xcode "$out/probe.gputrace"
```

Select **Profile after replay**, then **Replay**. Under **Performance → Counters**, check **Performance Limiters → Occupancy Manager Target** and **Fragment Shader → FS Occupancy**. The probe compares all RGBA8 bytes from the original and renamed function on a 1024 × 1024 target. It uses a synthetic shader with a boolean function constant and no texture reads. It cannot establish game pixel identity or a texture decompression bottleneck.

For a separate shader naming check, run the four-second workload under Instruments.

```sh
xcrun xctrace record --template 'Metal System Trace' --instrument 'Metal GPU Counters' \
    --output "$out/names.trace" --launch -- "$out/pmprobe"
xcrun xctrace export --input "$out/names.trace" \
    --xpath '/trace-toc/run[@number="1"]/data/table[@schema="metal-shader-profiler-intervals"]' \
    > "$out/shaders.xml"
grep -m1 -o 'pm_0123456789abcdef_safe_c0_1_main0' "$out/shaders.xml"
```

On an Apple M5 with Xcode 27.0, the direct Metal counter set contained only timestamps and the Instruments counter export named only RT Unit Active. Xcode GPU replay exposed populated occupancy metrics. A game investigation needs a fresh game GPU capture for replay. A system trace alone cannot be replayed as a Metal frame. Check for texture decompression stalls on a texture-heavy pass before considering a compression change.

## M5 game replay checkpoint

One local 26.4.1 frame on Pure Metal 1.3.1 (6a125110 with diagnostic shader names and debug labels), Metal 3, 2940 × 1846, 100% scale, shaders off, 12 chunks, unlimited FPS, VSync off. An isolated Loom world copy and temporary native build captured one submit interval with MTLCaptureManager about 37 seconds after the first submit. The capture included two presentation encoders. Xcode 27.0 replayed 1,784 draws in Full mode, overlapping execution, Medium performance state. The separate short Instruments timeline returned no shader samples. These are replay measurements only. Avoid treating the replay time or the capture pause as live frame pacing.

| Pipeline | Fragment cost | Vertex cost |
| --- | ---: | ---: |
| Terrain cutout, improved fog | 16.85% | 10.60% |
| Terrain solid, improved fog | 15.87% | 10.01% |
| Terrain translucent, improved fog | 12.30% | 6.46% |
| Sky occluder | 10.82% | |
| Pure Metal present | 7.95% | |
| GUI vignette | 6.35% | |

Xcode shader cost totaled 45.02% for the three terrain fragments and 27.07% for their vertices. All six reported zero spilled bytes. Allocated registers were 84 per terrain fragment shader and 76 per terrain vertex shader. Encoder execution cost is a separate metric. Main accounted for 80.373% and Sky for 11.399%.

Main processed 956,235 primitives with 41.82% culled. PreZ test failures were 43.53%. Xcode reported 16,008,096 fragment invocations, 2.93 average pixel overdraw, 18.13% helper invocation inefficiency, 42.99% fragment occupancy, 93.95% occupancy manager target and 1.16% fragment texture cache misses. In Counters → Memory, register pressure, L1 cache pressure, memory request stalls and texture decompression stalls each showed 0.00% influence at encoder level. Individual draws or other scenes may differ.

Next investigate redundant terrain geometry and fragment work. Check visibility and ordering constraints, especially translucent blending and cutout discard. Require exact pixel comparisons and matched uncaptured timings before accepting changes. This frame does not justify disabling compression or reducing precision.

## Terrain geometry experiment

Vanilla solid and cutout sections bridge short gaps of back-facing quads to save draw calls. The default stays at 96 quads. In an isolated Loom benchmark without Sodium, use `-PbenchAB=terrainGaps` to alternate between the configured limit and 48. Override the candidate with `-PjvmExtra=-Dpuremetal.benchTerrainGapQuads=0` to split every nonempty gap. This does not change the visibility mask, face order, translucent terrain or custom index buffers.

M5, Metal 3, 2940 × 1846, default graphics, shaders off, 12 chunks, uncapped, VSync off. Two separate frozen-world runs used 25 seconds of warmup and 32 seconds of alternating two-second slices. Compare only within each row. Temporary instrumentation counted submitted quads and draw ranges and read back color and depth. The retained benchmark switch uses the standard benchmark screenshots and timings alone.

| Baseline to candidate | Quads per frame | Ranges per frame | Rendered FPS | GPU ms/frame | p98 frame ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 96 to 0 | 333920 to 323680 | 1343 to 1670 | 535.69 to 534.66 | 2.61 to 2.62 | 2.81 to 2.81 |
| 96 to 48 | 334790 to 328145 | 1351 to 1447 | 508.84 to 511.20 | 2.73 to 2.71 | 2.92 to 2.92 |

Consecutive A/B/A screenshots matched in both runs. With a zero limit, spaced raw depth samples matched, but color differed at two pixels between A and B and at 153763 pixels between the two A controls. With 48, five consecutive raw RGBA8 and D32 frames spanning the switches matched byte for byte. This covers one view. The small timing difference does not establish a repeatable gain. Prioritize reducing submitted geometry without adding draw ranges.

## Trimming the edges of terrain draws

Use `-Dpuremetal.terrainTrim=true` to opt in or `-PbenchAB=terrainTrim` to compare in Loom. The default is off. For each stably sorted solid or cutout bucket, meshing records bounds for groups of 16 quads. At extraction, only groups at the ends of an existing range can be removed. The test uses directional back faces with an eighth-block margin and the camera culling frustum with a one-block margin. Surviving faces keep their order and the range count cannot increase. The path excludes Sodium, custom index buffers, translucent layers, captured frusta and active Pure Metal shader presets.

Two isolated M5 Metal 3 runs used the same setup as the gap experiment, each alternating the baseline and trimming in a frozen scene. The first prototype used unquantized translations. The second used the packed and decoded section translations retained in the implementation. Temporary counters and raw readback were removed after testing.

| View | Submitted quads | Draw ranges | Rendered FPS | GPU ms/frame | p98 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original | 334500 to 307828 | 1349 to 1304 | 536.25 to 542.56 | 2.61 to 2.58 | 2.80 to 2.71 |
| Yaw 131, pitch 26 | 155181 to 144071 | 699 to 667 | 766.72 to 777.33 | 1.80 to 1.79 | 2.04 to 1.96 |

Five consecutive raw RGBA8 and D32 frames spanning switches and the A/B/A screenshots matched exactly within each view. These are stationary comparisons. Both arms build the extra bounds, so this does not measure the added meshing and memory cost. Check moving cameras, edge cases and chunk generation before considering a default change. The final cleaned switch passed compilation and range tests. The in-game runs used the instrumented builds.

With a Loom client classpath file available, run the synthetic range check using `java @build/loom-cache/argFiles/runClient -Dpuremetal.terrainTrim=true tools/TestTerrainRangeBounds.java`.
