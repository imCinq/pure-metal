package io.github.imcinq.puremetal.visual.vibrantvisuals;

/**
 * The daylight of Vibrant Visuals for one frame: sun, moon, sky colours, ambient light and fog range, from the time of day, the weather and the
 * dimension. The passes read it as uniforms (vvSun, vvMoon, vvKey, vvZenith, vvHorizon, vvHalo, vvAmbient, vvFog; vibrantvisuals/shaders/lib/sky.glsl).
 *
 * <p>The day curves are key frames over the day phase (0 noon, 0.25 dusk, 0.5 midnight, 0.75 dawn, from the sun's position), linearly interpolated.
 * Their values follow the Vibrant Visuals look: a 100 lux sun that turns orange towards dusk, a 0.4 lux moon, a blue-grey zenith that goes dark grey
 * at night and a horizon that runs through peach, pink and lavender at dawn and dusk. Colours are in 0..255 and taken as linear light (sun, moon)
 * or as sRGB (sky). Pure (no game classes), so tools/TestVibrantVisualsSky.java can run it offline.
 */
public final class VibrantVisualsSky {
    /** A curve: key phases (ascending, 0 to 1) and their values (one or three each). */
    record Curve(float[] at, float[][] v) {
        float[] get(final float t, final float[] out) {
            int i = 1;
            while (i < this.at.length - 1 && t > this.at[i]) {
                i++;
            }
            float f = Math.clamp((t - this.at[i - 1]) / Math.max(this.at[i] - this.at[i - 1], 1.0e-6F), 0.0F, 1.0F);
            for (int k = 0; k < out.length; k++) {
                out[k] = this.v[i - 1][k] + (this.v[i][k] - this.v[i - 1][k]) * f;
            }
            return out;
        }

        float get(final float t) {
            return this.get(t, new float[1])[0];
        }
    }

    private static Curve curve(final float[] at, final float... values) {
        int n = values.length / at.length;
        float[][] v = new float[at.length][n];
        for (int i = 0; i < at.length; i++) {
            System.arraycopy(values, i * n, v[i], 0, n);
        }
        return new Curve(at, v);
    }

    static final Curve SUN_LUX = curve(new float[] {0.0F, 0.05F, 0.282F, 0.2915F, 0.292F, 0.709F, 0.719F, 0.95F, 1.0F},
        100, 100, 1, 0.01F, 0, 0, 1, 100, 100);
    static final Curve SUN_TINT = curve(new float[] {0.0F, 0.1408F, 0.2169F, 0.2429F, 0.2695F, 0.3146F, 0.507F, 0.7179F, 0.8011F, 1.0F},
        255, 227, 215, 255, 173, 81, 255, 155, 82, 255, 127, 0, 255, 127, 0, 255, 154, 154, 255, 105, 0, 255, 133, 133, 255, 173, 81, 255, 227, 215);
    static final Curve MOON_LUX = curve(new float[] {0.0F, 0.2F, 0.225F, 0.735F, 0.75F, 1.0F}, 0, 0, 0.4F, 0.4F, 0, 0);
    static final Curve ZENITH = curve(new float[] {0.0F, 0.1997F, 0.3526F, 0.6449F, 0.8003F, 1.0F},
        103, 130, 170, 103, 130, 170, 40, 40, 40, 40, 40, 40, 103, 130, 170, 103, 130, 170);
    static final Curve HORIZON = curve(new float[] {0.0F, 0.1671F, 0.2171F, 0.2393F, 0.2764F, 0.3615F, 0.4018F, 0.617F, 0.6545F, 0.7069F, 0.7487F, 0.7864F,
        0.83F, 1.0F},
        183, 189, 198, 183, 189, 198, 243, 184, 149, 255, 187, 163, 136, 108, 108, 168, 168, 238, 83, 117, 157, 83, 117, 157, 144, 144, 238, 223, 187, 237,
        255, 211, 179, 226, 213, 191, 183, 189, 198, 183, 189, 198);
    /** Strength of the sky gradient (its brightness per lux). */
    static final Curve RAYLEIGH = curve(new float[] {0.0F, 0.1387F, 0.25F, 0.7174F, 0.9293F, 1.0F}, 10, 10, 5, 5, 10, 10);
    /** The glow around the low sun: its strength and the exponent of its lobe (wide at dawn and dusk). */
    static final Curve HALO = curve(new float[] {0.0F, 0.2F, 0.25F, 0.4F, 0.6F, 0.75F, 0.8F, 1.0F},
        0, 0, 0, 0, 0.75F, 0.0738F, 0, 0, 0, 0, 0.75F, 0.05F, 0, 0, 0, 0);
    /** How high the horizon colour and the glow reach (sine of the elevation above a quarter below the horizon, and above the horizon). */
    static final Curve HORIZON_SPAN = curve(new float[] {0.0F, 0.25F, 0.3009F, 0.75F, 0.827F, 1.0F}, 0.8F, 0.5F, 0.25F, 0.25F, 0.5F, 0.8F);
    static final Curve HALO_SPAN = curve(new float[] {0.0F, 0.1F, 0.2F, 0.8F, 0.9F, 1.0F}, 0.5F, 0.5F, 1.0F, 1.0F, 0.5F, 0.5F);

    static final float[] MOON_TINT = {163 / 255.0F, 182 / 255.0F, 255 / 255.0F};
    /** The moon as a key light: cold white, three times its lux (so it casts visible shadows). */
    static final float[] MOON_KEY = {0.84F * 3.0F, 0.90F * 3.0F, 1.0F * 3.0F};
    static final float[] SKY_AMBIENT = {0.476F, 0.654F, 1.0F};
    /** Share of the sun's and moon's illuminance that lights the shade as sky light; the least light anywhere. */
    static final float AMBIENT_SHARE = 0.25F, AMBIENT_FLOOR = 0.02F, AMBIENT_LUX = 0.02F;
    /** Sine of the elevation over which a body's direct light fades in above the horizon. */
    static final float KEY_FADE = 0.105F;
    static final float RAIN_GREY = 103.0F, STORM_GREY = 51.0F, STORM_WEIGHT = 0.75F, SNOW_GREY = 190.0F;
    static final float[] SNOW_TOP = {70, 84, 112}, SNOW_RIM = {325, 230, 205};

    // ---- this frame (uniform vec4s, w as noted) ------------------------------------------------------------------------------------------------
    /** rgb the sun's tint (linear), w its lux. */
    public final float[] sun = new float[4];
    /** rgb the moon's tint (linear), w its lux. */
    public final float[] moon = new float[4];
    /** rgb the light that casts the shadows (tint x lux, faded at the horizon, 0 under rain), w 1 while that is the sun. */
    public final float[] key = new float[4];
    /** rgb zenith (linear), w the gradient's strength. */
    public final float[] zenith = new float[4];
    /** rgb horizon (linear), w how high it reaches. */
    public final float[] horizon = new float[4];
    /** x the glow's strength, y its lobe exponent, z how high it reaches, w 0. */
    public final float[] halo = new float[4];
    /** rgb the sky light of the shade, w the least light. */
    public final float[] ambient = new float[4];
    /** x the distance the fog starts at (blocks), y 1 / its length, z the exponential fog of falling snow (per block), w 0. */
    public final float[] fog = new float[4];

    /**
     * This frame's state. {@code dimension}: overworld, nether or end; {@code sunAngle}: 0 sunrise, 0.25 noon (Iris' convention); {@code sunY}, {@code moonY}:
     * the bodies' elevation (sine); {@code rain}, {@code thunder}: the game's levels; {@code snow}, {@code precipitation}: smoothed shares of a snowing / any
     * precipitating biome at the camera; {@code far}: the render distance (blocks); {@code fogColor}: the game's fog colour (sRGB, the Nether's sky);
     * {@code endFlash}: 0..1.
     */
    public void update(final String dimension, final float sunAngle, final float sunY, final float moonY, final float rain, final float thunder, final float snow,
        final float precipitation, final float far, final float[] fogColor, final float endFlash) {
        float d = sunAngle - 0.25F;
        d -= (float)Math.floor(d);
        float wet = Math.clamp(rain, 0.0F, 1.0F), clear = 1.0F - wet;
        float sunLux = SUN_LUX.get(d), moonLux = MOON_LUX.get(d);
        float[] tint = SUN_TINT.get(d, new float[3]);
        set(this.sun, tint[0] / 255.0F, tint[1] / 255.0F, tint[2] / 255.0F, sunLux);
        set(this.moon, MOON_TINT[0], MOON_TINT[1], MOON_TINT[2], moonLux);
        boolean sunKey = sunAngle <= 0.5F;
        float fade = smoothstep(0.0F, KEY_FADE, sunKey ? sunY : moonY) * clear;
        if (sunKey) {
            set(this.key, this.sun[0] * sunLux * fade, this.sun[1] * sunLux * fade, this.sun[2] * sunLux * fade, 1.0F);
        } else {
            set(this.key, MOON_KEY[0] * moonLux * fade, MOON_KEY[1] * moonLux * fade, MOON_KEY[2] * moonLux * fade, 0.0F);
        }

        // the sky: grey under rain, darker under thunder; where it snows a blue-grey zenith and a warm horizon that fades with the sun
        float[] top = ZENITH.get(d, new float[3]), rim = HORIZON.get(d, new float[3]);
        float[] clearTop = top.clone(), clearRim = rim.clone();
        float s = Math.clamp(snow, 0.0F, 1.0F);
        float rainGrey = RAIN_GREY + (SNOW_GREY - RAIN_GREY) * s, stormGrey = STORM_GREY + (SNOW_GREY - STORM_GREY) * s;
        float storm = Math.clamp(thunder, 0.0F, 1.0F) * STORM_WEIGHT;
        float rimLight = smoothstep(-0.1F, 0.15F, sunY);
        for (int i = 0; i < 3; i++) {
            top[i] = mix(mix(top[i], rainGrey, wet), stormGrey, storm);
            rim[i] = mix(mix(rim[i], rainGrey, wet), stormGrey, storm);
            if (s > 0.0F) {
                top[i] = mix(top[i], mix(clearTop[i], SNOW_TOP[i], wet), s);
                rim[i] = mix(rim[i], mix(clearRim[i], mix(SNOW_TOP[i], SNOW_RIM[i], rimLight), wet), s);
            }
        }
        set(this.zenith, srgb(top[0]), srgb(top[1]), srgb(top[2]), RAYLEIGH.get(d));
        set(this.horizon, srgb(rim[0]), srgb(rim[1]), srgb(rim[2]), HORIZON_SPAN.get(d) + 0.25F);
        float[] h = HALO.get(d, new float[2]);
        set(this.halo, h[0] * clear, h[1], HALO_SPAN.get(d), 0.0F);
        float sky = AMBIENT_SHARE * (sunLux + moonLux + AMBIENT_LUX);
        set(this.ambient, SKY_AMBIENT[0] * sky, SKY_AMBIENT[1] * sky, SKY_AMBIENT[2] * sky, AMBIENT_FLOOR);
        // distance fog: the last 40 % of the render distance, in rain or snow from 23 % to 70 % of it
        float weather = wet * Math.clamp(precipitation, 0.0F, 1.0F);
        float start = mix(0.6042F, 0.23F, weather), end = mix(0.9976F, 0.7F, weather);
        set(this.fog, start * far, 1.0F / Math.max((end - start) * far, 1.0F), s * wet * 0.0003F, 0.0F);

        if (dimension.equals("nether")) {
            // the biome's fog colour as the sky, no sun or moon, a fixed least light, fog from 10 to 96 blocks
            float[] c = {srgb(fogColor[0] * 255.0F), srgb(fogColor[1] * 255.0F), srgb(fogColor[2] * 255.0F)};
            set(this.sun, 1.0F, 1.0F, 1.0F, 0.0F);
            set(this.moon, 1.0F, 1.0F, 1.0F, 0.0F);
            set(this.key, 0.0F, 0.0F, 0.0F, 0.0F);
            set(this.zenith, c[0], c[1], c[2], 2.4F);
            set(this.horizon, c[0], c[1], c[2], 1.8F);
            set(this.halo, 0.0F, 1.0F, 0.5F, 0.0F);
            set(this.ambient, 0.0F, 0.0F, 0.0F, 0.5F);
            set(this.fog, 10.0F, 1.0F / 86.0F, 0.0F, 0.0F);
        } else if (dimension.equals("end")) {
            // a dark violet sky, a fixed least light; the only direct light is the End flash
            set(this.sun, 1.0F, 1.0F, 1.0F, 0.0F);
            set(this.moon, 1.0F, 1.0F, 1.0F, 0.0F);
            float flash = 3.0F * Math.clamp(endFlash, 0.0F, 1.0F);
            set(this.key, srgb(228) * flash, srgb(93) * flash, srgb(255) * flash, 0.0F);
            set(this.zenith, srgb(22), srgb(17), srgb(36), 5.0F);
            set(this.horizon, srgb(1), srgb(1), srgb(5), 1.25F);
            set(this.halo, 0.0F, 1.0F, 0.5F, 0.0F);
            set(this.ambient, 0.0F, 0.0F, 0.0F, 0.125F);
        }
    }

    static float srgb(final float v255) {
        float c = Math.max(v255, 0.0F) / 255.0F;
        return c <= 0.04045F ? c / 12.92F : (float)Math.pow((c + 0.055F) / 1.055F, 2.4F);
    }

    static float smoothstep(final float a, final float b, final float x) {
        float t = Math.clamp((x - a) / (b - a), 0.0F, 1.0F);
        return t * t * (3.0F - 2.0F * t);
    }

    static float mix(final float a, final float b, final float t) {
        return a + (b - a) * t;
    }

    private static void set(final float[] v, final float x, final float y, final float z, final float w) {
        v[0] = x;
        v[1] = y;
        v[2] = z;
        v[3] = w;
    }
}
