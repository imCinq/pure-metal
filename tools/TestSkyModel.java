import io.github.imcinq.puremetal.visual.SkyModel;
import io.github.imcinq.puremetal.visual.SunModel;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * Offline test of the Shaders phase 6 sky model and grading (pure Java, no Minecraft classes). Checks the parameter block layout, the profile table (finite,
 * 1 at the zenith, smooth over the elevation and over the time of day, redder toward the horizon at a low sun), the corona and glow inputs over a day, and the
 * grading block (luminance neutral gains, warm sunset, neutral noon, cool night, rain toward neutral). With a directory argument it also writes the parameter
 * blocks of five scenes (noon, golden, sunset, night, rain; vanilla plains colors from the 26.3 timeline) for tools/test_shaders_sky.m, which renders the look images:
 * <pre>
 *   javac -d /path/to/scratch src/main/java/io/github/imcinq/puremetal/visual/SunModel.java src/main/java/io/github/imcinq/puremetal/visual/SunPass.java \
 *     src/main/java/io/github/imcinq/puremetal/visual/SkyModel.java tools/TestSkyModel.java
 *   java -cp /path/to/scratch TestSkyModel /path/to/scratch/sky
 * </pre>
 */
public final class TestSkyModel {
    private static int checks;

    private static void check(final boolean ok, final String message) {
        checks++;
        if (!ok) {
            throw new AssertionError(message);
        }
    }

    /**
     * A scene: vanilla's sun angle in radians (0 at noon), weather and the vanilla colors of a plains biome at that time from the 26.3 day timeline
     * (data/minecraft/timeline/day.json: sky and fog color multipliers, sunrise color; the fog leans toward the sunrise color when looking at the sun; rain with
     * the 1.21 weather darkening). Times: noon 6000, golden hour 11902 (sun 12 degrees with the 30 degree tilt), sunset 12493 (4 degrees), night 18000
     * (full moon at 60 degrees), rain at noon.
     */
    private record Scene(String name, double sunAngle, double rain, double thunder, double[] sky, double[] fog, double[] sunrise) {
    }

    private static final Scene[] SCENES = {
        new Scene("noon", 0.00000, 0.0, 0.0, new double[] {0.4706, 0.6549, 1.0000}, new double[] {0.7114, 0.8188, 1.0000}, new double[] {1.0000, 0.8980, 0.2000, 0.0000}),
        new Scene("golden", 1.32834, 0.0, 0.0, new double[] {0.4615, 0.6422, 0.9806}, new double[] {0.7741, 0.7553, 0.7366}, new double[] {0.9399, 0.6494, 0.2000, 0.3486}),
        new Scene("sunset", 1.49018, 0.0, 0.0, new double[] {0.3072, 0.4275, 0.6528}, new double[] {0.8037, 0.4712, 0.2910}, new double[] {0.8804, 0.4529, 0.2000, 0.8997}),
        new Scene("night", 3.14159, 0.0, 0.0, new double[] {0.0000, 0.0000, 0.0000}, new double[] {0.0378, 0.0425, 0.0736}, new double[] {0.7000, 0.2000, 0.2000, 0.0000}),
        new Scene("rain", 0.00000, 1.0, 0.0, new double[] {0.4046, 0.4506, 0.5369}, new double[] {0.3557, 0.4094, 0.6000}, new double[] {1.0000, 0.8980, 0.2000, 0.0000}),
    };

    private static SkyModel scene(final Scene s, final double tilt) {
        SkyModel m = new SkyModel();
        double a = s.sunAngle;
        SunModel.direction(a, tilt, m.sunDir);
        SunModel.direction(a + Math.PI, tilt, m.moonDir);
        m.moonPhase = 0;
        m.rain = s.rain;
        m.thunder = s.thunder;
        System.arraycopy(s.sky, 0, m.skyColor, 0, 3);
        System.arraycopy(s.fog, 0, m.fogColor, 0, 3);
        System.arraycopy(s.sunrise, 0, m.sunriseColor, 0, 4);
        m.skyEnd = 192.0;
        m.compute();
        return m;
    }

    /** The shader's peak normalized Henyey-Greenstein lobe (pm_sky_lobe). */
    private static double lobe(final double c, final double g) {
        return Math.pow((1.0 - g) * (1.0 - g) / Math.max(1.0 + g * g - 2.0 * g * c, 1e-6), 1.5);
    }

    public static void main(final String[] args) throws IOException {
        check(SkyModel.PARAM_BYTES == 64 + 12 * 16 + 128 * 16, "PMSkyParams size");
        // Bin mapping: monotonic, symmetric, the horizon between bins 31 and 32, the zenith at 63.
        for (int i = 1; i < SkyModel.LUT_BINS; i++) {
            check(SkyModel.binSine(i) > SkyModel.binSine(i - 1), "bin sines increase");
        }
        check(SkyModel.binSine(63) == 1.0 && SkyModel.binSine(0) == -1.0, "bin ends");

        // A whole day in 0.25 degree steps of the sun angle: every output finite, the table continuous in time.
        SkyModel day = new SkyModel();
        float[] prev = null;
        long t0 = System.nanoTime();
        int frames = 0;
        double maxStep = 0.0;
        double maxMie = 0.0;
        for (double ang = -180.0; ang <= 180.0; ang += 0.25, frames++) {
            double a = Math.toRadians(ang);
            SunModel.direction(a, SunModel.TILT_DEGREES, day.sunDir);
            SunModel.direction(a + Math.PI, SunModel.TILT_DEGREES, day.moonDir);
            day.skyColor[0] = 0.47;
            day.skyColor[1] = 0.65;
            day.skyColor[2] = 1.0;
            day.compute();
            for (float v : day.lut) {
                check(Float.isFinite(v) && v >= 0.0F && v <= 4.0F, "table value finite and bounded at " + ang);
            }
            check(Math.abs(day.lut[63 * 8] - 1.0F) < 1e-5 && Math.abs(day.lut[63 * 8 + 2] - 1.0F) < 1e-5, "profile 1 at the zenith");
            check(Double.isFinite(day.sunCorona) && Double.isFinite(day.moonCorona) && day.sunCorona >= 0.0 && day.moonCorona >= 0.0, "corona finite");
            if (prev != null) {
                // Above the horizon (below it the fog weight is 1 and the table does not show): the profile and the corona profile.
                for (int i = 32 * 8; i < prev.length; i++) {
                    double d = Math.abs(prev[i] - day.lut[i]);
                    if ((i & 7) < 3) {
                        maxStep = Math.max(maxStep, d);
                    } else if ((i & 7) >= 4 && (i & 7) < 7) {
                        maxMie = Math.max(maxMie, d);
                    }
                }
            }
            prev = day.lut.clone();
        }
        long ms = (System.nanoTime() - t0) / 1_000_000;
        // 0.25 degrees of sun angle is about 0.8 s of game time: the sky changes by a small fraction per step, never jumps.
        // The fastest change is at twilight (the zenith darkens first); it is still a ramp over seconds, never a jump.
        check(maxStep < 0.25 && maxMie < 0.5, "table continuous over the day, max step " + maxStep + ", corona profile " + maxMie);
        System.out.printf("day sweep: %d frames, %d ms total (first use of each degree table included), max step per 0.25 degrees: profile %.4f, corona profile %.4f%n",
            frames, ms, maxStep, maxMie);
        // Steady state: per frame cost once the tables exist.
        t0 = System.nanoTime();
        for (int i = 0; i < 2000; i++) {
            double a = Math.toRadians(-20.0 + i * 0.001);
            SunModel.direction(a, SunModel.TILT_DEGREES, day.sunDir);
            day.compute();
        }
        System.out.printf("steady compute: %.1f us per frame%n", (System.nanoTime() - t0) / 2000.0 / 1000.0);

        // Profiles: smooth over the elevation (adjacent bins above the horizon), redder toward the horizon at a low sun.
        for (Scene s : SCENES) {
            SkyModel m = scene(s, SunModel.TILT_DEGREES);
            double worst = 0.0;
            for (int i = 33; i < SkyModel.LUT_BINS; i++) {
                for (int c = 0; c < 3; c++) {
                    worst = Math.max(worst, Math.abs(m.lut[i * 8 + c] - m.lut[(i - 1) * 8 + c]));
                }
            }
            check(worst < 0.25, s.name + ": profile smooth over elevation, max bin step " + worst);
            double hr = m.lut[33 * 8], hb = m.lut[33 * 8 + 2];
            check(hr >= hb, s.name + ": the horizon is not bluer than the zenith (red profile " + hr + ", blue " + hb + ")");
            System.out.printf("%-6s sun %.1f deg: horizon profile (%.2f %.2f %.2f), 20 deg (%.2f %.2f %.2f), corona %.3f color (%.2f %.2f %.2f), moon %.3f, glow %.2f%n",
                s.name, m.sunElevation, m.lut[33 * 8], m.lut[33 * 8 + 1], m.lut[33 * 8 + 2], m.lut[42 * 8], m.lut[42 * 8 + 1], m.lut[42 * 8 + 2],
                m.sunCorona, m.sunCoronaColor[0], m.sunCoronaColor[1], m.sunCoronaColor[2], m.moonCorona, m.glowAlpha);
        }
        SkyModel sunset = scene(SCENES[2], SunModel.TILT_DEGREES);
        check(sunset.sunCoronaColor[2] < 0.6 * sunset.sunCoronaColor[0], "sunset corona is warm");
        check(sunset.glowAlpha > 0.8 && sunset.zenith[2] > 1.5 * sunset.zenith[0], "sunset: a strong band under a blue-violet zenith");
        SkyModel noon = scene(SCENES[0], SunModel.TILT_DEGREES);
        check(noon.sunCoronaColor[2] > 0.7 * noon.sunCoronaColor[0], "noon corona is near white");
        check(Math.abs(noon.zenith[0] - 0.24) < 0.02 && Math.abs(noon.zenith[1] - 0.50) < 0.02 && Math.abs(noon.zenith[2] - 0.96) < 0.02,
            "noon zenith about 0.24 0.50 0.96: " + noon.zenith[0] + " " + noon.zenith[1] + " " + noon.zenith[2]);
        // The halo 6 degrees from the noon sun (the shader's peak normalized lobes, Mie profile about 1 high up): about +0.35.
        double c6 = Math.cos(Math.toRadians(6.0));
        double halo = noon.sunCorona * (noon.sunLobes[0] * lobe(c6, 0.90) + noon.sunLobes[1] * lobe(c6, 0.76) + noon.sunLobes[2] * lobe(c6, 0.55));
        check(halo > 0.28 && halo < 0.42, "noon halo at 6 degrees " + halo);
        SkyModel rain = scene(SCENES[4], SunModel.TILT_DEGREES);
        check(rain.sunCorona < 0.4 * noon.sunCorona && rain.sunLobes[0] == 0.0 && rain.desaturation > 0.5, "rain: a soft wide patch, desaturated");
        SkyModel night = scene(SCENES[3], SunModel.TILT_DEGREES);
        check(night.sunCorona == 0.0 && night.moonCorona > 0.1, "night: no sun corona, a moon halo");
        check(night.zenith[2] > 0.06 && night.zenith[2] > 2.0 * night.zenith[0], "night: a navy floor " + night.zenith[2]);
        System.out.printf("noon zenith (%.3f %.3f %.3f), halo at 6 deg %.3f; sunset zenith (%.3f %.3f %.3f) band %.2f; night zenith (%.3f %.3f %.3f), moon %.3f%n",
            noon.zenith[0], noon.zenith[1], noon.zenith[2], halo, sunset.zenith[0], sunset.zenith[1], sunset.zenith[2], sunset.glowAlpha,
            night.zenith[0], night.zenith[1], night.zenith[2], night.moonCorona);

        // Grading: gains keep the luminance (times the night gain), every value finite and in the native range; noon vivid with contrast, sunset warm, night
        // cool and brighter, rain toward neutral, other dimensions neutral.
        float[] g = new float[SkyModel.GRADE_FLOATS];
        for (double e = -40.0; e <= 90.0; e += 0.5) {
            SkyModel.grading(e, 0.0, 0.0, true, g);
            double l = 0.2126 * g[0] + 0.7152 * g[1] + 0.0722 * g[2];
            check(l > 1.0 - 1e-5 && l < 1.12 + 1e-5 && (e < -7.0 || Math.abs(l - 1.0) < 1e-5), "white balance keeps the luminance at " + e + ": " + l);
            check(g[3] <= SkyModel.VIBRANCE_MAX, "vibrance capped");
            for (float v : g) {
                check(Float.isFinite(v) && v >= 0.0F && v <= 4.0F, "grading finite and in the native range");
            }
        }
        SkyModel.grading(60.0, 0.0, 0.0, true, g);
        check(g[3] > 1.2F && g[8] > 1.1F && g[7] > 0.6F && g[2] < g[0], "noon: vivid, contrast, the shade cool, a touch warm");
        SkyModel.grading(1.0, 0.0, 0.0, true, g);
        check(g[0] > 1.1F && g[2] < 0.85F, "sunset: warm");
        float warmR = g[0];
        SkyModel.grading(-30.0, 0.0, 0.0, true, g);
        check(g[2] > 1.3F * g[0] && g[3] < 1.0F && g[7] <= 0.25F, "night: cool, less saturated, a weak shade tint");
        SkyModel.grading(1.0, 1.0, 0.0, true, g);
        check(g[0] < warmR && g[0] > 0.9F && g[3] < 0.9F && g[8] < 1.0F, "rain pulls the sunset toward neutral");
        SkyModel.grading(1.0, 1.0, 1.0, true, g);
        check(g[3] < 0.8F, "thunder: less vibrance");
        SkyModel.grading(1.0, 0.0, 0.0, false, g);
        check(g[0] == 1.0F && g[1] == 1.0F && g[2] == 1.0F && g[7] == 0.0F && g[8] == 1.0F, "outside the overworld: neutral");

        if (args.length > 0) {
            Path dir = Path.of(args[0]);
            Files.createDirectories(dir);
            for (Scene s : SCENES) {
                SkyModel m = scene(s, SunModel.TILT_DEGREES);
                ByteBuffer b = ByteBuffer.allocate(SkyModel.PARAM_BYTES + 4 * SkyModel.GRADE_FLOATS).order(ByteOrder.LITTLE_ENDIAN);
                float[] identity = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
                check(m.fill(b, identity, 960, 540), "fill " + s.name);
                SkyModel.grading(m.sunElevation, s.rain, s.thunder, true, g);
                for (int i = 0; i < SkyModel.GRADE_FLOATS; i++) {
                    b.putFloat(SkyModel.PARAM_BYTES + i * 4, g[i]);
                }
                Files.write(dir.resolve(s.name + ".bin"), b.array());
            }
            System.out.println("wrote scene blocks to " + dir);
        }
        System.out.println("PASS sky model (" + checks + " checks, tilt " + SunModel.TILT_DEGREES + ")");
    }
}
