package io.github.imcinq.puremetal.lod;

/**
 * 26.4: vanilla fluid quads carry a single light value (SectionBufferBuilder.addFluidQuad repeats it on all four corners). The merged
 * 2x2 LOD water top needs one light per corner, as in 26.3, so {@link VanillaEmitter} parks the packed corner lights here while it
 * emits the top, and SectionBufferBuilderFluidMixin uses them instead. Per mesher thread; zero (unset) means "use vanilla's value".
 */
public final class FluidCornerLight {
    private static final ThreadLocal<long[]> PENDING = ThreadLocal.withInitial(() -> new long[] {0L, 0L});
    /** True once any LOD water top was emitted, so the hook costs one static read on every fluid quad until then. */
    public static volatile boolean used;

    private FluidCornerLight() {
    }

    static void set(final long packed) {
        used = true;
        long[] slot = PENDING.get();
        slot[0] = 1L;
        slot[1] = packed;
    }

    static void clear() {
        PENDING.get()[0] = 0L;
    }

    /** The packed corner lights to use for the fluid quad being added on this thread, or {@code fallback} when none are pending. */
    public static long apply(final long fallback) {
        if (!used) {
            return fallback;
        }
        long[] slot = PENDING.get();
        return slot[0] != 0L ? slot[1] : fallback;
    }
}
