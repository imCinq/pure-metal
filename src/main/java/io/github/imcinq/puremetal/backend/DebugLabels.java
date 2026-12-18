package io.github.imcinq.puremetal.backend;

import com.mojang.renderpearl.api.device.GpuDebugOptions;

import java.lang.invoke.MethodHandle;
import java.lang.invoke.MethodHandles;
import java.lang.invoke.MethodType;

/**
 * Whether GPU objects get debug labels. 26.4 passes the --renderDebugLabels launch flag as
 * GpuDebugOptions.useLabels(); 26.4.1 removed that accessor. One jar runs on both, so the
 * accessor is looked up at runtime; without it, -Dpuremetal.debugLabels=true turns labels on.
 */
final class DebugLabels {
    private static final MethodHandle USE_LABELS = find();

    private DebugLabels() {
    }

    private static MethodHandle find() {
        try {
            return MethodHandles.publicLookup().findVirtual(GpuDebugOptions.class, "useLabels", MethodType.methodType(boolean.class));
        } catch (ReflectiveOperationException e) {
            return null;
        }
    }

    static boolean enabled(GpuDebugOptions options) {
        if (Boolean.getBoolean("puremetal.debugLabels")) {
            return true;
        }
        if (USE_LABELS == null || options == null) {
            return false;
        }
        try {
            return (boolean) USE_LABELS.invoke(options);
        } catch (Throwable t) {
            return false;
        }
    }
}
