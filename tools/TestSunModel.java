import io.github.imcinq.puremetal.visual.SunModel;
import io.github.imcinq.puremetal.visual.SunPass;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/**
 * Offline test of the sun direction model (phase 4) over a whole day and of the native parameter block layout. Pure Java, no Minecraft classes:
 * <pre>
 *   javac -d /path/to/scratch src/main/java/io/github/imcinq/puremetal/visual/SunModel.java src/main/java/io/github/imcinq/puremetal/visual/SunPass.java tools/TestSunModel.java
 *   java -cp /path/to/scratch TestSunModel
 * </pre>
 * (run it a second time with -Dpuremetal.sunTilt=0 for the untilted path).
 */
public final class TestSunModel {
    private static int checks;

    private static void check(final boolean ok, final String message) {
        checks++;
        if (!ok) {
            throw new AssertionError(message);
        }
    }

    private static boolean near(final double a, final double b, final double eps) {
        return Math.abs(a - b) <= eps;
    }

    public static void main(final String[] args) {
        final double tilt = SunModel.TILT_DEGREES;
        final SunModel m = new SunModel();
        double maxElevation = -90.0;
        double minElevation = 90.0;
        int moonSteps = 0;
        int sunSteps = 0;
        int inactive = 0;
        double previousFade = -1.0;
        // A full day in 2400 steps (vanilla: the sun angle runs one full turn, the moon is opposite).
        for (int i = 0; i < 2400; i++) {
            double sunAngle = i / 2400.0 * Math.PI * 2.0;
            double moonAngle = sunAngle + Math.PI;
            m.compute(sunAngle, moonAngle, 0, 0.0, 0.0);
            double len = Math.sqrt(m.dir[0] * m.dir[0] + m.dir[1] * m.dir[1] + m.dir[2] * m.dir[2]);
            check(near(len, 1.0, 1.0e-9), "direction is not a unit vector at step " + i);
            check(m.dir[1] >= Math.sin(Math.toRadians(SunModel.MIN_TRACE_ELEVATION)) - 1.0e-9, "trace elevation below the clamp at step " + i);
            check(m.dayness >= 0.0 && m.dayness <= 1.0, "dayness out of range");
            check(m.color[0] >= 0.0 && m.color[1] >= 0.0 && m.color[2] >= 0.0, "negative color");
            if (m.moon) {
                moonSteps++;
                check(m.shadowFloor == SunModel.MOON_SHADOW_FLOOR, "moon shadow floor");
                check(m.color[2] >= m.color[0], "moon light is not cool at step " + i);
                check(m.dayness == 0.0, "moon dayness");
            } else {
                sunSteps++;
                check(m.shadowFloor == 0.0, "sun shadow floor");
                if (m.active) {
                    check(m.color[0] >= m.color[2], "sun light is not warm at step " + i);
                }
            }
            if (!m.active) {
                inactive++;
            }
            maxElevation = Math.max(maxElevation, m.elevation);
            minElevation = Math.min(minElevation, m.elevation);
        }
        check(moonSteps > 600 && sunSteps > 600, "the day is not shared by the sun and the moon (" + sunSteps + " sun, " + moonSteps + " moon)");
        // No pops: the light (color, shadow floor, dayness) changes smoothly over the day, also at the dusk and dawn switch between sun and moon, and a
        // direction flip only happens while both lights are 0.
        for (double rainLevel = 0.0; rainLevel <= 1.0; rainLevel += 0.5) {
            SunModel prev = new SunModel();
            SunModel cur = new SunModel();
            prev.compute(0.0, Math.PI, 2, rainLevel, rainLevel);
            int flips = 0;
            for (int i = 1; i <= 24000; i++) {
                double a = i / 24000.0 * Math.PI * 2.0;
                cur.compute(a, a + Math.PI, 2, rainLevel, rainLevel);
                double step = Math.max(Math.max(Math.abs(cur.color[0] - prev.color[0]), Math.abs(cur.color[1] - prev.color[1])), Math.abs(cur.color[2] - prev.color[2]));
                check(step < 0.01, "light pops by " + step + " at step " + i + " rain " + rainLevel);
                check(Math.abs(cur.dayness - prev.dayness) < 0.01, "dayness pops at step " + i);
                if (cur.moon != prev.moon) {
                    flips++;
                    check(Math.max(prev.color[0], Math.max(prev.color[1], prev.color[2])) < 0.002 && Math.max(cur.color[0], Math.max(cur.color[1], cur.color[2])) < 0.002,
                        "the sun/moon switch happens while a light is on at step " + i + " rain " + rainLevel);
                }
                prev.moon = cur.moon;
                System.arraycopy(cur.color, 0, prev.color, 0, 3);
                prev.dayness = cur.dayness;
            }
            check(flips == 2, "expected two switches a day, got " + flips);
        }
        // Noon: the sun stands at 90 - tilt degrees (the path is tilted about the east-west axis).
        m.compute(0.0, Math.PI, 0, 0.0, 0.0);
        check(!m.moon, "noon is the moon");
        check(near(m.elevation, 90.0 - tilt, 1.0e-6), "noon elevation " + m.elevation + " expected " + (90.0 - tilt));
        check(m.dir[2] >= -1.0e-9, "the noon sun is in the north (must stand south, +z)");
        check(near(m.dayness, 1.0, 1.0e-9), "noon dayness");
        check(m.color[0] > m.color[2], "noon color");
        // Sunrise (angle -90 degrees = east, +x): elevation 0, the fade is still low, the trace direction is clamped to 2 degrees. Sunset is west.
        m.compute(-Math.PI / 2.0, Math.PI / 2.0, 0, 0.0, 0.0);
        check(m.dir[0] > 0.9, "sunrise is not in the east");
        check(near(m.elevation, 0.0, 1.0e-6), "sunrise elevation " + m.elevation);
        check(near(Math.toDegrees(Math.asin(m.dir[1])), SunModel.MIN_TRACE_ELEVATION, 1.0e-6), "sunrise trace direction is not clamped to 2 degrees");
        double sunriseDay = m.dayness;
        check(sunriseDay > 0.2 && sunriseDay < 0.5, "sunrise fade at elevation 0 is " + sunriseDay);
        m.compute(Math.PI / 2.0, -Math.PI / 2.0, 0, 0.0, 0.0);
        check(m.dir[0] < -0.9, "sunset is not in the west");
        // The fade: monotonic in elevation, 0 at -3 and below, 1 at +5 and above.
        previousFade = -1.0;
        for (double e = -10.0; e <= 20.0; e += 0.25) {
            double f = SunModel.fade(e);
            check(f >= previousFade - 1.0e-12, "fade is not monotonic at " + e);
            previousFade = f;
            if (e <= -3.0) {
                check(f == 0.0, "fade above zero at " + e);
            }
            if (e >= 5.0) {
                check(f == 1.0, "fade below one at " + e);
            }
        }
        // Night: the moon at midnight is the light, cool, with its floor; a new moon is dimmer than a full moon.
        m.compute(Math.PI, 0.0, 0, 0.0, 0.0);
        check(m.moon && m.active, "full moon at midnight is not the light");
        double full = m.color[2];
        m.compute(Math.PI, 0.0, 4, 0.0, 0.0);
        check(m.moon && m.color[2] < full, "the new moon is not dimmer");
        check(near(SunModel.moonPhaseBrightness(0), 1.0, 1.0e-12) && near(SunModel.moonPhaseBrightness(4), 0.25, 1.0e-12), "moon phase brightness ends");
        // Weather: rain and thunder dim the sun, never below zero, monotonic.
        m.compute(0.0, Math.PI, 0, 0.0, 0.0);
        double clear = m.color[0];
        m.compute(0.0, Math.PI, 0, 1.0, 0.0);
        double rain = m.color[0];
        m.compute(0.0, Math.PI, 0, 1.0, 1.0);
        double storm = m.color[0];
        check(clear > rain && rain > storm && storm > 0.0, "weather dimming order " + clear + " " + rain + " " + storm);
        check(near(SunModel.weather(0.0, 0.0), 1.0, 1.0e-12) && SunModel.weather(7.0, 7.0) > 0.0 && SunModel.weather(-2.0, -2.0) == 1.0, "weather clamps");
        // Direction geometry: the untilted path lies in the x-y plane, the tilted one gains z = cos(a) sin(t) and keeps unit length.
        double[] d = new double[3];
        for (int i = 0; i < 360; i += 5) {
            double a = Math.toRadians(i);
            SunModel.direction(a, 0.0, d);
            check(near(d[2], 0.0, 1.0e-12) && near(Math.hypot(d[0], d[1]), 1.0, 1.0e-12), "untilted path leaves the x-y plane");
            SunModel.direction(a, tilt, d);
            check(near(Math.sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]), 1.0, 1.0e-12), "tilted direction is not a unit vector");
            check(near(d[2], Math.cos(a) * Math.sin(Math.toRadians(tilt)), 1.0e-12), "tilted z");
        }
        // Parameter block layout (offsets are shared with PMSunParams in puremetal.m).
        check(SunPass.PARAM_BYTES == 320, "PARAM_BYTES " + SunPass.PARAM_BYTES);
        SunPass p = new SunPass();
        for (int i = 0; i < 16; i++) {
            p.viewProjection[i] = 1.0F + i;
            p.inverseViewProjection[i] = 101.0F + i;
        }
        p.lightDir[0] = 0.25F; p.lightDir[1] = 0.5F; p.lightDir[2] = 0.75F; p.dayness = 0.9F;
        p.lightColor[0] = 1.5F; p.lightColor[1] = 1.4F; p.lightColor[2] = 1.3F; p.shadowFloor = 0.75F;
        p.ambientColor[0] = 0.01F; p.skyFactor = 0.8F;
        p.skyLightColor[2] = 0.7F; p.blockFactor = 0.6F;
        p.blockLightTint[1] = 0.5F; p.brightness = 0.4F;
        p.nightVisionColor[0] = 0.3F; p.nightVisionFactor = 0.2F;
        p.darknessScale = 0.11F; p.bossDarkening = 0.12F; p.pixelsPerUnit = 777.0F;
        p.fog[0] = 1.0F; p.fog[1] = 2.0F; p.fog[2] = 3.0F; p.fog[3] = 4.0F;
        p.fogAlpha = 0.95F; p.flags = SunPass.FLAG_TRACE | SunPass.FLAG_RELIGHT; p.debugMode = SunPass.DEBUG_NORMALS;
        p.heightMinX = -256; p.heightMinZ = 300; p.heightValid = true;
        p.fogColor[0] = 0.6F; p.fogColor[1] = 0.7F; p.fogColor[2] = 0.8F;
        p.width = 2559; p.height = 1439;
        ByteBuffer b = ByteBuffer.allocate(SunPass.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        check(p.fill(b), "fill refused valid input");
        check(b.getFloat(0) == 1.0F && b.getFloat(60) == 16.0F && b.getFloat(64) == 101.0F && b.getFloat(124) == 116.0F, "matrices");
        check(b.getFloat(128) == 0.25F && b.getFloat(136) == 0.75F && b.getFloat(140) == 0.9F, "light");
        check(b.getFloat(144) == 1.5F && b.getFloat(156) == 0.75F, "light color and floor");
        check(b.getFloat(160) == 0.01F && b.getFloat(172) == 0.8F, "lm0");
        check(b.getFloat(184) == 0.7F && b.getFloat(188) == 0.6F, "lm1");
        check(b.getFloat(196) == 0.5F && b.getFloat(204) == 0.4F, "lm2");
        check(b.getFloat(208) == 0.3F && b.getFloat(220) == 0.2F, "lm3");
        check(b.getFloat(224) == 0.11F && b.getFloat(228) == 0.12F && b.getFloat(232) == SunPass.PENUMBRA_TAN && b.getFloat(236) == 777.0F, "lm4");
        check(b.getFloat(240) == 1.0F && b.getFloat(252) == 4.0F, "fog");
        check(b.getFloat(256) == 5.0F && b.getFloat(260) == 0.95F && b.getFloat(264) == SunPass.CONTACT_STRENGTH && b.getFloat(268) == 2.0F, "cfg");
        check(b.getInt(272) == -256 && b.getInt(276) == 1 && b.getInt(280) == 300, "height window");
        check(b.getFloat(304) == 0.6F && b.getFloat(308) == 0.7F && b.getFloat(312) == 0.8F, "fog color");
        check(b.getInt(288) == 2559 && b.getInt(292) == 1439 && b.getInt(296) == 1280 && b.getInt(300) == 720, "dims");
        // Garbage in: nothing is written, non-finite lighting scalars are zeroed.
        SunPass bad = new SunPass();
        bad.width = 0; bad.height = 10;
        check(!bad.fill(ByteBuffer.allocate(SunPass.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN)), "zero width accepted");
        bad.width = 10;
        bad.viewProjection[3] = Float.NaN;
        check(!bad.fill(ByteBuffer.allocate(SunPass.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN)), "NaN matrix accepted");
        bad.viewProjection[3] = 0.0F;
        bad.skyFactor = Float.POSITIVE_INFINITY;
        ByteBuffer c = ByteBuffer.allocate(SunPass.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        check(bad.fill(c) && c.getFloat(172) == 0.0F, "non-finite scalar not zeroed");
        System.out.printf("PASS sun model (tilt %.0f): %d checks; day of 2400 steps: %d sun, %d moon, %d without usable light; true elevation range %.1f..%.1f degrees%n",
            tilt, checks, sunSteps, moonSteps, inactive, minElevation, maxElevation);
    }
}
