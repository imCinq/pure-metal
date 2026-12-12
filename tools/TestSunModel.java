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
        // Parameter block layout (offsets are shared with PMSunParams in puremetal.m): 2 matrices, 12 vec4, lut, masks.
        check(SunPass.PARAM_BYTES == 128 + 16 * 12 + 1024 + 1024, "PARAM_BYTES " + SunPass.PARAM_BYTES);
        SunPass p = new SunPass();
        for (int i = 0; i < 16; i++) {
            p.viewProjection[i] = 1.0F + i;
            p.inverseViewProjection[i] = 101.0F + i;
        }
        p.lightDir[0] = 0.25F; p.lightDir[1] = 0.5F; p.lightDir[2] = 0.75F; p.dayness = 0.9F;
        p.lightColor[0] = 1.5F; p.lightColor[1] = 1.4F; p.lightColor[2] = 1.3F; p.shadowFloor = 0.75F;
        p.ambient[0] = 0.2F; p.ambient[1] = 0.3F; p.ambient[2] = 0.4F; p.bounce = 0.05F;
        p.ambientColor[0] = 0.06F; p.ambientColor[1] = 0.06F; p.ambientColor[2] = 0.08F;
        p.skyLightColor[0] = 0.78F; p.skyLightColor[1] = 0.88F; p.skyLightColor[2] = 1.0F;
        p.blockLightTint[0] = 1.0F; p.blockLightTint[1] = 0.72F; p.blockLightTint[2] = 0.42F; p.brightness = 0.5F;
        p.pixelsPerUnit = 800.0F; p.divisor = 4; p.taps = 12; p.passes = 1;
        p.fog[0] = 1.0F; p.fog[1] = 2.0F; p.fog[2] = 3.0F; p.fog[3] = 4.0F;
        p.fogAlpha = 0.95F; p.flags = SunPass.FLAG_TRACE | SunPass.FLAG_RELIGHT; p.debugMode = SunPass.DEBUG_NORMALS;
        p.heightMinX = -256; p.heightMinZ = 300; p.heightValid = true; p.heightTop = 200;
        p.fogColor[0] = 0.6F; p.fogColor[1] = 0.7F; p.fogColor[2] = 0.8F;
        p.width = 2559; p.height = 1439;
        p.masks[0] = 0x12345678; p.masks[255] = 0x0FEDCBA9;
        ByteBuffer b = ByteBuffer.allocate(SunPass.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        check(p.fill(b), "fill refused valid input");
        check(b.getFloat(0) == 1.0F && b.getFloat(60) == 16.0F && b.getFloat(64) == 101.0F && b.getFloat(124) == 116.0F, "matrices");
        check(b.getFloat(128) == 0.25F && b.getFloat(136) == 0.75F && b.getFloat(140) == 0.9F, "light");
        check(b.getFloat(144) == 1.5F && b.getFloat(156) == 0.75F, "light color and floor");
        check(b.getFloat(160) == 0.2F && b.getFloat(168) == 0.4F && b.getFloat(172) == 0.05F, "ambient and bounce");
        check(b.getFloat(176) == SunPass.SIDE_RATIO && b.getFloat(180) == SunPass.DOWN_RATIO && b.getFloat(184) == SunPass.LEAF_FLOOR && b.getFloat(188) == SunPass.CONTACT_STRENGTH, "shape");
        check(b.getFloat(192) == SunPass.PENUMBRA_TAN && b.getFloat(196) == 200.0F && b.getFloat(200) == 6.0F && b.getFloat(204) == 12.0F, "penumbra (quarter resolution)");
        check(b.getFloat(208) == 1.0F && b.getFloat(220) == 4.0F, "fog");
        check(b.getFloat(224) == 5.0F && b.getFloat(228) == 0.95F && b.getFloat(232) == 1.0F && b.getFloat(236) == 2.0F, "cfg");
        check(b.getInt(240) == -256 && b.getInt(244) == 1 && b.getInt(248) == 300 && b.getInt(252) == 200, "height window and top");
        check(b.getInt(256) == 2559 && b.getInt(260) == 1439 && b.getInt(264) == 640 && b.getInt(268) == 360, "dims (quarter resolution)");
        check(b.getFloat(272) == 0.6F && b.getFloat(276) == 0.7F && b.getFloat(280) == 0.8F && b.getFloat(284) == SunPass.CANOPY_LIFT, "fog color and canopy lift");
        check(b.getFloat(288) == 4.0F, "resolution divisor");
        check(b.getFloat(300) == 0.0F, "AO off by default (res.w)");
        p.aoMode = SunPass.AO_MEDIUM;
        check(p.fill(b) && b.getFloat(300) == 1.0F, "AO Medium in res.w");
        p.aoMode = SunPass.AO_HIGH;
        check(p.fill(b) && b.getFloat(300) == 2.0F, "AO High in res.w");
        p.aoMode = 7;
        check(p.fill(b) && b.getFloat(300) == 0.0F, "unknown AO mode is not sent as off");
        p.aoMode = SunPass.AO_OFF;
        check(p.fill(b) && b.getFloat(300) == 0.0F, "AO off in res.w");
        p.rain = 0.75F;
        p.rainSeconds = 12.5F;
        check(p.fill(b) && b.getFloat(312) == 0.75F && b.getFloat(316) == 12.5F, "rain strength and time in jit.zw");
        check(b.getInt(1344) == 0x12345678 && b.getInt(1344 + 255 * 4) == 0x0FEDCBA9, "masks");
        // The light table: no block light means no block dominance, full block light at sky 0 means all block, the old luma grows with the light.
        int[] lut = p.lut();
        check((lut[15 * 16] & 255) == 0 || (lut[15 * 16] & 255) < 10, "sky only light has block share " + (lut[15 * 16] & 255));
        check((lut[15] & 255) > 200, "block only light has block share " + (lut[15] & 255));
        check(((lut[15 * 16 + 15] >> 8) & 255) > ((lut[8 * 16] >> 8) & 255) && ((lut[8 * 16] >> 8) & 255) > ((lut[0] >> 8) & 255), "old light luma is not monotonic");
        check(b.getInt(320 + 4 * 15) == lut[15], "lut in the block");
        // Lightmap effects enter the old luma in vanilla's order: night vision lifts a dark pixel, the darkness effect and the boss tint lower a lit one.
        int[] base = p.lut().clone();
        p.nightVisionColor[0] = 0.3F; p.nightVisionColor[1] = 0.3F; p.nightVisionColor[2] = 0.4F; p.nightVisionFactor = 1.0F;
        check(((p.lut()[0] >> 8) & 255) > ((base[0] >> 8) & 255), "night vision does not lift the old luma of a dark pixel");
        p.nightVisionFactor = 0.0F; p.darknessScale = 0.3F;
        check(((p.lut()[15 * 16] >> 8) & 255) < ((base[15 * 16] >> 8) & 255), "the darkness effect does not lower the old luma");
        p.darknessScale = 0.0F; p.bossDarkening = 0.5F;
        check(((p.lut()[15 * 16] >> 8) & 255) < ((base[15 * 16] >> 8) & 255), "the boss darkening does not lower the old luma");
        p.bossDarkening = 0.0F;
        check(java.util.Arrays.equals(p.lut(), base), "the table does not return to the base when the effects end");
        // Exposure: a lit ground pixel (ambient + sun x sin(elevation), luma) is weighed together with a sun facing wall (35 / 65), so the gain is capped at 1.25: the ground is dimmer than vanilla at a low sun (the pack look) and walls do not clip.
        SunModel ex = new SunModel();
        for (double deg = 8.0; deg <= 60.0; deg += 4.0) {
            double a = Math.toRadians(90.0 - deg / Math.cos(Math.toRadians(30.0)) * 0.0);
            // choose the sun angle so the elevation is about deg: elevation = asin(cos(angle) * cos(tilt))
            double angle = Math.acos(Math.min(1.0, Math.sin(Math.toRadians(deg)) / Math.cos(Math.toRadians(SunModel.TILT_DEGREES))));
            ex.compute(-angle, Math.PI, 0, 0.0, 0.0);
            double sin = Math.sin(Math.toRadians(ex.elevation));
            double lumA = 0.299 * ex.ambient[0] + 0.587 * ex.ambient[1] + 0.114 * ex.ambient[2];
            double lumS = 0.299 * ex.color[0] + 0.587 * ex.color[1] + 0.114 * ex.color[2];
            double lit = lumA + lumS * sin;
            check(lit > 0.38 && (deg < 20.0 || lit > 0.5) && (deg < 32.0 || lit > 0.7) && lit < 1.25, "lit ground at elevation " + ex.elevation + " is " + lit);
        }
        // Phase 10: backlit ground stays readable. At a low sun the ground is lit at a grazing angle (sin(elevation) of the sun) or sits in the shadow of what stands
        // toward the sun, so the relight gives it the sky ambient alone (up faces: no bounce), and that was 0.30 of vanilla at 3 to 12 degrees (0.28 level, blue 1.30):
        // dark purple, near black after the AO and the grading's contrast. The ambient luma (the factor the relight multiplies an up facing, shadowed pixel by, before
        // the AO) stays at 0.37 or more from 3 degrees up (clear weather) and the lit ground at 0.42 or more up to 12 degrees; the shadow is still darker than the lit
        // ground (an up face at the same elevation) and the ambient is still cooler than the sun.
        SunModel bl = new SunModel();
        for (double deg = 3.0; deg <= 60.0; deg += 1.0) {
            double angle = Math.acos(Math.min(1.0, Math.sin(Math.toRadians(deg)) / Math.cos(Math.toRadians(SunModel.TILT_DEGREES))));
            bl.compute(-angle, Math.PI, 0, 0.0, 0.0);
            double sin = Math.sin(Math.toRadians(bl.elevation));
            double lumA = 0.2126 * bl.ambient[0] + 0.7152 * bl.ambient[1] + 0.0722 * bl.ambient[2];
            double lumS = 0.2126 * bl.color[0] + 0.7152 * bl.color[1] + 0.0722 * bl.color[2];
            if (bl.dayness > 0.95) {
                check(lumA >= 0.37, "backlit ground (ambient only) is " + lumA + " at elevation " + bl.elevation);
                check(deg > 12.0 || lumA + lumS * sin >= 0.42, "lit ground at a low sun is " + (lumA + lumS * sin) + " at elevation " + bl.elevation);
                check(lumA < lumA + lumS * sin && bl.ambient[2] > bl.ambient[0] * 1.1, "shadow darker than lit and cool at elevation " + bl.elevation);
            }
        }
        // Half resolution layout.
        p.divisor = 2;
        check(p.fill(b) && b.getFloat(196) == 400.0F && b.getFloat(200) == 12.0F && b.getInt(264) == 1280 && b.getInt(268) == 720 && b.getFloat(288) == 2.0F, "half resolution block");
        // Sun look: golden hour is warmer and weaker than noon, the ambient is blue, the moon has none.
        SunModel look = new SunModel();
        look.compute(0.0, Math.PI, 0, 0.0, 0.0);
        double noonLuma = look.color[0] + look.color[1] + look.color[2];
        check(look.ambient[2] > look.ambient[0] * 1.25 && look.ambient[2] > 0.35 && look.ambient[2] < 0.7, "noon ambient is not blue (" + look.ambient[2] + ")");
        check(look.bounce >= SunModel.BOUNCE - 1.0e-9 && look.bounce <= SunModel.BOUNCE * SunModel.EXPOSURE_MAX + 1.0e-9, "noon bounce");
        look.compute(Math.toRadians(-90.0 + 10.0 + (30.0 * 0.0)), Math.PI, 0, 0.0, 0.0);
        check(look.color[0] > look.color[2] * 1.5 && look.color[0] + look.color[1] + look.color[2] < noonLuma, "golden hour is not warmer and weaker than noon");
        look.compute(Math.PI, 0.0, 0, 0.0, 0.0);
        check(look.moon && look.ambient[2] == 0.0 && look.bounce == 0.0, "the moon has no sky ambient");
        // Garbage in: nothing is written, non-finite lighting scalars are zeroed.
        SunPass bad = new SunPass();
        bad.width = 0; bad.height = 10;
        check(!bad.fill(ByteBuffer.allocate(SunPass.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN)), "zero width accepted");
        bad.width = 10;
        bad.viewProjection[3] = Float.NaN;
        check(!bad.fill(ByteBuffer.allocate(SunPass.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN)), "NaN matrix accepted");
        bad.viewProjection[3] = 0.0F;
        bad.bounce = Float.POSITIVE_INFINITY;
        ByteBuffer c = ByteBuffer.allocate(SunPass.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        check(bad.fill(c) && c.getFloat(288) == 4.0F && c.getFloat(172) == 0.0F, "non-finite scalar not zeroed");
        System.out.printf("PASS sun model (tilt %.0f): %d checks; day of 2400 steps: %d sun, %d moon, %d without usable light; true elevation range %.1f..%.1f degrees%n",
            tilt, checks, sunSteps, moonSteps, inactive, minElevation, maxElevation);
    }
}
