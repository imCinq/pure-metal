package io.github.imcinq.puremetal.visual;

import java.lang.ref.WeakReference;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.Arrays;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.levelgen.Heightmap;

/**
 * The highest solid block of every column around the camera, looking through water, ice, glass and plants: whatever is below it gets no direct sun. The client's own
 * height maps stop at the water surface, so a cave roof under water does not show up in them. 256 x 256 columns, wrapped, filled near to far while the camera is under
 * water and refilled per chunk when blocks change. The shade it throws with the sun of the moment is refreshed near to far within a time budget; until then a column only
 * shades what is straight below its roof. Client thread only.
 */
public final class WaterFloor {
    public static final int SIZE = 256;
    /** Not filled yet: counts as open. */
    public static final float UNKNOWN = -2048.0F;
    private static final int SLOTS = SIZE / 16;
    /** Chunks around the camera's own; more than the 56 blocks the light reaches plus the slant of the sun. */
    private static final int RADIUS = 5;
    private static final long FIRST_NS = 3_000_000L;
    private static final long FRAME_NS = 300_000L;

    private static final long[] OWNER = new long[SLOTS * SLOTS];
    private static final boolean[] VALID = new boolean[SLOTS * SLOTS];
    private static final float[] ROOF = new float[SIZE * SIZE];
    /** Chunks whose shade has to be worked out again, and the light it was worked out for. */
    private static final boolean[] STALE = new boolean[SLOTS * SLOTS];
    private static final long SHADE_NS = 300_000L;
    /** The sun moved this far (blocks aside per block of height): refresh all shade. About once a second. */
    private static final double SLOPE_STEP = 0.004;
    private static double shadeX = 99.0, shadeZ = 99.0;
    private static float shadeSurface;
    private static int lastX, lastZ;
    /** The shade heights ({@link WaterShade}) the shader reads, each with the roof itself behind it: half floats, row by row. */
    static final ByteBuffer DATA = ByteBuffer.allocateDirect(SIZE * SIZE * 4).order(ByteOrder.nativeOrder());
    private static volatile WeakReference<ClientLevel> owner = new WeakReference<>(null);

    private WaterFloor() {
    }

    private static int slot(final int cx, final int cz) {
        return (cz & SLOTS - 1) * SLOTS + (cx & SLOTS - 1);
    }

    private static long key(final int cx, final int cz) {
        return (long)cz << 32 | cx & 0xFFFFFFFFL;
    }

    /** A chunk was loaded or one of its blocks changed (chunks of other levels, also on the server thread, are ignored). */
    public static void changed(final LevelChunk chunk) {
        if (chunk.getLevel() != owner.get()) {
            return;
        }
        int cx = chunk.getPos().x(), cz = chunk.getPos().z();
        int s = slot(cx, cz);
        if (OWNER[s] == key(cx, cz)) {
            VALID[s] = false;
        }
    }

    /** Fills missing chunks within the time budget ({@code first}: the camera just went under water). True when the data changed. */
    static boolean update(final ClientLevel level, final int bx, final int bz, final double[] sun, final double surface, final double sheetSunScale, final boolean first) {
        int ccx = bx >> 4, ccz = bz >> 4;
        boolean jumped = Math.abs(ccx - lastX) > 2 || Math.abs(ccz - lastZ) > 2;
        lastX = ccx;
        lastZ = ccz;
        // The light in the water, bent towards the vertical (the same slant as in uw_shade).
        double sx = sun[0] / 1.333, sz = sun[2] / 1.333, up = Math.sqrt(Math.max(1.0 - sx * sx - sz * sz, 1.0E-4));
        sx = sheetSunScale > 0 ? sun[0] * sheetSunScale : sx / up;
        sz = sheetSunScale > 0 ? sun[2] * sheetSunScale : sz / up;
        // A sheet has no lake ceiling to cap the heights of sunward obstacles.
        float ceiling = sheetSunScale > 0 ? Float.POSITIVE_INFINITY : (float)surface;
        if (Math.abs(sx - shadeX) > SLOPE_STEP || Math.abs(sz - shadeZ) > SLOPE_STEP || ceiling != shadeSurface) {
            shadeX = sx;
            shadeZ = sz;
            shadeSurface = ceiling;
            Arrays.fill(STALE, true);
        }
        // Another level or a teleport: the wrapped map still holds the place before.
        boolean changed = owner.get() != level || jumped;
        if (changed) {
            owner = new WeakReference<>(level);
            Arrays.fill(VALID, false);
            Arrays.fill(OWNER, Long.MIN_VALUE);
            Arrays.fill(ROOF, UNKNOWN);
            for (int i = 0; i < SIZE * SIZE; i++) {
                DATA.putShort(i * 4, Float.floatToFloat16(UNKNOWN));
                DATA.putShort(i * 4 + 2, Float.floatToFloat16(UNKNOWN));
            }
        }
        long deadline = System.nanoTime() + (first || jumped ? FIRST_NS : FRAME_NS);
        for (int i = 0; i < RINGS.length; i += 2) {
            int cx = ccx + RINGS[i], cz = ccz + RINGS[i + 1], s = slot(cx, cz);
            boolean mine = OWNER[s] == key(cx, cz);
            if (mine && VALID[s]) {
                continue;
            }
            LevelChunk chunk = level.getChunkSource().getChunkNow(cx, cz);
            if (chunk == null && mine) {
                continue;
            }
            fill(chunk, cx, cz);
            if (!mine) {
                straightDown(cx, cz);
            }
            changed = true;
            staleAround(cx, cz);
            OWNER[s] = key(cx, cz);
            VALID[s] = chunk != null;
            if (System.nanoTime() > deadline) {
                return changed;
            }
        }
        deadline = System.nanoTime() + SHADE_NS;
        for (int i = 0; i < RINGS.length; i += 2) {
            int cx = ccx + RINGS[i], cz = ccz + RINGS[i + 1], s = slot(cx, cz);
            if (STALE[s]) {
                STALE[s] = false;
                changed |= shade(cx, cz, shadeX, shadeZ, shadeSurface);
                if (System.nanoTime() > deadline) {
                    break;
                }
            }
        }
        return changed;
    }

    /** Chunk offsets around the camera, near to far. */
    private static final int[] RINGS = rings();

    private static int[] rings() {
        int[] out = new int[(2 * RADIUS + 1) * (2 * RADIUS + 1) * 2];
        int n = 0;
        for (int r = 0; r <= RADIUS; r++) {
            for (int dz = -r; dz <= r; dz++) {
                for (int dx = -r; dx <= r; dx += Math.abs(dz) == r ? 1 : 2 * r) {
                    out[n++] = dx;
                    out[n++] = dz;
                }
            }
        }
        return out;
    }

    /** The roof of this chunk changed: so did the shade of every chunk that looks through it towards the sun (up to 64 blocks of height, WaterShade). */
    private static void staleAround(final int cx, final int cz) {
        int x0 = cx - (int)Math.ceil(Math.max(shadeX * 4.0, 0.0)), x1 = cx + (int)Math.ceil(Math.max(-shadeX * 4.0, 0.0));
        int z0 = cz - (int)Math.ceil(Math.max(shadeZ * 4.0, 0.0)), z1 = cz + (int)Math.ceil(Math.max(-shadeZ * 4.0, 0.0));
        for (int z = z0; z <= z1; z++) {
            for (int x = x0; x <= x1; x++) {
                STALE[slot(x, z)] = true;
            }
        }
    }

    /** A first guess without the slant of the sun, so that nothing of another place shows. */
    private static void straightDown(final int cx, final int cz) {
        for (int z = 0; z < 16; z++) {
            int row = ((cz & SLOTS - 1) * 16 + z) * SIZE + (cx & SLOTS - 1) * 16;
            for (int x = 0; x < 16; x++) {
                DATA.putShort((row + x) * 4, Float.floatToFloat16(Math.min(ROOF[row + x], shadeSurface + 1.0F)));
            }
        }
    }

    private static boolean shade(final int cx, final int cz, final double slopeX, final double slopeZ, final float surface) {
        boolean changed = false;
        for (int z = cz * 16; z < cz * 16 + 16; z++) {
            for (int x = cx * 16; x < cx * 16 + 16; x++) {
                short value = Float.floatToFloat16(WaterShade.height(ROOF, SIZE, x, z, slopeX, slopeZ, surface));
                int at = ((z & SIZE - 1) * SIZE + (x & SIZE - 1)) * 4;
                if (DATA.getShort(at) != value) {
                    DATA.putShort(at, value);
                    changed = true;
                }
            }
        }
        return changed;
    }

    private static void fill(final LevelChunk chunk, final int cx, final int cz) {
        for (int z = 0; z < 16; z++) {
            int row = ((cz & SLOTS - 1) * 16 + z) * SIZE + (cx & SLOTS - 1) * 16;
            for (int x = 0; x < 16; x++) {
                ROOF[row + x] = chunk == null ? UNKNOWN : top(chunk, x, z);
                DATA.putShort((row + x) * 4 + 2, Float.floatToFloat16(ROOF[row + x]));
            }
        }
    }

    private static float top(final LevelChunk chunk, final int x, final int z) {
        int y = chunk.getHeight(Heightmap.Types.MOTION_BLOCKING_NO_LEAVES, x, z);
        // The heightmap includes water. A tall waterfall can extend all the way to build height.
        int bottom = chunk.getMinY();
        for (; y >= bottom; y--) {
            LevelChunkSection section = chunk.getSection(chunk.getSectionIndex(y));
            if (section.hasOnlyAir()) {
                y &= ~15; // on to the section below
                continue;
            }
            BlockState state = section.getBlockState(x, y & 15, z);
            if (state.canOcclude()) return y + 1.0F;
        }
        return UNKNOWN;
    }
}
