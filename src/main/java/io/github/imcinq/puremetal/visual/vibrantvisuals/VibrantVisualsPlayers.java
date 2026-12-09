package io.github.imcinq.puremetal.visual.vibrantvisuals;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.player.AbstractClientPlayer;
import net.minecraft.util.Mth;
import net.minecraft.world.phys.Vec3;

/**
 * The players' shadow casters for Vibrant Visuals' traced shadow map (the voxel volume holds no entities): each visible player within 64 blocks as six oriented
 * boxes in the proportions of the player model (head, body, arms, legs; 15/16 of the model's pixels, as the player renderer scales it), posed with the body and
 * head turn, the head's pitch and the walk swing; crouching bends the upper body forward, swimming and elytra flight lay the model along the look direction.
 * shortcut: boxes approximate the model (no held items, armor or sitting pose), upgrade by drawing the entity models into the map when shadows need more.
 */
final class VibrantVisualsPlayers {
    private static final double RANGE = 64.0;
    private static final int PLAYERS = VibrantVisualsShadow.MAX_BOXES / VibrantVisualsShadow.BOXES_PER_PLAYER;

    private VibrantVisualsPlayers() {
    }

    /** Fills {@code out} with the boxes (VVBox floats, volume coordinates: world minus {@code window}) of the nearest players; returns the box count. */
    static int collect(final float partial, final double[] cam, final int[] window, final float[] out) {
        ClientLevel level = Minecraft.getInstance().level;
        if (level == null) {
            return 0;
        }
        List<AbstractClientPlayer> near = new ArrayList<>();
        for (AbstractClientPlayer p : level.players()) {
            if (!p.isSpectator() && !p.isInvisible() && !p.isSleeping() && p.distanceToSqr(cam[0], cam[1], cam[2]) < RANGE * RANGE) {
                near.add(p);
            }
        }
        near.sort(Comparator.comparingDouble(p -> p.distanceToSqr(cam[0], cam[1], cam[2])));
        int n = 0;
        for (int i = 0; i < Math.min(near.size(), PLAYERS); i++) {
            n = pose(near.get(i), partial, window, out, n);
        }
        return n;
    }

    private static int pose(final AbstractClientPlayer p, final float partial, final int[] window, final float[] out, int n) {
        Vec3 pos = p.getPosition(partial);
        float px = p.getScale() * 0.9375F / 16.0F; // one model pixel in blocks
        float yaw = (float)Math.toRadians(Mth.rotLerp(partial, p.yBodyRotO, p.yBodyRot));
        float headYaw = (float)Math.toRadians(Mth.rotLerp(partial, p.yHeadRotO, p.yHeadRot));
        float pitch = (float)Math.toRadians(p.getXRot(partial));
        float[] f = {-Mth.sin(yaw), 0.0F, Mth.cos(yaw)}, r = {-Mth.cos(yaw), 0.0F, -Mth.sin(yaw)}, u = {0.0F, 1.0F, 0.0F};
        float[] feet = {(float)(pos.x - window[0]), (float)(pos.y - window[1]), (float)(pos.z - window[2])};
        boolean lying = p.isVisuallySwimming() || p.isFallFlying() || p.isAutoSpinAttack();
        if (lying) {
            // the model lies along the look direction, belly down, its middle at the middle of the 0.6 block box
            Vec3 look = p.getViewVector(partial);
            u = new float[] {(float)look.x, (float)look.y, (float)look.z};
            f = cross(u, r);
            for (int i = 0; i < 3; i++) {
                feet[i] += (i == 1 ? 0.3F * p.getScale() : 0.0F) - u[i] * 16.0F * px;
            }
        }
        float walk = p.walkAnimation.position(partial) * 0.6662F, speed = Math.min(p.walkAnimation.speed(partial), 1.0F);
        float[] hip = at(feet, r, u, f, 0.0F, 12.0F * px, 0.0F);
        // the upper body: bent forward about the hip while crouching
        float[] ub = u, fb = f;
        if (p.isCrouching() && !lying) {
            ub = add(scale(u, Mth.cos(0.5F)), scale(f, Mth.sin(0.5F)));
            fb = add(scale(f, Mth.cos(0.5F)), scale(u, -Mth.sin(0.5F)));
        }
        n = box(out, n, at(hip, r, ub, fb, 0.0F, 6.0F * px, 0.0F), r, ub, 4.0F * px, 6.0F * px, 2.0F * px);
        // head: turned by the head yaw (relative to the body) and tilted by the pitch about the neck
        float[] rh = r, uh = ub, fh = fb;
        if (!lying) {
            float rel = headYaw - yaw;
            rh = add(scale(r, Mth.cos(rel)), scale(f, -Mth.sin(rel))); // the right vector of yaw + rel
            fh = cross(ub, rh);
            uh = add(scale(ub, Mth.cos(pitch)), scale(fh, Mth.sin(pitch)));
        }
        n = box(out, n, add(at(hip, r, ub, fb, 0.0F, 12.0F * px, 0.0F), scale(uh, 4.0F * px)), rh, uh, 4.0F * px, 4.0F * px, 4.0F * px);
        // arms from the shoulders, legs from the hip, swinging opposite each other
        for (int side = -1; side <= 1; side += 2) {
            float arm = Mth.cos(walk + (side > 0 ? Mth.PI : 0.0F)) * speed;
            float leg = Mth.cos(walk + (side > 0 ? 0.0F : Mth.PI)) * 1.4F * speed;
            float[] ua = add(scale(ub, Mth.cos(arm)), scale(fb, -Mth.sin(arm)));
            n = box(out, n, add(at(hip, r, ub, fb, side * 6.0F * px, 10.0F * px, 0.0F), scale(ua, -4.0F * px)), r, ua, 2.0F * px, 6.0F * px, 2.0F * px);
            float[] ul = add(scale(u, Mth.cos(leg)), scale(f, -Mth.sin(leg)));
            n = box(out, n, add(at(hip, r, u, f, side * 2.0F * px, 0.0F, 0.0F), scale(ul, -6.0F * px)), r, ul, 2.0F * px, 6.0F * px, 2.0F * px);
        }
        return n;
    }

    /** {@code o} moved by x along r, y along u, z along f. */
    private static float[] at(final float[] o, final float[] r, final float[] u, final float[] f, final float x, final float y, final float z) {
        return new float[] {o[0] + r[0] * x + u[0] * y + f[0] * z, o[1] + r[1] * x + u[1] * y + f[1] * z, o[2] + r[2] * x + u[2] * y + f[2] * z};
    }

    private static float[] add(final float[] a, final float[] b) {
        return new float[] {a[0] + b[0], a[1] + b[1], a[2] + b[2]};
    }

    private static float[] scale(final float[] a, final float s) {
        return new float[] {a[0] * s, a[1] * s, a[2] * s};
    }

    private static float[] cross(final float[] a, final float[] b) {
        return new float[] {a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]};
    }

    /** One VVBox: centre and half extents along u, v and their cross product. */
    private static int box(final float[] out, final int n, final float[] c, final float[] u, final float[] v, final float hu, final float hv, final float hw) {
        if (n >= VibrantVisualsShadow.MAX_BOXES) {
            return n;
        }
        int o = n * VibrantVisualsShadow.BOX_FLOATS;
        out[o] = c[0];
        out[o + 1] = c[1];
        out[o + 2] = c[2];
        out[o + 3] = hu;
        out[o + 4] = u[0];
        out[o + 5] = u[1];
        out[o + 6] = u[2];
        out[o + 7] = hv;
        out[o + 8] = v[0];
        out[o + 9] = v[1];
        out[o + 10] = v[2];
        out[o + 11] = hw;
        return n + 1;
    }
}
