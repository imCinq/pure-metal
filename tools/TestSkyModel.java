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
 * blocks of four scenes (noon, sunset, night, rain; approximate vanilla plains colors) for tools/test_shaders_sky.m, which renders the look images:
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

    /** A scene: time (sun angle in degrees from noon, vanilla sunAngle), weather and approximate vanilla colors. */
    private record Scene(String name, double sunAngleDeg, double rain, double thunder, double[] sky, double[] fog, double[] sunrise) {
    }

    private static final Scene[] SCENES = {
        new Scene("noon", -20.0, 0.0, 0.0, new double[] {0.47, 0.65, 1.0}, new double[] {0.71, 0.82, 1.0}, new double[] {0, 0, 0, 0}),
        new Scene("sunset", 87.5, 0.0, 0.0, new double[] {0.26, 0.36, 0.56}, new double[] {0.76, 0.45, 0.30}, new double[] {0.85, 0.375, 0.2, 0.95}),
        new Scene("night", 180.0, 0.0, 0.0, new double[] {0.010, 0.012, 0.030}, new double[] {0.045, 0.051, 0.070}, new double[] {0, 0, 0, 0}),
        new Scene("rain", -20.0, 1.0, 0.0, new double[] {0.38, 0.42, 0.48}, new double[] {0.45, 0.50, 0.56}, new double[] {0, 0, 0, 0}),
    };

    private static SkyModel scene(final Scene s, final double tilt) {
        SkyModel m = new SkyModel();
        double a = Math.toRadians(s.sunAngleDeg);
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

    public static void main(final String[] args) throws IOException {
        check(SkyModel.PARAM_BYTES == 64 + 9 * 16 + 128 * 16, "PMSkyParams size");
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
        SkyModel sunset = scene(SCENES[1], SunModel.TILT_DEGREES);
        check(sunset.sunCoronaColor[2] < 0.6 * sunset.sunCoronaColor[0], "sunset corona is warm");
        SkyModel noon = scene(SCENES[0], SunModel.TILT_DEGREES);
        check(noon.sunCoronaColor[2] > 0.7 * noon.sunCoronaColor[0], "noon corona is near white");
        SkyModel rain = scene(SCENES[3], SunModel.TILT_DEGREES);
        check(rain.sunCorona < 0.25 * noon.sunCorona && rain.desaturation > 0.3, "rain dims the corona and desaturates");
        SkyModel night = scene(SCENES[2], SunModel.TILT_DEGREES);
        check(night.sunCorona == 0.0 && night.moonCorona > 0.0, "night: no sun corona, a moon corona");

        // Grading: gains keep the luminance; noon neutral, sunset warm, night cool, rain toward neutral, other dimensions neutral.
        float[] g = new float[8];
        for (double e = -40.0; e <= 90.0; e += 0.5) {
            SkyModel.grading(e, 0.0, true, g);
            double l = 0.2126 * g[0] + 0.7152 * g[1] + 0.0722 * g[2];
            check(Math.abs(l - 1.0) < 1e-5, "white balance keeps the luminance at " + e);
            for (float v : g) {
                check(Float.isFinite(v) && v >= 0.0F && v <= 4.0F, "grading finite and in the native range");
            }
        }
        SkyModel.grading(60.0, 0.0, true, g);
        check(Math.abs(g[0] - 1.0) < 1e-6 && Math.abs(g[2] - 1.0) < 1e-6 && g[3] > 1.0F && g[7] > 0.5F, "noon: neutral, a little saturation, the shade cool");
        SkyModel.grading(1.0, 0.0, true, g);
        check(g[0] > 1.03F && g[2] < 0.92F, "sunset: warm");
        float warmR = g[0];
        SkyModel.grading(-30.0, 0.0, true, g);
        check(g[2] > 1.08F && g[0] < 0.95F && g[3] < 1.0F && g[7] == 0.0F, "night: cool, less saturated, no shade tint");
        SkyModel.grading(1.0, 1.0, true, g);
        check(g[0] < warmR && g[0] > 1.0F, "rain pulls the sunset toward neutral");
        SkyModel.grading(1.0, 0.0, false, g);
        check(g[0] == 1.0F && g[1] == 1.0F && g[2] == 1.0F && g[7] == 0.0F, "outside the overworld: neutral");

        if (args.length > 0) {
            Path dir = Path.of(args[0]);
            Files.createDirectories(dir);
            for (Scene s : SCENES) {
                SkyModel m = scene(s, SunModel.TILT_DEGREES);
                ByteBuffer b = ByteBuffer.allocate(SkyModel.PARAM_BYTES + 32).order(ByteOrder.LITTLE_ENDIAN);
                float[] identity = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
                check(m.fill(b, identity, 960, 540), "fill " + s.name);
                SkyModel.grading(m.sunElevation, s.rain, true, g);
                for (int i = 0; i < 8; i++) {
                    b.putFloat(SkyModel.PARAM_BYTES + i * 4, g[i]);
                }
                Files.write(dir.resolve(s.name + ".bin"), b.array());
            }
            System.out.println("wrote scene blocks to " + dir);
        }
        System.out.println("PASS sky model (" + checks + " checks, tilt " + SunModel.TILT_DEGREES + ")");
    }
}
