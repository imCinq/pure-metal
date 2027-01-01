import io.github.imcinq.puremetal.visual.AtmosModel;
import io.github.imcinq.puremetal.visual.SkyModel;
import io.github.imcinq.puremetal.visual.SunModel;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * Offline test of the Shaders phase 9 atmosphere model (pure Java, no Minecraft classes): the parameter block layout, finite blocks over a day, every weather and
 * every dimension, the shaft strength (0 below the horizon and in heavy rain, strongest at a low sun), the morning mist (clear sunrise only), rain denser than
 * clear, underwater extinction red > green > blue. With a directory argument it also writes the scene blocks for tools/test_shaders_atmos.m (per scene: the
 * PMAtmosParams block, the phase 6 sky block for the scene's sky, the grading block):
 * <pre>
 *   javac -d /path/to/scratch src/main/java/io/github/imcinq/puremetal/visual/SunModel.java src/main/java/io/github/imcinq/puremetal/visual/SunPass.java \
 *     src/main/java/io/github/imcinq/puremetal/visual/SkyModel.java src/main/java/io/github/imcinq/puremetal/visual/AtmosModel.java tools/TestAtmosModel.java
 *   java -cp /path/to/scratch TestAtmosModel /path/to/scratch/atmos
 * </pre>
 */
public final class TestAtmosModel {
    private static int checks;

    private static void check(final boolean ok, final String message) {
        checks++;
        if (!ok) {
            throw new AssertionError(message);
        }
    }

    /** A scene: mode, vanilla sun angle (0 at noon), weather, vanilla sky, fog and sunrise colors (plains, 26.3 timeline), fog distances. */
    private record Scene(String name, int mode, double sunAngle, double rain, double[] sky, double[] fog, double[] sunrise, double[] fogDist) {
    }

    private static final double[] OVERWORLD_FOG = {1.0e4, 1.0e4 + 1.0, 172.8, 192.0};
    private static final Scene[] SCENES = {
        new Scene("noon", AtmosModel.MODE_OVERWORLD, 0.0, 0.0, new double[] {0.4706, 0.6549, 1.0}, new double[] {0.7114, 0.8188, 1.0},
            new double[] {1.0, 0.898, 0.2, 0.0}, OVERWORLD_FOG),
        new Scene("golden", AtmosModel.MODE_OVERWORLD, 1.32834, 0.0, new double[] {0.4615, 0.6422, 0.9806}, new double[] {0.7741, 0.7553, 0.7366},
            new double[] {0.9399, 0.6494, 0.2, 0.3486}, OVERWORLD_FOG),
        new Scene("rain", AtmosModel.MODE_OVERWORLD, 0.0, 1.0, new double[] {0.4046, 0.4506, 0.5369}, new double[] {0.3557, 0.4094, 0.6},
            new double[] {1.0, 0.898, 0.2, 0.0}, OVERWORLD_FOG),
        new Scene("night", AtmosModel.MODE_OVERWORLD, 3.14159, 0.0, new double[] {0.0, 0.0, 0.0}, new double[] {0.0378, 0.0425, 0.0736},
            new double[] {0.7, 0.2, 0.2, 0.0}, OVERWORLD_FOG),
        new Scene("nether", AtmosModel.MODE_NETHER, 0.0, 0.0, new double[] {0.0, 0.0, 0.0}, new double[] {0.20, 0.031, 0.031},
            new double[] {0.0, 0.0, 0.0, 0.0}, new double[] {9.6, 96.0, 172.8, 192.0}),
        new Scene("end", AtmosModel.MODE_END, 0.0, 0.0, new double[] {0.0, 0.0, 0.0}, new double[] {0.059, 0.047, 0.071},
            new double[] {0.0, 0.0, 0.0, 0.0}, OVERWORLD_FOG),
        new Scene("underwater", AtmosModel.MODE_UNDERWATER, 0.0, 0.0, new double[] {0.4706, 0.6549, 1.0}, new double[] {0.03, 0.10, 0.28},
            new double[] {0.0, 0.0, 0.0, 0.0}, new double[] {-8.0, 96.0, 172.8, 192.0}),
    };

    private static AtmosModel atmos(final Scene s, final double[] sunDir) {
        AtmosModel m = new AtmosModel();
        m.mode = s.mode;
        m.flags = AtmosModel.FLAG_HAZE | AtmosModel.FLAG_SHAFTS | AtmosModel.FLAG_BLOOM | (s.mode == AtmosModel.MODE_END ? AtmosModel.FLAG_END_SKY : 0);
        m.width = 960;
        m.height = 540;
        m.projectionY = 1.0 / Math.tan(Math.toRadians(35.0));
        m.camY = s.mode == AtmosModel.MODE_UNDERWATER ? 55.0 : 70.0;
        m.cameraSky = s.mode == AtmosModel.MODE_OVERWORLD ? 1.0 : 0.0;
        System.arraycopy(sunDir, 0, m.sunDir, 0, 3);
        m.rain = s.rain;
        m.thunder = 0.0;
        System.arraycopy(s.fogDist, 0, m.fog, 0, 4);
        System.arraycopy(s.fog, 0, m.fogColor, 0, 3);
        m.fogColor[3] = 1.0;
        for (int i = 0; i < 16; i++) {
            m.viewProjection[i] = i % 5 == 0 ? 1.0F : 0.0F;
            m.inverseViewProjection[i] = i % 5 == 0 ? 1.0F : 0.0F;
        }
        m.compute();
        return m;
    }

    public static void main(final String[] args) throws IOException {
        check(AtmosModel.PARAM_BYTES == 192 + 14 * 16, "PMAtmosParams size");
        ByteBuffer b = ByteBuffer.allocate(AtmosModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        double[] sun = new double[3];
        // A day in every weather and mode: finite blocks; the shaft strength 0 below the horizon and in heavy rain.
        double maxShaftLow = 0.0;
        double shaftNoon = 0.0;
        for (Scene s : SCENES) {
            for (int step = 0; step <= 96; step++) {
                double angle = -Math.PI + step * (2.0 * Math.PI / 96.0);
                SunModel.direction(angle, SunModel.TILT_DEGREES, sun);
                for (double rain : new double[] {0.0, 0.5, 1.0}) {
                    Scene r = new Scene(s.name, s.mode, angle, rain, s.sky, s.fog, s.sunrise, s.fogDist);
                    AtmosModel m = atmos(r, sun);
                    check(m.fill(b), "fill " + s.name + " " + step + " rain " + rain);
                    double sh = m.shaftStrength();
                    if (m.sunElevation < 0.5 || rain >= 0.85 || s.mode != AtmosModel.MODE_OVERWORLD) {
                        check(sh == 0.0, "no shafts below the horizon, in heavy rain or outside the overworld: " + s.name + " elevation " + m.sunElevation + " rain " + rain);
                    }
                    if (s.mode == AtmosModel.MODE_OVERWORLD && rain == 0.0) {
                        if (m.sunElevation > 5.0 && m.sunElevation < 12.0) {
                            maxShaftLow = Math.max(maxShaftLow, sh);
                        }
                        if (m.sunElevation > 55.0) {
                            shaftNoon = Math.max(shaftNoon, sh);
                        }
                        check(m.mist() == 0.0 || sun[0] > 0.0, "mist only in the morning (sun in +x)");
                    }
                    check(rain < 1.0 || m.mist() == 0.0, "no mist in rain");
                }
            }
        }
        check(maxShaftLow > 0.4 && shaftNoon > 0.1 && shaftNoon < maxShaftLow, "shafts strongest at a low sun: " + maxShaftLow + " vs noon " + shaftNoon);
        // Quality tiers: only the shaft tap count (dim2.z) differs.
        ByteBuffer tb = ByteBuffer.allocate(AtmosModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        AtmosModel t8 = atmos(SCENES[0], sun);
        check(t8.fill(b), "default shaft parameters");
        t8.shaftTaps = 12;
        check(t8.fill(tb), "ultra shaft parameters");
        int taps = 192 + 11 * 16 + 8; // PMAtmosParams.dim2.z
        check(b.getFloat(taps) == 8.0F && tb.getFloat(taps) == 12.0F, "shaft tap counts");
        b.putFloat(taps, 12.0F);
        check(b.equals(tb), "only dim2.z changes with shaft quality");
        // Rain is denser than clear (the first haze float).
        SunModel.direction(0.0, SunModel.TILT_DEGREES, sun);
        atmos(SCENES[0], sun).fill(b);
        float clear = b.getFloat(192 + 3 * 16);
        atmos(SCENES[2], sun).fill(b);
        float wet = b.getFloat(192 + 3 * 16);
        check(wet > 3.0F * clear, "rain haze denser: " + wet + " vs " + clear);
        // Underwater: reds die first.
        atmos(SCENES[6], sun).fill(b);
        float sr = b.getFloat(192 + 10 * 16), sg = b.getFloat(192 + 10 * 16 + 4), sb = b.getFloat(192 + 10 * 16 + 8);
        check(sr > sg && sg > sb && sb > 0.0F, "underwater extinction red > green > blue: " + sr + " " + sg + " " + sb);
        AtmosModel water = atmos(SCENES[6], sun);
        int rays = 192 + 11 * 16 + 12;
        water.fill(b);
        check(b.getFloat(rays) == 0, "underwater rays disabled");
        water.underwaterRays = true;
        water.fill(b);
        check(b.getFloat(rays) > 0.9, "sunlit water");
        check(b.getFloat(rays - 8) == 0, "shaded water surface");
        water.plainWater = true;
        water.fill(b);
        check(b.getFloat(rays - 8) == 1, "vanilla water surface");
        water.plainWater = false;
        water.rain = 1.0;
        water.fill(b);
        check(b.getFloat(rays) == 0, "no underwater rays in heavy rain");
        water.rain = 0.0;
        water.sunDir[1] = -1.0;
        water.fill(b);
        check(b.getFloat(rays) == 0, "no underwater rays at night");
        // Haze levels: Strongest is the default (owner pick 2026-12-12); Stronger and Strongest are denser, thinner with height, bluer in clear daylight only; other modes untouched.
        AtmosModel dh = atmos(SCENES[0], sun);
        dh.lodLink = 1.0;
        check(dh.fill(b), "fill with the LOD haze");
        check(Math.abs(b.getFloat(192 + 3 * 16) - AtmosModel.LOD_HAZE_DENSITY) < 1.0e-8 && b.getFloat(192 + 3 * 16 + 4) == 0.0F && b.getFloat(192 + 3 * 16 + 8) == 0.0F,
            "the LOD haze: its density, no height falloff, no mist");
        check(AtmosModel.HAZE_LEVEL_DEFAULT == AtmosModel.HAZE_STRONGEST, "Strongest is the default haze level");
        ByteBuffer lb = ByteBuffer.allocate(AtmosModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        for (Scene s : SCENES) {
            AtmosModel c0 = atmos(s, sun);
            c0.hazeLevel = AtmosModel.HAZE_CURRENT;
            c0.fill(b);
            for (int level = AtmosModel.HAZE_STRONGER; level <= AtmosModel.HAZE_STRONGEST; level++) {
                AtmosModel c1 = atmos(s, sun);
                c1.hazeLevel = level;
                check(c1.fill(lb), "fill level " + level + " " + s.name);
                int changed = 0;
                for (int i = 0; i < AtmosModel.PARAM_BYTES; i++) {
                    changed += b.get(i) != lb.get(i) ? 1 : 0;
                }
                if (s.mode != AtmosModel.MODE_OVERWORLD) {
                    check(changed == 0, "haze level leaves " + s.name + " unchanged");
                    continue;
                }
                int h = 192 + 3 * 16, col = 192 + 4 * 16;
                double mult = level == AtmosModel.HAZE_STRONGER ? 1.5 : 2.5;
                check(Math.abs(lb.getFloat(h) - mult * b.getFloat(h)) < 1.0e-6 * mult * b.getFloat(h) + 1.0e-9, "level " + level + " density x" + mult + " " + s.name);
                check(lb.getFloat(h + 4) > b.getFloat(h + 4), "level " + level + " thinner with height " + s.name);
                double r0 = b.getFloat(col + 8) / Math.max(b.getFloat(col), 1.0e-6F), r1 = lb.getFloat(col + 8) / Math.max(lb.getFloat(col), 1.0e-6F);
                if (s.name.equals("noon")) {
                    check(r1 > r0 * 1.15, "level " + level + " bluer at noon: " + r1 + " vs " + r0);
                } else if (s.name.equals("rain")) {
                    check(Math.abs(r1 - r0) < 1.0e-6, "level " + level + " keeps the " + s.name + " haze color");
                }
                check(lb.getFloat(192 + 5 * 16) == b.getFloat(192 + 5 * 16), "level " + level + " keeps the sun glow " + s.name);
            }
        }
        // Shafts off (flag) gives strength 0.
        AtmosModel off = atmos(SCENES[1], sun);
        off.flags &= ~AtmosModel.FLAG_SHAFTS;
        check(off.shaftStrength() == 0.0, "shaft flag off");

        if (args.length > 0) {
            Path dir = Path.of(args[0]);
            Files.createDirectories(dir);
            float[] identity = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
            for (Scene s : SCENES) {
                SunModel.direction(s.sunAngle, SunModel.TILT_DEGREES, sun);
                AtmosModel m = atmos(s, sun);
                SkyModel k = new SkyModel();
                System.arraycopy(sun, 0, k.sunDir, 0, 3);
                SunModel.direction(s.sunAngle + Math.PI, SunModel.TILT_DEGREES, k.moonDir);
                k.moonPhase = 0;
                k.rain = s.rain;
                System.arraycopy(s.sky, 0, k.skyColor, 0, 3);
                System.arraycopy(s.fog, 0, k.fogColor, 0, 3);
                System.arraycopy(s.sunrise, 0, k.sunriseColor, 0, 4);
                k.skyEnd = 192.0;
                k.compute();
                float[] grade = new float[SkyModel.GRADE_FLOATS];
                SkyModel.grading(k.sunElevation, s.rain, 0.0, s.mode == AtmosModel.MODE_OVERWORLD || s.mode == AtmosModel.MODE_UNDERWATER, grade);
                ByteBuffer out = ByteBuffer.allocate(AtmosModel.PARAM_BYTES + SkyModel.PARAM_BYTES + 4 * SkyModel.GRADE_FLOATS).order(ByteOrder.LITTLE_ENDIAN);
                ByteBuffer a = ByteBuffer.allocate(AtmosModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
                check(m.fill(a), "fill " + s.name);
                ByteBuffer kb = ByteBuffer.allocate(SkyModel.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
                check(k.fill(kb, identity, 960, 540), "sky fill " + s.name);
                out.put(a.array()).put(kb.array());
                for (int i = 0; i < SkyModel.GRADE_FLOATS; i++) {
                    out.putFloat(grade[i]);
                }
                Files.write(dir.resolve(s.name + ".bin"), out.array());
            }
            System.out.println("wrote scene blocks to " + dir);
        }
        System.out.println("PASS atmosphere model (" + checks + " checks, shaft low " + String.format("%.3f", maxShaftLow) + ", noon "
            + String.format("%.3f", shaftNoon) + ")");
    }
}
