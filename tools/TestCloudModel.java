import io.github.imcinq.puremetal.visual.CloudModel;
import io.github.imcinq.puremetal.visual.SkyModel;
import io.github.imcinq.puremetal.visual.SunModel;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * Offline test of the Shaders phase 7 cloud model (pure Java, no Minecraft classes): the parameter block layout, the trace size floor, the sun's color on the
 * clouds (white high up, red low, 0 behind the planet, continuous), the light over a whole day (continuous, the switch to the moon only while both are dark, the
 * night far darker than the day, the moon by phase), rain (more and darker clouds), the wind (real time, not frames), every history reset event and the cloud
 * shadow map (world locked texels, the fade below 10 degrees). With a directory argument it also writes the sky, grading and cloud blocks of the look scenes for
 * tools/test_shaders_clouds.m:
 * <pre>
 *   javac -d /path/to/scratch src/main/java/io/github/imcinq/puremetal/visual/SunModel.java src/main/java/io/github/imcinq/puremetal/visual/SunPass.java \
 *     src/main/java/io/github/imcinq/puremetal/visual/SkyModel.java src/main/java/io/github/imcinq/puremetal/visual/CloudModel.java tools/TestCloudModel.java
 *   java -cp /path/to/scratch TestCloudModel /path/to/scratch/clouds
 * </pre>
 */
public final class TestCloudModel {
    private static int checks;

    private static void check(final boolean ok, final String message) {
        checks++;
        if (!ok) {
            throw new AssertionError(message);
        }
    }

    /** A look scene: vanilla sun angle (radians, 0 noon), weather, moon phase, and the plains colors of the 26.3 day timeline (as TestSkyModel). */
    private record Scene(String name, double sunAngle, double rain, double thunder, int moonPhase, double[] sky, double[] fog, double[] sunrise) {
    }

    private static final Scene[] SCENES = {
        new Scene("noon", 0.00000, 0.0, 0.0, 0, new double[] {0.4706, 0.6549, 1.0000}, new double[] {0.7114, 0.8188, 1.0000}, new double[] {1.0000, 0.8980, 0.2000, 0.0000}),
        new Scene("golden", 1.32834, 0.0, 0.0, 0, new double[] {0.4615, 0.6422, 0.9806}, new double[] {0.7741, 0.7553, 0.7366}, new double[] {0.9399, 0.6494, 0.2000, 0.3486}),
        new Scene("sunset", 1.49018, 0.0, 0.0, 0, new double[] {0.3072, 0.4275, 0.6528}, new double[] {0.8037, 0.4712, 0.2910}, new double[] {0.8804, 0.4529, 0.2000, 0.8997}),
        new Scene("night", 3.14159, 0.0, 0.0, 0, new double[] {0.0000, 0.0000, 0.0000}, new double[] {0.0378, 0.0425, 0.0736}, new double[] {0.7000, 0.2000, 0.2000, 0.0000}),
        new Scene("rain", 0.00000, 1.0, 0.0, 0, new double[] {0.4046, 0.4506, 0.5369}, new double[] {0.3557, 0.4094, 0.6000}, new double[] {1.0000, 0.8980, 0.2000, 0.0000}),
        new Scene("newmoon", 3.14159, 0.0, 0.0, 4, new double[] {0.0000, 0.0000, 0.0000}, new double[] {0.0378, 0.0425, 0.0736}, new double[] {0.7000, 0.2000, 0.2000, 0.0000}),
        // /time set 10000 (4000 ticks after noon), clear and in rain: the cloud shadow scenes.
        new Scene("day10000", 1.04720, 0.0, 0.0, 0, new double[] {0.4706, 0.6549, 1.0000}, new double[] {0.7114, 0.8188, 1.0000}, new double[] {1.0000, 0.8980, 0.2000, 0.0000}),
        new Scene("rain10000", 1.04720, 1.0, 0.0, 0, new double[] {0.4046, 0.4506, 0.5369}, new double[] {0.3557, 0.4094, 0.6000}, new double[] {1.0000, 0.8980, 0.2000, 0.0000}),
    };

    private static SkyModel sky(final Scene s) {
        SkyModel m = new SkyModel();
        SunModel.direction(s.sunAngle, SunModel.TILT_DEGREES, m.sunDir);
        SunModel.direction(s.sunAngle + Math.PI, SunModel.TILT_DEGREES, m.moonDir);
        m.moonPhase = s.moonPhase;
        m.rain = s.rain;
        m.thunder = s.thunder;
        System.arraycopy(s.sky, 0, m.skyColor, 0, 3);
        System.arraycopy(s.fog, 0, m.fogColor, 0, 3);
        System.arraycopy(s.sunrise, 0, m.sunriseColor, 0, 4);
        m.skyEnd = 192.0;
        m.compute();
        return m;
    }

    /** The cloud model for a sun angle (the same construction as ShaderPasses.prepareClouds). */
    private static void setup(final CloudModel c, final double sunAngle, final int moonPhase, final double rain, final double thunder, final boolean high) {
        SunModel.direction(sunAngle, SunModel.TILT_DEGREES, c.sunDir);
        SunModel.direction(sunAngle + Math.PI, SunModel.TILT_DEGREES, c.moonDir);
        c.moonPhase = moonPhase;
        c.rain = rain;
        c.thunder = thunder;
        c.high = high;
        c.cloudHeight = 192.33;
        c.fogEnd = 192.0;
        c.fullWidth = 960;
        c.fullHeight = 540;
        SunModel sun = new SunModel();
        sun.compute(sunAngle, sunAngle + Math.PI, moonPhase, rain, thunder);
        c.shadows = sun.active;
        System.arraycopy(sun.dir, 0, c.shadowDir, 0, 3);
        c.shadowElevation = sun.elevation;
        float[] id = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
        System.arraycopy(id, 0, c.viewProjection, 0, 16);
        System.arraycopy(id, 0, c.inverseViewProjection, 0, 16);
    }

    private static double max3(final double[] v) {
        return Math.max(v[0], Math.max(v[1], v[2]));
    }

    public static void main(final String[] args) throws IOException {
        check(CloudModel.PARAM_BYTES == 432, "PMCloudParams size");
        // Trace size: quarter (Medium) or half (High) resolution, floor 480 x 270, never above the full size.
        check(CloudModel.traceSize(2940, false, CloudModel.FLOOR_W) == 735 && CloudModel.traceSize(2940, true, CloudModel.FLOOR_W) == 1470, "trace width");
        check(CloudModel.traceSize(1000, false, CloudModel.FLOOR_W) == 480 && CloudModel.traceSize(1000, false, CloudModel.FLOOR_H) == 270, "trace floor");
        check(CloudModel.traceSize(300, false, CloudModel.FLOOR_W) == 300, "trace never above the full size");
        check(CloudModel.PERIOD % CloudModel.SHAPE_BLOCKS == 0 && CloudModel.PERIOD % CloudModel.DETAIL_BLOCKS == 0 && CloudModel.PERIOD % CloudModel.WEATHER_BLOCKS == 0,
            "every noise period divides the wrap period");

        // Sun color on the clouds: near white at the zenith, redder and darker toward the horizon, 0 behind the planet (seen from the cloud altitude), continuous.
        CloudModel cm = new CloudModel();
        double[] c = new double[3];
        cm.sunColor(90.0, c);
        check(Math.abs(c[0] - 1) < 1e-9 && Math.abs(c[2] - 1) < 1e-9, "zenith sun color is white");
        cm.sunColor(30.0, c);
        check(c[0] > 0.9 && c[2] > 0.6 && c[2] < c[0], "30 degrees: bright, slightly warm");
        cm.sunColor(2.0, c);
        check(c[0] > 0.2 && c[2] < 0.25 * c[0], "2 degrees: red");
        cm.sunColor(-3.0, c);
        check(max3(c) == 0.0, "behind the planet: dark");
        double prev = -1;
        double worst = 0;
        for (double e = -4.0; e <= 90.0; e += 0.05) {
            cm.sunColor(e, c);
            for (double v : c) {
                check(Double.isFinite(v) && v >= 0 && v <= 1.0 + 1e-9, "sun color finite at " + e);
            }
            if (prev >= 0) {
                worst = Math.max(worst, Math.abs(c[0] - prev));
            }
            prev = c[0];
        }
        check(worst < 0.02, "sun color continuous over elevation (step " + worst + ")");

        // A whole day in 0.05 degree steps of the sun angle: light finite and continuous, the direction switches to the moon only while both are dark.
        CloudModel day = new CloudModel();
        double lastLuma = -1;
        boolean lastMoon = false;
        double maxStep = 0;
        double noonLuma = 0;
        double nightLuma = 1e9;
        for (double a = 0; a < Math.PI * 2; a += Math.toRadians(0.05)) {
            setup(day, a, 0, 0, 0, false);
            day.seconds += 0.016;
            day.compute();
            double l = 0.2126 * day.lightColor[0] + 0.7152 * day.lightColor[1] + 0.0722 * day.lightColor[2];
            check(Double.isFinite(l) && l >= 0, "light finite");
            if (lastLuma >= 0) {
                maxStep = Math.max(maxStep, Math.abs(l - lastLuma));
            }
            if (lastLuma >= 0 && day.moonLight != lastMoon) {
                check(l < 1e-3 && lastLuma < 1e-3, "the light body switches while dark (" + lastLuma + " -> " + l + ")");
            }
            if (Math.abs(a) < 1e-9) {
                noonLuma = l;
            }
            if (Math.abs(a - Math.PI) < Math.toRadians(0.03)) {
                nightLuma = l;
            }
            lastLuma = l;
            lastMoon = day.moonLight;
            day.commit();
        }
        check(maxStep < 0.02, "cloud light continuous over the day (0.05 degree steps) (step " + maxStep + ")");
        check(noonLuma > 0.75 && nightLuma > 0.01 && nightLuma < 0.1 * noonLuma, "night far darker than noon, but moonlit (" + nightLuma + " vs " + noonLuma + ")");
        // Sunsets linger: just below the horizon the clouds still have sunlight (the ground's sun is gone at -3).
        CloudModel dusk = new CloudModel();
        double duskAngle = Math.PI / 2 + Math.toRadians(0.5); // the sun about half a degree below the horizon (tilted path)
        setup(dusk, duskAngle, 0, 0, 0, false);
        dusk.compute();
        check(!dusk.moonLight && max3(dusk.lightColor) > 0.02 && dusk.lightColor[0] > 2 * dusk.lightColor[2],
            "the clouds keep a red sunlight just below the horizon (" + dusk.lightColor[0] + ", " + dusk.lightColor[2] + ")");
        // Moon phase: the new moon lights the clouds less than the full one.
        CloudModel full = new CloudModel();
        CloudModel newm = new CloudModel();
        setup(full, Math.PI, 0, 0, 0, false);
        setup(newm, Math.PI, 4, 0, 0, false);
        full.compute();
        newm.compute();
        check(full.moonLight && newm.moonLight && max3(newm.lightColor) < 0.5 * max3(full.lightColor), "moon phase");

        // Rain: more coverage, denser, darker light and ambient; thunder more.
        CloudModel clear = new CloudModel();
        CloudModel rain = new CloudModel();
        CloudModel storm = new CloudModel();
        setup(clear, 0, 0, 0, 0, false);
        setup(rain, 0, 0, 1, 0, false);
        setup(storm, 0, 0, 1, 1, false);
        clear.compute();
        rain.compute();
        storm.compute();
        check(rain.coverage > clear.coverage + 0.3 && storm.coverage > rain.coverage, "rain: more clouds");
        check(rain.sigma > clear.sigma, "rain: denser");
        check(max3(rain.lightColor) < 0.3 * max3(clear.lightColor) && rain.ambientScale < clear.ambientScale && storm.ambientScale < rain.ambientScale, "rain: darker");

        // Wind: a real-time clock, so two frame rates over the same seconds give the same offset; continuous; wrapped.
        CloudModel w30 = new CloudModel();
        CloudModel w144 = new CloudModel();
        setup(w30, 0, 0, 0, 0, false);
        setup(w144, 0, 0, 0, 0, false);
        for (int i = 0; i <= 300; i++) {
            w30.seconds = i / 30.0;
            w30.compute();
            w30.commit();
        }
        for (int i = 0; i <= 1440; i++) {
            w144.seconds = i / 144.0;
            w144.compute();
            w144.commit();
        }
        check(Math.abs(w30.windX - w144.windX) < 1e-6 && Math.abs(w30.windZ - w144.windZ) < 1e-6 && w30.windX > 20.0, "wind follows the clock, not the frames");

        // History resets.
        CloudModel h = new CloudModel();
        setup(h, 0.3, 0, 0, 0, false);
        h.seconds = 1.0;
        h.compute();
        check(h.reset, "first frame resets");
        h.commit();
        h.seconds += 0.016;
        h.camX += 0.2;
        h.compute();
        check(!h.reset, "a normal frame keeps the history");
        h.commit();
        String[] events = {"camera cut", "time jump", "weather jump", "preset change", "resize", "cloud height", "clock gap", "quality change", "morning to evening"};
        for (String e : events) {
            CloudModel k = new CloudModel();
            setup(k, 0.3, 0, 0, 0, false);
            k.seconds = 1.0;
            k.compute();
            k.commit();
            k.seconds = 1.016;
            switch (e) {
                case "camera cut" -> k.camX += 40.0;
                case "time jump" -> SunModel.direction(0.3 + Math.toRadians(3.0), SunModel.TILT_DEGREES, k.sunDir);
                case "weather jump" -> k.rain = 0.5;
                case "preset change" -> k.generation++;
                case "resize" -> k.fullWidth = 1280;
                case "cloud height" -> k.cloudHeight = 250.0;
                case "clock gap" -> k.seconds = 3.0;
                case "quality change" -> k.high = true;
                case "morning to evening" -> SunModel.direction(-0.3, SunModel.TILT_DEGREES, k.sunDir); // the same elevation, the other side of the sky
                default -> throw new AssertionError(e);
            }
            k.compute();
            check(k.reset, "history reset on " + e);
        }

        // Cloud shadow map: texels world locked (the origin is a multiple of the texel, moving the camera by less than a texel keeps it or moves it by whole texels),
        // strength 0.8 at a high sun, faded out at 4 degrees.
        CloudModel s = new CloudModel();
        setup(s, 0.4, 0, 0, 0, false);
        s.camX = 1234.37;
        s.camZ = -987.61;
        s.compute();
        double texel = CloudModel.SHADOW_EXTENT / CloudModel.SHADOW_SIZE;
        check(Math.abs(s.shadowOriginX / texel - Math.rint(s.shadowOriginX / texel)) < 1e-9 && Math.abs(s.shadowOriginZ / texel - Math.rint(s.shadowOriginZ / texel)) < 1e-9,
            "shadow origin on the texel grid");
        double ox = s.shadowOriginX;
        for (int i = 0; i < 40; i++) {
            s.camX += 0.137;
            s.compute();
            double d = (s.shadowOriginX - ox) / texel;
            check(Math.abs(d - Math.rint(d)) < 1e-9, "shadow origin moves by whole texels");
        }
        check(Math.abs(s.shadowStrength - CloudModel.SHADOW_STRENGTH) < 1e-9, "full strength at a high sun");
        CloudModel low = new CloudModel();
        setup(low, Math.PI / 2 - Math.toRadians(3.0), 0, 0, 0, false);
        low.compute();
        check(low.shadowElevation < 4.0 && low.shadowStrength == 0.0, "no cloud shadow below 4 degrees (elevation " + low.shadowElevation + ")");

        // Fill: finite, the documented layout.
        ByteBuffer b = ByteBuffer.allocate(CloudModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        check(clear.fill(b), "fill");
        check(b.getFloat(192 + 16 + 12) == (float)CloudModel.MAX_DISTANCE, "slab row");
        check(b.getFloat(192 + 16 + 4) == (float)CloudModel.THICKNESS && b.getFloat(192 + 16 + 8) == (float)CloudModel.PLANET_RADIUS, "slab row layout");

        if (args.length > 0) {
            Path dir = Path.of(args[0]);
            Files.createDirectories(dir);
            for (Scene sc : SCENES) {
                SkyModel m = sky(sc);
                ByteBuffer out = ByteBuffer.allocate(SkyModel.PARAM_BYTES + 4 * SkyModel.GRADE_FLOATS + CloudModel.PARAM_BYTES * 2).order(ByteOrder.LITTLE_ENDIAN);
                float[] identity = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
                check(m.fill(out, identity, 960, 540), "sky fill " + sc.name);
                float[] g = new float[SkyModel.GRADE_FLOATS];
                SkyModel.grading(m.sunElevation, sc.rain, sc.thunder, true, g);
                for (int i = 0; i < SkyModel.GRADE_FLOATS; i++) {
                    out.putFloat(SkyModel.PARAM_BYTES + i * 4, g[i]);
                }
                for (int q = 0; q < 2; q++) {
                    CloudModel cl = new CloudModel();
                    setup(cl, sc.sunAngle, sc.moonPhase, sc.rain, sc.thunder, q == 1);
                    cl.camX = 1000.5;
                    cl.camY = 72.0;
                    cl.camZ = -300.25;
                    cl.compute();
                    ByteBuffer cb = ByteBuffer.allocate(CloudModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
                    check(cl.fill(cb), "cloud fill " + sc.name);
                    out.put(SkyModel.PARAM_BYTES + 4 * SkyModel.GRADE_FLOATS + q * CloudModel.PARAM_BYTES, cb.array());
                }
                Files.write(dir.resolve(sc.name + ".bin"), out.array());
            }
            System.out.println("wrote scene blocks to " + dir);
        }
        System.out.println("PASS cloud model (" + checks + " checks)");
    }
}
