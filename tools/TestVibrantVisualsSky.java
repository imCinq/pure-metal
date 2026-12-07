import io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsSky;

/**
 * Offline test of VibrantVisualsSky: the sun is the key light by day (100 lux, warm white), the cold white moon at three times its lux by night, nothing
 * under rain; the key light and the sky change smoothly over the whole day (also where the sun hands over to the moon); the Nether has no key light, the
 * End only its flash; the distance fog covers the last part of the render distance.
 * Usage: java -cp build/classes/java/main tools/TestVibrantVisualsSky.java
 */
public final class TestVibrantVisualsSky {
    static int failed;

    static void check(String name, boolean ok) {
        if (!ok) failed++;
        System.out.println((ok ? "PASS " : "FAIL ") + name);
    }

    static final float[] FOG = {0.6F, 0.7F, 0.9F};

    static void at(VibrantVisualsSky s, String dim, float angle, float rain) {
        float y = (float)Math.sin(angle * 2.0 * Math.PI);
        s.update(dim, angle, y, -y, rain, 0.0F, 0.0F, 1.0F, 256.0F, FOG, 0.0F);
    }

    static float max3(float[] v) {
        return Math.max(v[0], Math.max(v[1], v[2]));
    }

    public static void main(String[] args) {
        VibrantVisualsSky s = new VibrantVisualsSky();
        at(s, "overworld", 0.25F, 0.0F);
        check("noon: the sun is the key light, 100 lux warm white", s.key[3] == 1.0F && Math.abs(s.key[0] - 100.0F) < 0.01F && s.key[2] < s.key[0]
            && s.key[2] > 0.8F * s.key[0]);
        at(s, "overworld", 0.75F, 0.0F);
        check("midnight: the moon, cold white at 3 x 0.4 lux", s.key[3] == 0.0F && Math.abs(s.key[2] - 1.2F) < 0.001F && s.key[0] < s.key[2]
            && s.key[0] > 0.8F * s.key[2]);
        at(s, "overworld", 0.25F, 1.0F);
        check("rain: no key light, a grey sky, fog closer", max3(s.key) == 0.0F && Math.abs(s.zenith[0] - s.zenith[2]) < 1e-6F && s.fog[0] < 0.3F * 256.0F);

        boolean finite = true, smooth = true;
        float worstKey = 0.0F, worstSky = 0.0F;
        float[] lastKey = null, lastSky = null;
        for (int i = 0; i <= 4000; i++) {
            float angle = i / 4000.0F;
            at(s, "overworld", angle, 0.0F);
            float[][] all = {s.sun, s.moon, s.key, s.zenith, s.horizon, s.halo, s.ambient, s.fog};
            for (float[] v : all) for (float x : v) finite &= Float.isFinite(x) && x >= 0.0F;
            if (lastKey != null) {
                for (int k = 0; k < 3; k++) {
                    worstKey = Math.max(worstKey, Math.abs(s.key[k] - lastKey[k]));
                    worstSky = Math.max(worstSky, Math.max(Math.abs(s.zenith[k] - lastSky[k]), Math.abs(s.horizon[k] - lastSky[3 + k])));
                }
            }
            lastKey = s.key.clone();
            lastSky = new float[] {s.zenith[0], s.zenith[1], s.zenith[2], s.horizon[0], s.horizon[1], s.horizon[2]};
        }
        smooth = worstKey < 1.0F && worstSky < 0.02F;
        check("all values finite and not negative over the day", finite);
        check("the key light and the sky change smoothly (worst step " + worstKey + " lux, " + worstSky + " sky)", smooth);

        s.update("nether", 0.25F, 1.0F, -1.0F, 0.0F, 0.0F, 0.0F, 0.0F, 256.0F, FOG, 0.0F);
        check("Nether: no key light, the fog colour as the sky", max3(s.key) == 0.0F && s.zenith[2] > s.zenith[0] && s.ambient[3] == 0.5F);
        s.update("end", 0.25F, 1.0F, -1.0F, 0.0F, 0.0F, 0.0F, 0.0F, 256.0F, FOG, 0.0F);
        float dark = max3(s.key);
        s.update("end", 0.25F, 1.0F, -1.0F, 0.0F, 0.0F, 0.0F, 0.0F, 256.0F, FOG, 1.0F);
        check("End: no key light but the flash", dark == 0.0F && max3(s.key) > 1.0F && s.key[3] == 0.0F);
        at(s, "overworld", 0.25F, 0.0F);
        check("clear fog: the last 40 % of the render distance", Math.abs(s.fog[0] - 0.6042F * 256.0F) < 0.01F && Math.abs(1.0F / s.fog[1] - (0.9976F - 0.6042F) * 256.0F) < 0.1F);
        System.out.println(failed == 0 ? "ALL PASS" : failed + " FAILED");
        System.exit(failed == 0 ? 0 : 1);
    }
}
