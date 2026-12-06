package io.github.imcinq.puremetal.visual;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Properties;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Offline test of the Shaders preset toggles (Shader Shadows, Volumetric Clouds, Water Reflections, Glow and Light Shafts). Never writes the real
 * settings file: {@link Shaders#writer} is replaced with an in-memory Properties.
 *
 * Usage (after ./gradlew compileJava, from the repo root; needs the slf4j jar on the classpath):
 *   java -cp build/classes/java/main:SLF4J_JAR tools/TestShaderToggles.java
 * Run it again with -Dpuremetal.shadersWater=false (or any other dev flag) to check that the matching toggle is disabled. Do not pass
 * -Dpuremetal.shaders: the preset is then forced and the preset checks cannot run.
 */
public final class TestShaderToggles {
    /**
     * Sanity limit (characters). Sodium wraps option tooltips by pixel width (Font.split, width min(200, available)), so a long line
     * wraps instead of clipping; this char limit only catches runaway lines.
     */
    static final int MAX_LINE = 120;

    static int passed;
    static int failed;

    static void check(final String name, final boolean ok) {
        if (ok) {
            passed++;
        } else {
            failed++;
            System.out.println("FAIL: " + name);
        }
    }

    static final Shaders.Preset[] PRESETS = Shaders.Preset.values();

    static void setPreset(final Shaders.Preset value) {
        Shaders.setPreset(value);
    }

    static void allToggles(final boolean on) {
        for (Shaders.Toggle t : Shaders.Toggle.values()) {
            Shaders.setToggle(t, on);
        }
    }

    static int quality(final Shaders.Preset value) {
        setPreset(value);
        return Shaders.quality();
    }

    static boolean anyOn() {
        for (Shaders.Toggle t : Shaders.Toggle.values()) {
            if (Shaders.isOn(t)) {
                return true;
            }
        }
        return false;
    }

    /** Dev flags that force a toggle off, read the same way Shaders reads them. */
    static boolean flagFalse(final String name) {
        return "false".equalsIgnoreCase(System.getProperty(name));
    }

    static boolean forcedBy(final Shaders.Toggle t) {
        return switch (t) {
            case SHADOWS -> flagFalse("puremetal.shadersShadows") && flagFalse("puremetal.shadersAo");
            case CLOUDS -> flagFalse("puremetal.shadersClouds");
            case WATER -> flagFalse("puremetal.shadersWater");
            case GLOW -> flagFalse("puremetal.shadersBloom") && flagFalse("puremetal.shadersHaze") && flagFalse("puremetal.shadersShafts");
        };
    }

    public static void main(final String[] args) throws Exception {
        Properties store = new Properties();
        Shaders.writer = update -> update.accept(store);
        Shaders.metalActive = () -> false;
        check("water blocked by Metal renderer off (or the debug flag first)", Shaders.blocked(Shaders.Toggle.WATER, Shaders.Preset.HIGH)
            == (forcedBy(Shaders.Toggle.WATER) ? Shaders.Blocked.DEBUG : Shaders.Blocked.METAL));
        Shaders.metalActive = () -> true;
        check("water enabled when Metal renderer is on (no flag)", forcedBy(Shaders.Toggle.WATER) || Shaders.blocked(Shaders.Toggle.WATER, Shaders.Preset.HIGH) == Shaders.Blocked.NONE);
        Shaders.metalActive = () -> false;
        check("test starts without -Dpuremetal.shaders", System.getProperty("puremetal.shaders") == null);

        // 1. Each preset sets the toggles.
        for (Shaders.Preset p : new Shaders.Preset[] {Shaders.Preset.OFF, Shaders.Preset.LOW, Shaders.Preset.MEDIUM, Shaders.Preset.HIGH, Shaders.Preset.ULTRA}) {
            setPreset(p);
            boolean ok = true;
            for (Shaders.Toggle t : Shaders.Toggle.values()) {
                ok &= Shaders.isOn(t) == Shaders.presetDefault(p, t);
            }
            check("preset " + p + " sets the toggles to its defaults", ok);
        }
        setPreset(Shaders.Preset.MEDIUM);
        check("Medium: Glow defaults off", !Shaders.isOn(Shaders.Toggle.GLOW));
        check("Medium: Shadows, Clouds, Water default on", Shaders.isOn(Shaders.Toggle.SHADOWS) && Shaders.isOn(Shaders.Toggle.CLOUDS)
            && Shaders.isOn(Shaders.Toggle.WATER));
        check("High: Glow defaults on", Shaders.presetDefault(Shaders.Preset.HIGH, Shaders.Toggle.GLOW));
        check("Ultra: all default on", Shaders.presetDefault(Shaders.Preset.ULTRA, Shaders.Toggle.GLOW));

        setPreset(Shaders.Preset.HIGH);
        setPreset(Shaders.Preset.OFF);
        check("preset OFF is saved", "off".equals(store.getProperty("shaders")));

        // 2. Off and Low ignore the toggles.
        for (Shaders.Preset p : new Shaders.Preset[] {Shaders.Preset.OFF, Shaders.Preset.LOW}) {
            setPreset(p);
            allToggles(true);
            check(p + ": shadows() false with toggle on", !Shaders.shadows());
            check(p + ": clouds() false with toggle on", !Shaders.clouds());
            check(p + ": cloudShadows() false with toggle on", !Shaders.cloudShadows());
            check(p + ": water() false with toggle on", !Shaders.water());
            check(p + ": bloom() false with toggle on", !Shaders.bloom());
            check(p + ": haze() false with toggle on", !Shaders.haze());
            check(p + ": shafts() false with toggle on", !Shaders.shafts());
            check(p + ": blocked is PRESET", Shaders.blocked(Shaders.Toggle.WATER, p) == Shaders.Blocked.PRESET);
        }
        setPreset(Shaders.Preset.OFF);
        check("Off: ao() false", !Shaders.ao());
        setPreset(Shaders.Preset.LOW);
        check("Low: ao() true regardless of the Shader Shadows toggle", Shaders.ao());
        allToggles(false);
        check("Low: ao() true with the Shader Shadows toggle off", Shaders.ao());

        // 3. Medium: each toggle switches off its own effects and only those (where no dev flag forces them).
        setPreset(Shaders.Preset.MEDIUM);
        allToggles(true);
        if (!forcedBy(Shaders.Toggle.SHADOWS)) {
            check("Medium all on: shadows() true", flagFalse("puremetal.shadersShadows") || Shaders.shadows());
        }
        if (!forcedBy(Shaders.Toggle.CLOUDS)) {
            check("Medium all on: clouds() true", Shaders.clouds());
        }
        if (!forcedBy(Shaders.Toggle.WATER)) {
            check("Medium all on: water() true", Shaders.water());
        }
        if (!forcedBy(Shaders.Toggle.GLOW)) {
            check("Medium all on: bloom() true", flagFalse("puremetal.shadersBloom") || Shaders.bloom());
        }
        for (Shaders.Toggle off : Shaders.Toggle.values()) {
            allToggles(true);
            Shaders.setToggle(off, false);
            check("Medium: " + off + " off leaves other toggles on", anyOn());
            switch (off) {
                case SHADOWS -> {
                    check("Medium: SHADOWS off turns off shadows()", !Shaders.shadows());
                    check("Medium: SHADOWS off turns off gtao()", !Shaders.gtao());
                    check("Medium: SHADOWS off turns off ao()", !Shaders.ao());
                    check("Medium: SHADOWS off turns off cloudShadows()", !Shaders.cloudShadows());
                    check("Medium: SHADOWS off keeps clouds()", forcedBy(Shaders.Toggle.CLOUDS) || Shaders.clouds());
                }
                case CLOUDS -> {
                    check("Medium: CLOUDS off turns off clouds()", !Shaders.clouds());
                    check("Medium: CLOUDS off turns off cloudShadows()", !Shaders.cloudShadows());
                }
                case WATER -> {
                    check("Medium: WATER off turns off water()", !Shaders.water());
                }
                case GLOW -> {
                    check("Medium: GLOW off turns off bloom()", !Shaders.bloom());
                    check("Medium: GLOW off turns off haze()", !Shaders.haze());
                    check("Medium: GLOW off turns off shafts()", !Shaders.shafts());
                }
            }
        }

        // 3b. SSR is High only: it follows Water Reflections at High.
        setPreset(Shaders.Preset.HIGH);
        allToggles(true);
        if (!flagFalse("puremetal.shadersWater")) {
            check("High all on: waterSsr() true", Shaders.waterSsr());
            Shaders.setToggle(Shaders.Toggle.WATER, false);
            check("High: WATER off turns off waterSsr()", !Shaders.waterSsr());
            Shaders.setToggle(Shaders.Toggle.WATER, true);
        }

        // 3c. One Apply: the preset reset runs first, then the explicit toggle edits, whatever the setter order.
        setPreset(Shaders.Preset.MEDIUM);
        allToggles(true);
        Shaders.stageToggle(Shaders.Toggle.CLOUDS, false);
        Shaders.stagePreset(Shaders.Preset.HIGH);
        Shaders.commitStaged();
        check("one Apply saves preset High", "high".equals(store.getProperty("shaders")));
        check("one Apply keeps explicit Clouds OFF", !Shaders.isOn(Shaders.Toggle.CLOUDS));
        check("one Apply resets the other toggles to High", Shaders.isOn(Shaders.Toggle.WATER));

        // 3d. A toggle save never rewrites the preset key (a dev flag may force the preset).
        Properties keep = new Properties();
        keep.setProperty("shaders", "low");
        Shaders.storeToggles(keep, 0);
        check("toggle save keeps the shaders key", "low".equals(keep.getProperty("shaders")));

        // 3e. Ultra: defaults on, the toggles work, quality tiers, High-only gates at High and Ultra.
        setPreset(Shaders.Preset.ULTRA);
        check("Ultra defaults: all four toggles on", Shaders.isOn(Shaders.Toggle.SHADOWS) && Shaders.isOn(Shaders.Toggle.CLOUDS)
            && Shaders.isOn(Shaders.Toggle.WATER) && Shaders.isOn(Shaders.Toggle.GLOW));
        check("Ultra saved as ultra", "ultra".equals(store.getProperty("shaders")));
        check("Ultra label", Shaders.label(Shaders.Preset.ULTRA).equals("Ultra"));
        check("Ultra: the toggles are not blocked by the preset", Shaders.blocked(Shaders.Toggle.GLOW, Shaders.Preset.ULTRA) != Shaders.Blocked.PRESET);
        if (!flagFalse("puremetal.shadersWater")) {
            check("Ultra: waterSsr() true with Water on", Shaders.waterSsr());
            Shaders.setToggle(Shaders.Toggle.WATER, false);
            check("Ultra: WATER off turns off water()", !Shaders.water());
            check("Ultra: WATER off turns off waterSsr()", !Shaders.waterSsr());
            Shaders.setToggle(Shaders.Toggle.WATER, true);
        }
        if (!flagFalse("puremetal.shadersBloom") && !flagFalse("puremetal.shadersHaze") && !flagFalse("puremetal.shadersShafts")) {
            Shaders.setToggle(Shaders.Toggle.GLOW, false);
            check("Ultra: GLOW off turns off bloom()", !Shaders.bloom());
            check("Ultra: GLOW off turns off shafts()", !Shaders.shafts());
            Shaders.setToggle(Shaders.Toggle.GLOW, true);
        }
        allToggles(true);
        check("quality OFF is 0", quality(Shaders.Preset.OFF) == 0);
        check("quality LOW is 0", quality(Shaders.Preset.LOW) == 0);
        check("quality MEDIUM is 1", quality(Shaders.Preset.MEDIUM) == 1);
        check("quality HIGH is 2", quality(Shaders.Preset.HIGH) == 2);
        check("quality ULTRA is 3", quality(Shaders.Preset.ULTRA) == 3);
        // High-only gates are on at both High and Ultra.
        if (!flagFalse("puremetal.shadersWater")) {
            setPreset(Shaders.Preset.HIGH);
            check("High: waterSsr() true", Shaders.waterSsr());
            setPreset(Shaders.Preset.ULTRA);
            check("Ultra: waterSsr() true (High-only gate)", Shaders.waterSsr());
            setPreset(Shaders.Preset.MEDIUM);
            check("Medium: waterSsr() false", !Shaders.waterSsr());
        }
        // Persistence: old config values, and the ultra round trip.
        check("old config high parses to High", Shaders.parse("high", "test") == Shaders.Preset.HIGH);
        check("ultra parses to Ultra", Shaders.parse("ultra", "test") == Shaders.Preset.ULTRA);
        check("unknown value falls back to Off", Shaders.parse("bogus", "test") == Shaders.Preset.OFF);
        setPreset(Shaders.Preset.ULTRA);
        Shaders.setToggle(Shaders.Toggle.CLOUDS, false);
        int ultraBits = Shaders.bitsFrom(store, Shaders.Preset.ULTRA);
        check("ultra round trip keeps clouds off", !Shaders.onIn(ultraBits, Shaders.Toggle.CLOUDS));
        check("ultra round trip keeps water on", Shaders.onIn(ultraBits, Shaders.Toggle.WATER));
        Properties oldHigh = new Properties();
        oldHigh.setProperty("shaders", "high");
        check("old high config with no toggle keys: water on", Shaders.onIn(Shaders.bitsFrom(oldHigh, Shaders.Preset.HIGH), Shaders.Toggle.WATER));
        allToggles(true);
        setPreset(Shaders.Preset.HIGH);
        setPreset(Shaders.Preset.MEDIUM);

        // 4. Persistence: the saved text, and a reload from it, keep the toggles.
        setPreset(Shaders.Preset.HIGH);
        Shaders.setToggle(Shaders.Toggle.CLOUDS, true);
        Shaders.setToggle(Shaders.Toggle.WATER, false);
        Shaders.setToggle(Shaders.Toggle.GLOW, false);
        check("saved shaders=high", "high".equals(store.getProperty("shaders")));
        check("saved shadersWater=off", "off".equals(store.getProperty("shadersWater")));
        check("saved shadersGlow=off", "off".equals(store.getProperty("shadersGlow")));
        check("saved shadersShadows=on", "on".equals(store.getProperty("shadersShadows")));
        int reloaded = Shaders.bitsFrom(store, Shaders.Preset.HIGH);
        check("reload keeps water off", !Shaders.onIn(reloaded, Shaders.Toggle.WATER));
        check("reload keeps glow off", !Shaders.onIn(reloaded, Shaders.Toggle.GLOW));
        check("reload keeps shadows on", Shaders.onIn(reloaded, Shaders.Toggle.SHADOWS));
        check("reload keeps clouds on", Shaders.onIn(reloaded, Shaders.Toggle.CLOUDS));
        check("missing keys take the preset default", Shaders.onIn(Shaders.bitsFrom(new Properties(), Shaders.Preset.MEDIUM), Shaders.Toggle.WATER));
        check("missing keys on Off are off", !Shaders.onIn(Shaders.bitsFrom(new Properties(), Shaders.Preset.OFF), Shaders.Toggle.WATER));
        // Changing the preset again resets the toggles.
        setPreset(Shaders.Preset.MEDIUM);
        check("preset change resets water to on", Shaders.isOn(Shaders.Toggle.WATER));
        check("Medium change resets glow to off", !Shaders.isOn(Shaders.Toggle.GLOW));
        Properties medium = new Properties();
        medium.setProperty("shaders", "medium");
        check("missing glow key at Medium is off", !Shaders.onIn(Shaders.bitsFrom(medium, Shaders.Preset.MEDIUM), Shaders.Toggle.GLOW));
        medium.setProperty("shadersGlow", "on");
        check("explicit glow on at Medium is kept", Shaders.onIn(Shaders.bitsFrom(medium, Shaders.Preset.MEDIUM), Shaders.Toggle.GLOW));
        medium.setProperty("shadersGlow", "off");
        check("explicit glow off at Medium is kept", !Shaders.onIn(Shaders.bitsFrom(medium, Shaders.Preset.MEDIUM), Shaders.Toggle.GLOW));
        check("Medium glow is clickable (not blocked)", Shaders.blocked(Shaders.Toggle.GLOW, Shaders.Preset.MEDIUM) == Shaders.Blocked.NONE);
        check("preset change saves the reset water", "on".equals(store.getProperty("shadersWater")));

        // 5. Dev flags: a forced flag disables its toggle; otherwise only the upscaler can.
        setPreset(Shaders.Preset.HIGH);
        for (Shaders.Toggle t : Shaders.Toggle.values()) {
            Shaders.Blocked b = Shaders.blocked(t, Shaders.Preset.HIGH);
            if (forcedBy(t)) {
                check("forced flag disables " + t, b == Shaders.Blocked.DEBUG);
            } else if (t == Shaders.Toggle.WATER) {
                check("water blocked METAL while Metal renderer is off", b == Shaders.Blocked.METAL);
            } else {
                check("unforced " + t + " is enabled", b == Shaders.Blocked.NONE);
            }
        }

        // 6. Tooltip lines fit the limit (from the English lang file the mod ships).
        String json = Files.readString(Path.of("src/main/resources/assets/puremetal/lang/en_us.json"), StandardCharsets.UTF_8);
        Pattern entry = Pattern.compile("\"(puremetal\\.options\\.shaders[^\"]*)\": \"((?:[^\"\\\\]|\\\\.)*)\"");
        Matcher m = entry.matcher(json);
        int tooltips = 0;
        while (m.find()) {
            String key = m.group(1);
            if (!key.endsWith("tooltip") && !key.contains(".blocked.")) {
                continue;
            }
            tooltips++;
            String text = m.group(2).replace("\\n", "\n");
            check(key + " has no em or en dash", !text.contains("\u2014") && !text.contains("\u2013"));
            for (String line : text.split("\n", -1)) {
                check(key + " line fits " + MAX_LINE + " chars (" + line.length() + ")", line.length() <= MAX_LINE);
            }
        }
        check("found the shaders tooltips", tooltips >= 8);

        System.out.println("Shader toggles: " + passed + " passed, " + failed + " failed");
        if (failed > 0) {
            System.exit(1);
        }
    }
}
