package io.github.imcinq.puremetal.perf;

import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.client.renderer.state.level.PlayerRenderState;

/**
 * The game's culling frustum does not know about view bobbing, the hurt tilt or the nausea and portal distortion, which GameRenderer.renderLevel adds to the
 * projection afterwards. Culling tighter than the game does has to allow for them.
 */
public final class CullSway {
    /** Radians per unit of bob: 3 degrees of roll and 5 degrees of pitch at most, taken together, rounded up. */
    private static final double BOB_ANGLE = 0.1025;

    private CullSway() {
    }

    /** How far the picture may be turned away from the frustum, in blocks per block of distance. Negative: too far to cull by the frustum at all. */
    public static double of(CameraRenderState camera, PlayerRenderState player) {
        var entity = camera.entityRenderState;
        if (entity.isLiving && (entity.isDeadOrDying || entity.hurtTime > 0.0F)) return -1.0;
        if (player.portalEffectIntensity > 0.0F || player.nauseaEffectIntensity > 0.0F) return -1.0;
        return entity.isPlayer ? Math.abs(entity.bob) * BOB_ANGLE : 0.0;
    }
}
