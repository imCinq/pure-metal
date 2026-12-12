package io.github.imcinq.puremetal.visual;

import java.lang.ref.WeakReference;
import java.util.Locale;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.multiplayer.ServerData;
import net.minecraft.core.BlockPos;

/**
 * Rare aurora nights (High and Ultra, client only). A night is picked from a seed and the night number, so a reload never rerolls it and every Pure Metal
 * player on one server sees the same nights: the world seed in singleplayer, the lowercased server address in multiplayer (clients are not sent the seed).
 * About 1 night in 8 shows a faint aurora everywhere, about 1 in 3 in cold biomes, where it is also brighter. Clear weather only, fading in after dusk and out
 * before dawn. A clock that stops (lobbies with a locked time) turns it off, so a frozen night is never lit forever.
 */
public final class Aurora {
    private static final double CHANCE_ANY = 1.0 / 8.0;
    private static final double CHANCE_COLD = 1.0 / 3.0;
    private static final double WARM_STRENGTH = 0.45;
    // A running clock may reach the client only in jumps; two minutes without a change is a locked clock, not a slow sync.
    private static final long FROZEN_NANOS = 120_000_000_000L;
    /** Dev only: -Dpuremetal.auroraForce=true makes every clear night an aurora night (cold strength), to review the look. */
    private static final boolean FORCE = Boolean.getBoolean("puremetal.auroraForce");

    private static WeakReference<ClientLevel> lastWorld = new WeakReference<>(null);
    private static double level;
    private static long lastClock = Long.MIN_VALUE;
    private static long clockChangedAt;
    private static long lastFrame;

    private Aurora() {
    }

    /** The night's pick in [0, 1): below CHANCE_ANY every biome gets it, below CHANCE_COLD only cold ones. */
    static double pick(final long seed, final long night) {
        long h = seed ^ (night * 0x9E3779B97F4A7C15L);
        h = (h ^ (h >>> 30)) * 0xBF58476D1CE4E5B9L;
        h = (h ^ (h >>> 27)) * 0x94D049BB133111EBL;
        h ^= h >>> 31;
        return (h >>> 11) * 0x1.0p-53;
    }

    /** Target strength for one frame (0 off, 1 full), before easing. */
    static double target(final double pick, final boolean cold, final double sunElevationDegrees, final double rain) {
        double chance = cold ? CHANCE_COLD : CHANCE_ANY;
        if (pick >= chance) {
            return 0.0;
        }
        double night = SunModel.smoothstep(-1.0, -7.0, sunElevationDegrees); // from just after sunset to just before sunrise
        double clear = 1.0 - SunModel.smoothstep(0.0, 0.3, rain);
        return night * clear * (cold ? 1.0 : WARM_STRENGTH);
    }

    /** This frame's eased strength for the sky shader, 0 when the option or the preset leaves it off. */
    public static double update(final ClientLevel world, final double x, final double y, final double z, final double sunElevationDegrees, final double rain) {
        long now = System.nanoTime();
        double dt = lastFrame == 0L ? 0.0 : Math.min((now - lastFrame) * 1e-9, 0.5);
        lastFrame = now;
        if (lastWorld.get() != world) {
            // Another world (or server) starts dark: the last world's aurora must not linger while this one's night is unknown.
            lastWorld = new WeakReference<>(world);
            level = 0.0;
            lastClock = Long.MIN_VALUE;
            clockChangedAt = 0L;
        }
        double goal = 0.0;
        if (Shaders.auroraActive()) {
            long clock = world.getOverworldClockTime();
            if (clock != lastClock) {
                lastClock = clock;
                clockChangedAt = now;
            }
            boolean moving = FORCE || now - clockChangedAt < FROZEN_NANOS;
            if (moving) {
                long night = Math.floorDiv(clock - 12000L, 24000L);
                BlockPos pos = BlockPos.containing(x, y, z);
                boolean cold = world.getBiome(pos).value().getBaseTemperature() < 0.15f;
                goal = target(FORCE ? 0.0 : pick(seed(), night), cold || FORCE, sunElevationDegrees, rain);
            }
        }
        // About 8 seconds to fade fully: walking into a snowy biome or a clock jump never switches it on at once.
        double step = dt / 8.0;
        level += Math.clamp(goal - level, -step, step);
        return level;
    }

    /** The world seed in singleplayer, a hash of the lowercased server address in multiplayer (also the rainbow's seed). */
    static long seed() {
        Minecraft mc = Minecraft.getInstance();
        var server = mc.getSingleplayerServer();
        if (server != null) {
            return server.overworld().getSeed();
        }
        ServerData data = mc.getCurrentServer();
        String address = data != null && data.ip != null ? data.ip.trim().toLowerCase(Locale.ROOT) : "";
        long h = 0xCBF29CE484222325L;
        for (int i = 0; i < address.length(); i++) {
            h = (h ^ address.charAt(i)) * 0x100000001B3L;
        }
        return h;
    }
}
