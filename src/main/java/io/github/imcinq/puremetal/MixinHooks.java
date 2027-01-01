package io.github.imcinq.puremetal;

import java.util.concurrent.atomic.AtomicInteger;

/**
 * Tracks confirmed post-apply hooks for coupled optional mixin groups. Lives outside the mixin package and references
 * JDK types only so {@code PureMetalMixinPlugin} can update it during transformation without loading target classes early.
 */
public final class MixinHooks {
    /** SectionCompiler's compile method, and the overload that has its body on NeoForge. */
    public static final String COMPILE = "compile(Lnet/minecraft/core/SectionPos;Lnet/minecraft/client/renderer/chunk/RenderSectionRegion;Lcom/mojang/blaze3d/vertex/VertexSorting;Lnet/minecraft/client/renderer/SectionBufferBuilderPack;)Lnet/minecraft/client/renderer/chunk/SectionCompiler$Results;";
    public static final String COMPILE_NEOFORGE = "compile(Lnet/minecraft/core/SectionPos;Lnet/minecraft/client/renderer/chunk/RenderSectionRegion;Lcom/mojang/blaze3d/vertex/VertexSorting;Lnet/minecraft/client/renderer/SectionBufferBuilderPack;Ljava/util/List;)Lnet/minecraft/client/renderer/chunk/SectionCompiler$Results;";

    public static final int VLOD_COMPILER = 1 << 0;
    public static final int VLOD_WATER_EMIT = 1 << 1;
    public static final int VLOD_WATER_SKIP = 1 << 2;
    public static final int VLOD_RESULTS = 1 << 3;
    public static final int VLOD_MESH = 1 << 4;
    public static final int VLOD_EXTRACTOR = 1 << 5;
    /** 26.4: the SectionBufferBuilder hook that keeps per-corner light on the merged water top (FluidCornerLight). */
    public static final int VLOD_WATER_CORNERS = 1 << 16;
    /** The section compiler hook that writes the merged faces (FaceMerger) before the layers are built. */
    public static final int VLOD_FACES = 1 << 17;
    private static final int VLOD_CORE = VLOD_COMPILER | VLOD_RESULTS | VLOD_MESH | VLOD_EXTRACTOR;
    private static final int VLOD_WATER = VLOD_CORE | VLOD_WATER_EMIT | VLOD_WATER_SKIP | VLOD_WATER_CORNERS;

    public static final int SLOD_TASK = 1 << 6;
    public static final int SLOD_WATER_EMIT = 1 << 7;
    public static final int SLOD_WATER_SKIP = 1 << 8;
    public static final int SLOD_OUTPUT = 1 << 9;
    public static final int SLOD_SECTION = 1 << 10;
    public static final int SLOD_MANAGER = 1 << 11;
    /** The Sodium hooks that collect block faces (SodiumFaceMerger) and write the merged ones before the section's meshes are built. */
    public static final int SLOD_FACES_COLLECT = 1 << 18;
    public static final int SLOD_FACES_FLUSH = 1 << 19;
    /** Hidden terrain: the hooks that notice ground going away. */
    public static final int HIDDEN_CHUNKS = 1 << 20;
    private static final int SLOD_CORE = SLOD_TASK | SLOD_OUTPUT | SLOD_SECTION | SLOD_MANAGER;
    private static final int SLOD_WATER = SLOD_CORE | SLOD_WATER_EMIT | SLOD_WATER_SKIP;

    public static final int EARLY_RENDERER = 1 << 12;
    public static final int EARLY_EXTRACTOR = 1 << 13;
    private static final int EARLY_ALL = EARLY_RENDERER | EARLY_EXTRACTOR;

    public static final int PACER_ALL = 1 << 14;
    public static final int SODIUM_UI_BRIDGE = 1 << 15;

    private static final AtomicInteger CONFIRMED = new AtomicInteger();

    private MixinHooks() {
    }

    public static int bits() {
        return CONFIRMED.get();
    }

    public static void confirm(final int mask) {
        CONFIRMED.getAndUpdate(v -> v | mask);
    }

    public static boolean has(final int mask) {
        return (CONFIRMED.get() & mask) == mask;
    }

    public static boolean vanillaLodReady() {
        return has(VLOD_CORE);
    }

    public static boolean vanillaWaterReady() {
        return has(VLOD_WATER);
    }

    public static boolean vanillaFacesReady() {
        return has(VLOD_CORE | VLOD_FACES);
    }

    public static boolean sodiumLodReady() {
        return has(SLOD_CORE);
    }

    public static boolean hiddenChunksReady() {
        return has(HIDDEN_CHUNKS);
    }

    public static boolean sodiumFacesReady() {
        return has(SLOD_CORE | SLOD_FACES_COLLECT | SLOD_FACES_FLUSH);
    }

    public static boolean sodiumWaterReady() {
        return has(SLOD_WATER);
    }

    public static boolean earlyUploadReady() {
        return has(EARLY_ALL);
    }

    public static boolean pacerReady() {
        return has(PACER_ALL);
    }

    public static boolean sodiumUiBridgeReady() {
        return has(SODIUM_UI_BRIDGE);
    }
}
