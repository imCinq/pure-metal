import io.github.imcinq.puremetal.visual.SunModel;
import io.github.imcinq.puremetal.visual.WaterModel;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * Offline test of the Shaders phase 8 water model (visual/WaterModel): the block layout, finite values, the seamless real-time wave clock and camera wrap, the glint
 * rules (none below the horizon, none at new moon, none in full rain, orange at sunset). With a directory argument it writes the water block of each look scene
 * (noon, golden, sunset, night, rain, newmoon; identity matrices, the native test fills the camera) for tools/test_shaders_water.m.
 * <pre>
 *   javac -d /path/to/scratch -cp ... src/main/java/io/github/imcinq/puremetal/visual/{WaterModel,SunModel,SkyModel,...}.java tools/TestWaterModel.java
 *   java -cp /path/to/scratch TestWaterModel [/path/to/blocks]
 * </pre>
 */
public final class TestWaterModel {
    private static int checks;

    private static void check(final boolean ok, final String message) {
        checks++;
        if (!ok) {
            throw new AssertionError(message);
        }
    }

    private record Scene(String name, double sunAngle, double rain, int moonPhase) {
    }

    // The sun angles of tools/TestCloudModel.java (vanilla radians, 0 noon).
    private static final Scene[] SCENES = {
        new Scene("noon", 0.0, 0.0, 0), new Scene("golden", 1.32834, 0.0, 0), new Scene("sunset", 1.49018, 0.0, 0),
        new Scene("night", Math.PI, 0.0, 0), new Scene("rain", 0.0, 1.0, 0), new Scene("newmoon", Math.PI, 0.0, 4),
    };

    private static WaterModel model(final Scene s) {
        WaterModel m = new WaterModel();
        SunModel.direction(s.sunAngle, SunModel.TILT_DEGREES, m.sunDir);
        SunModel.direction(s.sunAngle + Math.PI, SunModel.TILT_DEGREES, m.moonDir);
        m.moonPhase = s.moonPhase;
        m.rain = s.rain;
        // vanilla's lightmap at full sky light: about 1 by day, 0.22 at night, 0.6 in full rain (the native test's vanilla water uses the same)
        double day = Math.max(0.0, Math.cos(s.sunAngle));
        for (int i = 0; i < 3; i++) {
            m.vanillaSky[i] = (0.22 + 0.78 * day) * (1.0 - 0.4 * s.rain);
        }
        m.width = 960;
        m.height = 540;
        m.projectionY = 1.0 / Math.tan(Math.toRadians(35.0));
        m.camX = 1000.5;
        m.camY = 66.0;
        m.camZ = -300.25;
        m.seconds = 1234.5;
        m.high = true;
        m.fog[0] = 0.0F;
        m.fog[1] = 1024.0F;
        m.fog[2] = 460.8F;
        m.fog[3] = 512.0F;
        m.fogColor[3] = 1.0F;
        float[] id = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
        System.arraycopy(id, 0, m.viewProjection, 0, 16);
        System.arraycopy(id, 0, m.inverseViewProjection, 0, 16);
        // The rectangles the native test draws with (an atlas of 1/16 cells): still (0, 0), flowing (1, 0), overlay (2, 0); glass is (3, 0).
        float c = 1.0F / 16.0F;
        set(m.still, 0, c);
        set(m.flow, 1, c);
        set(m.over, 2, c);
        m.compute();
        return m;
    }

    private static void set(final float[] r, final int cell, final float c) {
        r[0] = cell * c;
        r[1] = 0.0F;
        r[2] = (cell + 1) * c;
        r[3] = c;
    }

    public static void main(final String[] args) throws IOException {
        // Layout and finiteness.
        WaterModel noon = model(SCENES[0]);
        ByteBuffer b = ByteBuffer.allocate(WaterModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        check(noon.fill(b), "fill");
        check(b.getFloat(128) == 960.0F && b.getFloat(132) == 540.0F, "size row");
        check(Math.abs(b.getFloat(144) - 1000.5F) < 1e-3 && Math.abs(b.getFloat(152) - (1024.0F - 300.25F)) < 1e-3, "camera wrapped into [0, 1024)");
        check(b.getFloat(256) == (float)WaterModel.STILL_AMPLITUDE, "wave row");
        check(b.getFloat(336) == (float)WaterModel.ABSORPTION, "absorb row");
        check(b.getFloat(364) == (float)WaterModel.SSR_DISTANCE, "SSR distance on High");
        check(b.getFloat(400 + 8) == 1.0F / 16.0F, "still rectangle");
        noon.ssrHalf = true;
        ByteBuffer bh = ByteBuffer.allocate(WaterModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        noon.fill(bh);
        check(bh.getFloat(364) == -(float)WaterModel.SSR_DISTANCE, "half resolution SSR is a negative distance");
        noon.high = false;
        noon.fill(bh);
        check(bh.getFloat(364) == 0.0F, "SSR off on Medium");
        check(b.getFloat(160 + 12) > 0.5F, "noon sun glint");
        // The camera wrap: positions WRAP apart give the same block.
        WaterModel far = model(SCENES[0]);
        far.camX += 1024.0 * 977;
        far.camZ -= 1024.0 * 31;
        ByteBuffer bf = ByteBuffer.allocate(WaterModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        check(far.fill(bf), "fill far");
        check(Math.abs(bf.getFloat(144) - b.getFloat(144)) < 1e-3 && Math.abs(bf.getFloat(152) - b.getFloat(152)) < 1e-3, "camera wrap");
        // The clock: offsets in [0, 1), continuous (a small time step moves every layer by a small amount, also across the fractional wrap and after days).
        for (double t0 : new double[] {0.0, 1234.5, 86400.0 * 30.0 + 0.123}) {
            WaterModel a = model(SCENES[0]);
            a.seconds = t0;
            a.compute();
            WaterModel c = model(SCENES[0]);
            c.seconds = t0 + 1.0 / 60.0;
            c.compute();
            for (int i = 0; i < 12; i++) {
                check(a.offsets[i] >= 0.0 && a.offsets[i] < 1.0, "offset range");
                double d = Math.abs(c.offsets[i] - a.offsets[i]);
                d = Math.min(d, 1.0 - d);
                check(d < 0.006 && d > 0.0, "offset step at " + t0 + " layer " + i + ": " + d);
            }
        }
        // Glint rules.
        WaterModel night = model(SCENES[3]);
        check(night.sunGlint == 0.0 && night.moonGlint > 0.0, "night: no sun glint, moon glint at full moon");
        check(night.moonGlint < 0.35 * noon.sunGlint, "the moon glint is weaker than the sun's");
        WaterModel newMoon = model(SCENES[5]);
        check(newMoon.sunGlint == 0.0 && newMoon.moonGlint == 0.0, "new moon night: no glint at all");
        WaterModel rain = model(SCENES[4]);
        check(rain.sunGlint == 0.0 && rain.moonGlint == 0.0, "full rain: no glint");
        WaterModel sunset = model(SCENES[2]);
        check(sunset.sunColor[0] > sunset.sunColor[2] * 1.5, "sunset glint is orange");
        check(noon.sunColor[0] > 0.8 && noon.sunColor[2] > 0.6, "noon glint is near white");
        // Low is not affected (no block is written there: ShaderPasses gates on Shaders.water()); garbage stays refused.
        WaterModel bad = model(SCENES[0]);
        // under water by day the floor (the look of the water faces the OIT stages discarded) stays on; above water it fades out by day
        WaterModel ud = model(SCENES[0]);
        ud.under = true;
        ByteBuffer ub = ByteBuffer.allocate(WaterModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        check(ud.fill(ub) && ub.getFloat(332) > 0.2F && ub.getFloat(320) > 0.3F && ub.getFloat(252) == 1.0F, "under water floor by day");
        ud.lakeWall = ud.insideSheet = true;
        ud.exitX = -0.02;
        ud.exitY = 0.01;
        ud.exitSky = 15;
        check(ud.fill(ub) && ub.getFloat(236) == -2.0F && ub.getFloat(240) == -0.02F && ub.getFloat(244) == 0.01F
            && ub.getFloat(360) == -16.0F, "local underwater exits");
        ud.exitX = ud.exitY = 0;
        check(ud.fill(ub) && ub.getFloat(360) == WaterModel.ssrProbe, "left the water edge");
        WaterModel ad = model(SCENES[0]);
        ByteBuffer ab = ByteBuffer.allocate(WaterModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        check(ad.fill(ab) && ab.getFloat(332) == 0.0F && ab.getFloat(252) == 0.0F, "above water no floor by day");
        bad.inverseViewProjection[3] = Float.NaN;
        check(!bad.fill(ByteBuffer.allocate(WaterModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN)), "NaN refused");

        if (args.length > 0) {
            Path dir = Path.of(args[0]);
            Files.createDirectories(dir);
            for (Scene s : SCENES) {
                WaterModel m = model(s);
                ByteBuffer out = ByteBuffer.allocate(WaterModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
                check(m.fill(out), "fill " + s.name);
                Files.write(dir.resolve("water-" + s.name + ".bin"), out.array());
            }
            // the noon block with the camera under water (the slim pass)
            WaterModel u = model(SCENES[0]);
            u.under = true;
            u.high = false;
            ByteBuffer out = ByteBuffer.allocate(WaterModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
            check(u.fill(out), "fill under");
            Files.write(dir.resolve("water-under.bin"), out.array());
            System.out.println("wrote water blocks to " + dir);
        }
        System.out.println("PASS water model (" + checks + " checks)");
    }
}
