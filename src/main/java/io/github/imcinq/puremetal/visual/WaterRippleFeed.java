package io.github.imcinq.puremetal.visual;

import io.github.imcinq.puremetal.backend.MetalShaders;
import java.lang.ref.WeakReference;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.tags.FluidTags;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.vehicle.boat.AbstractBoat;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.Vec3;
import org.jspecify.annotations.Nullable;
import org.slf4j.LoggerFactory;

/**
 * Feeds {@link WaterRipples} from the world (High and Ultra): which players, mobs and boats touch the surface and where the water around the camera is. The waves are
 * worked out on their own thread, at most 60 times a second; while one batch runs the render thread leaves the field alone. Nothing runs while the water is still and
 * nobody is in it. Client thread only.
 */
final class WaterRippleFeed {
    private static final int SPAN = WaterRipples.SPAN;
    private static final int MAX_STEPS = 4;
    /** Columns looked at per update: a full round takes about a third of a second. */
    private static final int COLUMNS = 224;
    /** How far over and under the camera the surface of a column is searched. */
    private static final int UP = 24, DOWN = 40;
    /** Falling in faster than this (blocks per second) splashes. */
    private static final double SPLASH_SPEED = 3.0;
    private static final double REACH = SPAN * 0.5;

    private static final class Track {
        double x, y, z, amount, phase;
        /** A dive: where it hit the water and how deep the dent still is. */
        double splashX, splashZ, splash;
        int seen;
    }

    /** What one entity does during a batch: from and to. */
    private record Push(double x0, double z0, double a0, double x1, double z1, double a1, double radius) {
    }

    private static final Map<Integer, Track> TRACKS = new HashMap<>();
    private static final BlockPos.MutableBlockPos POS = new BlockPos.MutableBlockPos();
    private static @Nullable ExecutorService worker;
    private static @Nullable WaterRipples field;
    private static WeakReference<ClientLevel> owner = new WeakReference<>(null);
    private static volatile boolean busy;
    private static volatile boolean moving;
    private static volatile boolean broken;
    private static boolean fresh;
    private static boolean shown;
    private static boolean active;
    /** The field holds waves of another time or place: start over. */
    private static boolean stale;
    private static int shownX, shownZ;
    private static int round;
    private static int cursor;
    private static long last;

    private WaterRippleFeed() {
    }

    /** No ripples this frame and from a clean start next time; {@code free}: the field goes as well. */
    static void stop(final boolean free) {
        if (last == 0L && !shown && (!free || field == null)) {
            return;
        }
        if (shown) {
            shown = false;
            MetalShaders.waterRipples(null, false, 0, 0.0F, 0.0F, false);
        }
        active = false;
        stale = true;
        last = 0L;
        TRACKS.clear();
        if (free && !busy) {
            field = null;
            fresh = false;
        }
    }

    /** Once per frame before the water is shaded; the camera's world position. */
    static void update(final ClientLevel level, final double x, final double y, final double z, final float partial, final boolean ultra) {
        if (broken) {
            stop(true);
            return;
        }
        WaterRipples f = field;
        int cells = ultra ? 8 : 4;
        if (!busy) {
            if (owner.get() != level || f != null && f.cells != cells) {
                stop(true);
                owner = new WeakReference<>(level);
                f = null;
            }
            if (f != null && fresh) {
                fresh = false;
                shown = !stale && MetalShaders.waterRipples(f.data, true, f.size, (float)(f.originX - x), (float)(f.originZ - z), ultra);
                shownX = f.originX;
                shownZ = f.originZ;
                active = moving && !stale;
            }
            long now = System.nanoTime();
            if (last == 0L || Minecraft.getInstance().isPaused()) {
                last = now;
            }
            int steps = (int)Math.min((now - last) * 1.0E-9 / WaterRipples.STEP, 1000.0);
            if (steps > 0) {
                last += (long)(steps * WaterRipples.STEP * 1.0E9);
                advance(level, x, y, z, partial, Math.min(steps, MAX_STEPS), cells);
            }
        }
        if (shown && !active && !busy && !fresh) {
            shown = false;
            MetalShaders.waterRipples(null, false, 0, 0.0F, 0.0F, false);
        } else if (shown) {
            MetalShaders.waterRipples(null, false, SPAN * cells, (float)(shownX - x), (float)(shownZ - z), ultra);
        }
    }

    private static void advance(final ClientLevel level, final double x, final double y, final double z, final float partial, final int steps, final int cells) {
        round++;
        java.util.ArrayList<Push> pushes = null;
        for (Entity e : level.entitiesForRendering()) {
            boolean boat = e instanceof AbstractBoat;
            if (!boat && !(e instanceof LivingEntity) || e.isPassenger() || e.isSpectator() || e.isRemoved()) {
                continue;
            }
            Vec3 p = e.getPosition(partial);
            if (Math.abs(p.x - x) > REACH || Math.abs(p.z - z) > REACH) {
                continue;
            }
            double amount = depth(level, p, e.getBbHeight());
            double width = e.getBbWidth();
            amount *= boat ? 0.70 : Math.max(0.04, Math.min(0.50, 0.14 + 0.90 * (width - 0.6)));
            Track t = TRACKS.get(e.getId());
            boolean known = t != null && t.seen == round - 1 && Math.abs(p.x - t.x) < 4.0 && Math.abs(p.z - t.z) < 4.0;
            if (!known) {
                if (t == null) {
                    t = new Track();
                    TRACKS.put(e.getId(), t);
                }
                t.x = p.x;
                t.y = p.y;
                t.z = p.z;
                t.amount = amount;
                t.splash = 0.0;
                t.phase = e.getId() * 2.4; // a herd does not paddle in step
            }
            double seconds = steps * WaterRipples.STEP;
            double fall = (t.y - p.y) / seconds;
            boolean hit = known && t.amount == 0.0 && amount > 0.0 && fall > SPLASH_SPEED;
            if (hit || t.splash > 0.0) {
                // Falling in punches a dent that closes again at once: a strong ring, the higher the fall the stronger.
                double to = hit ? Math.min(1.4, 0.07 * fall) * Math.min(1.5, Math.max(0.4, width)) : t.splash < 0.01 ? 0.0 : t.splash * Math.exp(-seconds / 0.15);
                if (hit) {
                    t.splashX = p.x;
                    t.splashZ = p.z;
                    t.splash = 0.0;
                }
                if (pushes == null) {
                    pushes = new java.util.ArrayList<>();
                }
                pushes.add(new Push(t.splashX, t.splashZ, t.splash, t.splashX, t.splashZ, to, Math.max(0.35, Math.min(1.5, width))));
                t.splash = to;
            }
            double speed = Math.min(Math.hypot(p.x - t.x, p.z - t.z) / (steps * WaterRipples.STEP), 1.0);
            t.phase = (t.phase + steps * WaterRipples.STEP * 1.6 * 2.0 * Math.PI) % (2.0 * Math.PI);
            // Strokes: even a slow swimmer leaves rings, and whoever cannot stand here treads water.
            amount *= 1.0 + (boat ? 0.20 * speed : 0.55 * Math.max(speed, e.onGround() ? 0.0 : 0.7)) * Math.sin(t.phase);
            if (known && (amount != 0.0 || t.amount != 0.0) && (Math.abs(amount - t.amount) > 1.0E-4 || Math.abs(p.x - t.x) + Math.abs(p.z - t.z) > 1.0E-4)) {
                if (pushes == null) {
                    pushes = new java.util.ArrayList<>();
                }
                pushes.add(new Push(t.x, t.z, t.amount, p.x, p.z, amount, Math.max(0.2, Math.min(1.5, width * (boat ? 0.40 : 0.50)))));
            }
            t.x = p.x;
            t.y = p.y;
            t.z = p.z;
            t.amount = amount;
            t.seen = round;
        }
        if ((round & 127) == 0) {
            TRACKS.values().removeIf(t -> t.seen != round);
        }
        if (pushes == null && !active) {
            return;
        }
        WaterRipples f = field;
        int ox = ((int)Math.floor(x) >> 3 << 3) - SPAN / 2, oz = ((int)Math.floor(z) >> 3 << 3) - SPAN / 2;
        if (f == null || stale) {
            if (f == null) {
                f = new WaterRipples(cells);
                field = f;
            }
            f.reset(ox, oz);
            stale = false;
        } else if (Math.abs(f.originX - ox) > 8 || Math.abs(f.originZ - oz) > 8) {
            f.move(ox, oz);
        }
        if (pushes != null) {
            for (Push p : pushes) { // the banks close to where the waves start first
                int bx = (int)Math.floor(p.x1) - f.originX, bz = (int)Math.floor(p.z1) - f.originZ;
                for (int i = 0; i < 25; i++) {
                    int cx = bx + i % 5 - 2, cz = bz + i / 5 - 2;
                    if (cx >= 0 && cz >= 0 && cx < SPAN && cz < SPAN && Float.isNaN(f.columns[cz * SPAN + cx])) {
                        column(level, f, cx, cz, (int)Math.floor(y));
                    }
                }
            }
        }
        for (int i = 0; i < COLUMNS; i++) {
            cursor = cursor + 1605 & SPAN * SPAN - 1; // an odd stride: every column once per round, spread out
            column(level, f, cursor & SPAN - 1, cursor / SPAN, (int)Math.floor(y));
        }
        active = true;
        submit(f, pushes, steps);
    }

    private static void submit(final WaterRipples f, final @Nullable Iterable<Push> pushes, final int steps) {
        ExecutorService w = worker;
        if (w == null) {
            w = Executors.newSingleThreadExecutor(r -> {
                Thread t = new Thread(r, "Pure Metal water ripples");
                t.setDaemon(true);
                return t;
            });
            worker = w;
        }
        fresh = true; // read only once busy is false again
        busy = true;
        try {
            w.execute(() -> {
                try {
                    for (int i = 0; i < steps; i++) {
                        f.step();
                        if (pushes != null) {
                            double a = (double)i / steps, b = (i + 1.0) / steps;
                            for (Push p : pushes) {
                                f.push(p.x0 + (p.x1 - p.x0) * a, p.z0 + (p.z1 - p.z0) * a, p.radius, p.a0 + (p.a1 - p.a0) * a);
                                f.push(p.x0 + (p.x1 - p.x0) * b, p.z0 + (p.z1 - p.z0) * b, p.radius, -(p.a0 + (p.a1 - p.a0) * b));
                            }
                        }
                    }
                    moving = f.writeSlopes();
                } catch (RuntimeException | Error t) {
                    broken = true;
                    LoggerFactory.getLogger("Pure Metal").warn("Pure Metal: water ripples are off after an error", t);
                } finally {
                    busy = false;
                }
            });
        } catch (RejectedExecutionException e) {
            broken = true;
            busy = false;
        }
    }

    /** How much of a body pushes against the surface: 0 in the air, 1 with its top at the surface, back to 0 a little over a block under it. */
    private static double depth(final ClientLevel level, final Vec3 p, final double height) {
        int bx = (int)Math.floor(p.x), bz = (int)Math.floor(p.z), from = (int)Math.floor(p.y), to = (int)Math.floor(p.y + height + 1.2);
        LevelChunk chunk = level.getChunkSource().getChunkNow(bx >> 4, bz >> 4);
        if (chunk == null) {
            return 0.0;
        }
        for (int by = to; by >= from; by--) {
            float s = surface(chunk, bx, by, bz);
            if (s > 0.0F) {
                double top = by + s;
                return Math.max(0.0, Math.min(1.0, (top - p.y) / Math.max(height, 0.1))) * Math.max(0.0, Math.min(1.0, 1.0 - (top - p.y - height) / 1.2));
            }
        }
        return 0.0;
    }

    /** Height of the water surface inside this block, 0 for none (no water, or more water above). */
    private static float surface(final LevelChunk chunk, final int x, final int y, final int z) {
        if (y < chunk.getMinY() || y > chunk.getMaxY()) {
            return 0.0F;
        }
        LevelChunkSection section = chunk.getSection(chunk.getSectionIndex(y));
        if (!section.hasFluid()) {
            return 0.0F;
        }
        FluidState fluid = section.getFluidState(x & 15, y & 15, z & 15);
        return fluid.is(FluidTags.WATER) && !chunk.getFluidState(POS.set(x, y + 1, z)).is(FluidTags.WATER) ? fluid.getOwnHeight() : 0.0F;
    }

    /** The surface closest to the camera's height in a column of the field. */
    private static void column(final ClientLevel level, final WaterRipples f, final int cx, final int cz, final int y) {
        int x = f.originX + cx, z = f.originZ + cz;
        LevelChunk chunk = level.getChunkSource().getChunkNow(x >> 4, z >> 4);
        float found = chunk == null ? WaterRipples.UNKNOWN : WaterRipples.DRY;
        for (int d = 0; chunk != null && d <= DOWN; d++) {
            float s = surface(chunk, x, y - d, z);
            if (s > 0.0F) {
                found = y - d + s;
                break;
            }
            if (d > 0 && d <= UP && (s = surface(chunk, x, y + d, z)) > 0.0F) {
                found = y + d + s;
                break;
            }
        }
        int at = cz * SPAN + cx;
        if (Float.compare(f.columns[at], found) != 0) {
            f.columns[at] = found;
            f.columnsChanged = true;
        }
    }
}
