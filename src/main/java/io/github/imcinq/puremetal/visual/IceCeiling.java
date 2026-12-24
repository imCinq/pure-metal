package io.github.imcinq.puremetal.visual;

import io.github.imcinq.puremetal.backend.MetalUpscaler;
import io.github.imcinq.puremetal.scale.ScaleConfig;
import net.minecraft.client.Minecraft;
import net.minecraft.core.BlockPos;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.block.IceBlock;

/**
 * The underside of water that lies right under ice. The game draws it (without Sodium everywhere, with Sodium only in the 3 x 3 around a hole in the ice); in
 * its own look it is one more blue layer below the ice, but Water Effects shade it as the open surface, with the sky in it. So it is left out of the chunk
 * meshes while Water Effects are on, and the ice itself shows. Chunks are built again when that changes. The top side stays.
 */
public final class IceCeiling {
    private static volatile boolean hidden;

    private IceCeiling() {
    }

    /** Once per level frame, on the render thread, also while Shaders is off (that is what brings the underside back). */
    public static void frame() {
        // Without Metal no Water Effects run, whatever the saved settings say.
        boolean now = Shaders.water() && MetalUpscaler.active();
        if (now == hidden || ScaleConfig.benchLocked()) {
            return;
        }
        hidden = now;
        Minecraft mc = Minecraft.getInstance();
        // After this frame: the level is being drawn right now.
        mc.schedule(() -> {
            if (mc.level != null && mc.levelExtractor != null) {
                mc.levelExtractor.allChanged();
            }
        });
    }

    /** Must the water block at this position leave out the underside of its top? Called by the chunk builders. */
    public static boolean hides(final BlockGetter level, final BlockPos water) {
        return hidden && level.getBlockState(water.above()).getBlock() instanceof IceBlock;
    }
}
