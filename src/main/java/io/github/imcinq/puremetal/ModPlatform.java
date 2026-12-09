package io.github.imcinq.puremetal;

import java.nio.file.Path;
import java.util.List;
import java.util.Optional;
import java.util.Set;

/**
 * Thin loader abstraction so Pure Metal's shared code runs on both Fabric (primary) and NeoForge
 * without importing loader-specific classes from shared packages. Safe during early Mixin plugin startup.
 */
public interface ModPlatform {
    record ModMeta(String id, String name, String version) {
    }

    /** Optional stencil test configuration (vanilla since 26.4 on both loaders; null when a pipeline has no stencil test). */
    record StencilState(
        int frontFail, int frontDepthFail, int frontPass, int frontCompare,
        int backFail, int backDepthFail, int backPass, int backCompare,
        int readMask, int writeMask, int referenceValue
    ) {
    }

    String loaderName();

    Path gameDir();

    Path configDir();

    boolean isModLoaded(String modId);

    Optional<ModMeta> mod(String modId);

    /** Every class file entry ("a/b/C.class") in a mod's jar or roots, at most {@code maxEntries}; empty when unknown or over the limit. */
    default Optional<List<String>> classEntries(String modId, int maxEntries) {
        return Optional.empty();
    }

    /** Reads up to {@code maxBytes} of an entry inside a mod's jar or root, or empty if missing or larger than {@code maxBytes}. */
    Optional<byte[]> readEntry(String modId, String entry, int maxBytes);

    /**
     * Finds the unique non-ignored mod containing {@code classEntry} (for example {@code "com/example/Foo.class"}),
     * or empty when zero or multiple mods contain it.
     */
    Optional<ModMeta> findUniqueModForClass(String classEntry, Set<String> ignoreModIds);

    /** Raw game launch arguments (used to detect {@code --graphicsBackend} overrides). */
    List<String> launchArguments();

    /**
     * The stencil state of a {@code DepthStencilState}, or {@code null} when unused. 26.4 made stencil vanilla (StencilTest, per-face masks and
     * reference); Metal takes one reference value per encoder, so the front face's masks and reference are used (vanilla backends never set them apart).
     */
    default StencilState stencilState(final Object depthStencilState) {
        if (!(depthStencilState instanceof com.mojang.renderpearl.api.pipeline.DepthStencilState state) || state.stencilTest() == null) {
            return null;
        }
        com.mojang.renderpearl.api.pipeline.StencilTest.PerFace front = state.stencilTest().front();
        com.mojang.renderpearl.api.pipeline.StencilTest.PerFace back = state.stencilTest().back();
        return new StencilState(
            stencilOp(front.fail()), stencilOp(front.depthFail()), stencilOp(front.pass()), compareOp(front.compare()),
            stencilOp(back.fail()), stencilOp(back.depthFail()), stencilOp(back.pass()), compareOp(back.compare()),
            front.compareMask() & 0xFF, front.writeMask() & 0xFF, front.reference() & 0xFF
        );
    }

    private static int stencilOp(final com.mojang.renderpearl.api.pipeline.StencilTest.Op op) {
        return switch (op) {
            case KEEP -> 0;
            case ZERO -> 1;
            case REPLACE -> 2;
            case INCREMENT_CLAMP -> 3;
            case DECREEMENT_CLAMP -> 4;
            case INVERT -> 5;
            case INCREMENT_WRAP -> 6;
            case DECREMENT_WRAP -> 7;
        };
    }

    private static int compareOp(final com.mojang.renderpearl.api.pipeline.CompareOp op) {
        return switch (op) {
            case ALWAYS_PASS -> 0;
            case LESS_THAN -> 1;
            case LESS_THAN_OR_EQUAL -> 2;
            case EQUAL -> 3;
            case NOT_EQUAL -> 4;
            case GREATER_THAN_OR_EQUAL -> 5;
            case GREATER_THAN -> 6;
            case NEVER_PASS -> 7;
        };
    }

    static ModPlatform get() {
        return Holder.INSTANCE;
    }

    final class Holder {
        static final ModPlatform INSTANCE = load();

        private Holder() {
        }

        private static ModPlatform load() {
            ModPlatform loaded = tryInstantiate("io.github.imcinq.puremetal.FabricPlatform");
            if (loaded != null) {
                return loaded;
            }
            loaded = tryInstantiate("io.github.imcinq.puremetal.neoforge.NeoForgePlatform");
            if (loaded != null) {
                return loaded;
            }
            org.slf4j.LoggerFactory.getLogger("Pure Metal").warn(
                "Pure Metal: neither Fabric nor NeoForge platform initialized; falling back to headless platform");
            return new HeadlessFallback();
        }

        private static ModPlatform tryInstantiate(final String className) {
            try {
                Class<?> cls = Class.forName(className, true, ModPlatform.class.getClassLoader());
                return (ModPlatform) cls.getDeclaredConstructor().newInstance();
            } catch (Throwable unavailable) {
                return null;
            }
        }
    }

    /** Fallback for standalone headless unit tests run outside Fabric/NeoForge. */
    final class HeadlessFallback implements ModPlatform {
        @Override
        public String loaderName() {
            return "Headless";
        }

        @Override
        public Path gameDir() {
            return Path.of("").toAbsolutePath().normalize();
        }

        @Override
        public Path configDir() {
            return this.gameDir().resolve("config");
        }

        @Override
        public boolean isModLoaded(final String modId) {
            return false;
        }

        @Override
        public Optional<ModMeta> mod(final String modId) {
            return Optional.empty();
        }

        @Override
        public Optional<byte[]> readEntry(final String modId, final String entry, final int maxBytes) {
            return Optional.empty();
        }

        @Override
        public Optional<ModMeta> findUniqueModForClass(final String classEntry, final Set<String> ignoreModIds) {
            return Optional.empty();
        }

        @Override
        public List<String> launchArguments() {
            return List.of();
        }
    }
}
