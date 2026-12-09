package io.github.imcinq.puremetal.visual;

import io.github.imcinq.puremetal.scale.ShaderToggleShape;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Map;
import java.util.Properties;
import java.util.jar.JarEntry;
import java.util.jar.JarFile;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.tree.ClassNode;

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

    /** Reads one class from the Sodium jar; {@code dropMethod} removes that method from Config (to test a refusal). */
    static ClassNode readFromJar(final String jar, final String internal, final String dropMethod) {
        try (JarFile file = new JarFile(jar)) {
            JarEntry entry = file.getJarEntry(internal + ".class");
            if (entry == null) {
                return null;
            }
            ClassNode node = new ClassNode();
            new ClassReader(file.getInputStream(entry).readAllBytes()).accept(node, 0);
            if (dropMethod != null && ShaderToggleShape.CONFIG.equals(internal)) {
                node.methods.removeIf(m -> dropMethod.equals(m.name));
            }
            return node;
        } catch (IOException e) {
            throw new UncheckedIOException(e);
        }
    }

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

        // 7. Sodium page: picking a preset plans the toggle values; blocked toggles are left out (they keep their value).
        Shaders.metalActive = () -> true;
        Map<Shaders.Toggle, Boolean> mediumPlan = Shaders.presetPlan(Shaders.Preset.MEDIUM);
        check("Medium plan: Glow off", Boolean.FALSE.equals(mediumPlan.get(Shaders.Toggle.GLOW)));
        boolean waterPlanned = !flagFalse("puremetal.shadersWater");
        check("Medium plan: Shadows and Clouds on", Boolean.TRUE.equals(mediumPlan.get(Shaders.Toggle.SHADOWS))
            && Boolean.TRUE.equals(mediumPlan.get(Shaders.Toggle.CLOUDS)));
        check("Medium plan: Water on unless a dev flag blocks it", waterPlanned
            ? Boolean.TRUE.equals(mediumPlan.get(Shaders.Toggle.WATER)) : !mediumPlan.containsKey(Shaders.Toggle.WATER));
        check("Medium plan covers every unblocked toggle", mediumPlan.size() == (waterPlanned ? 4 : 3));
        check("High plan: Glow on", Boolean.TRUE.equals(Shaders.presetPlan(Shaders.Preset.HIGH).get(Shaders.Toggle.GLOW)));
        check("Off plan is empty (preset blocks every toggle)", Shaders.presetPlan(Shaders.Preset.OFF).isEmpty());
        check("Low plan is empty (preset blocks every toggle)", Shaders.presetPlan(Shaders.Preset.LOW).isEmpty());
        Shaders.metalActive = () -> false;
        check("Medium with Metal off: Water is blocked, not planned", !Shaders.presetPlan(Shaders.Preset.MEDIUM).containsKey(Shaders.Toggle.WATER));
        Shaders.metalActive = () -> true;
        // Apply with a preset pick and a later manual flip: the preset reset runs first, the flip wins.
        Shaders.stagePreset(Shaders.Preset.MEDIUM);
        Shaders.stageToggle(Shaders.Toggle.GLOW, true);
        Shaders.commitStaged();
        check("Apply: preset Medium, then the manual Glow on wins", Shaders.isOn(Shaders.Toggle.GLOW));

        // 7. Waving Leaves: Off / Leaves / Leaves + Plants, default Leaves + Plants from Low up, greyed out with Shaders Off, persists, a preset pick resets it.
        {
            boolean flag = flagFalse("puremetal.shadersWaving");
            Shaders.metalActive = () -> true;
            for (Shaders.Preset p : new Shaders.Preset[] {Shaders.Preset.LOW, Shaders.Preset.MEDIUM, Shaders.Preset.HIGH, Shaders.Preset.ULTRA}) {
                check("waveDefault " + p + " is Leaves + Plants", Shaders.waveDefault(p) == Shaders.Wave.PLANTS);
            }
            check("waveDefault Off is Off", Shaders.waveDefault(Shaders.Preset.OFF) == Shaders.Wave.OFF);
            setPreset(Shaders.Preset.OFF);
            check("Off: Waving Leaves is greyed out (preset)", Shaders.waveBlocked() == Shaders.Blocked.PRESET);
            check("Off: waveMode is Off", Shaders.waveMode() == Shaders.Wave.OFF);
            Shaders.setWave(Shaders.Wave.PLANTS);
            check("Off: even a stored Leaves + Plants gives waveMode Off (no patch, no cost)", Shaders.waveMode() == Shaders.Wave.OFF);
            for (Shaders.Preset p : new Shaders.Preset[] {Shaders.Preset.LOW, Shaders.Preset.MEDIUM, Shaders.Preset.HIGH, Shaders.Preset.ULTRA}) {
                setPreset(Shaders.Preset.OFF);
                setPreset(p);
                check("preset " + p + " sets Waving Leaves to Leaves + Plants", Shaders.wave() == Shaders.Wave.PLANTS);
                check("preset " + p + " saves shadersWaving=plants", "plants".equals(store.getProperty("shadersWaving")));
                check("preset " + p + ": not greyed out", Shaders.waveBlocked() == (flag ? Shaders.Blocked.DEBUG : Shaders.Blocked.NONE));
                check("preset " + p + ": waveMode follows the value", Shaders.waveMode() == (flag ? Shaders.Wave.OFF : Shaders.Wave.PLANTS));
            }
            setPreset(Shaders.Preset.LOW);
            Shaders.setWave(Shaders.Wave.LEAVES);
            check("the player can change it", Shaders.wave() == Shaders.Wave.LEAVES && "leaves".equals(store.getProperty("shadersWaving")));
            check("a Low toggle save keeps the wave key", Shaders.wave() == Shaders.Wave.LEAVES);
            allToggles(true);
            check("toggle saves leave the wave alone", Shaders.wave() == Shaders.Wave.LEAVES && "leaves".equals(store.getProperty("shadersWaving")));
            setPreset(Shaders.Preset.LOW);
            check("choosing the same preset keeps the player's value", Shaders.wave() == Shaders.Wave.LEAVES);
            setPreset(Shaders.Preset.MEDIUM);
            check("choosing another preset resets it", Shaders.wave() == Shaders.Wave.PLANTS && "plants".equals(store.getProperty("shadersWaving")));
            Shaders.setWave(Shaders.Wave.OFF);
            check("Off value gives waveMode Off", Shaders.waveMode() == Shaders.Wave.OFF && Shaders.wave() == Shaders.Wave.OFF);
            // persistence: read back
            Properties saved = new Properties();
            saved.setProperty("shadersWaving", "leaves");
            check("read back leaves", Shaders.waveFrom(saved, Shaders.Preset.HIGH) == Shaders.Wave.LEAVES);
            saved.setProperty("shadersWaving", " Off ");
            check("read back off (trim, case)", Shaders.waveFrom(saved, Shaders.Preset.HIGH) == Shaders.Wave.OFF);
            saved.setProperty("shadersWaving", "garbage");
            check("a bad value takes the preset default", Shaders.waveFrom(saved, Shaders.Preset.HIGH) == Shaders.Wave.PLANTS);
            check("a missing key takes the preset default", Shaders.waveFrom(new Properties(), Shaders.Preset.LOW) == Shaders.Wave.PLANTS
                && Shaders.waveFrom(null, Shaders.Preset.OFF) == Shaders.Wave.OFF);
            // Apply staging: the preset reset runs first, an explicit wave edit wins; a wave edit alone keeps the preset.
            setPreset(Shaders.Preset.MEDIUM);
            Shaders.setWave(Shaders.Wave.PLANTS);
            Shaders.stageWave(Shaders.Wave.LEAVES);
            Shaders.stagePreset(Shaders.Preset.HIGH);
            Shaders.commitStaged();
            check("one Apply: preset High, then the explicit Leaves wins", Shaders.preset() == Shaders.Preset.HIGH && Shaders.wave() == Shaders.Wave.LEAVES);
            Shaders.stagePreset(Shaders.Preset.ULTRA);
            Shaders.commitStaged();
            check("one Apply with a preset only resets the wave", Shaders.wave() == Shaders.Wave.PLANTS);
            Shaders.stageWave(Shaders.Wave.OFF);
            Shaders.commitStaged();
            check("a wave edit alone keeps the preset", Shaders.preset() == Shaders.Preset.ULTRA && Shaders.wave() == Shaders.Wave.OFF);
            // blocked by the renderer
            Shaders.metalActive = () -> false;
            check("no Metal renderer greys it out", Shaders.waveBlocked(Shaders.Preset.HIGH) == (flag ? Shaders.Blocked.DEBUG : Shaders.Blocked.METAL));
            Shaders.metalActive = () -> true;
            check("Off preset reports PRESET whatever else", Shaders.waveBlocked(Shaders.Preset.OFF) == Shaders.Blocked.PRESET);
            // Low is NOT blocked (the four toggles are)
            check("Low: toggles blocked, Waving Leaves not", Shaders.blocked(Shaders.Toggle.CLOUDS, Shaders.Preset.LOW) == Shaders.Blocked.PRESET
                && Shaders.waveBlocked(Shaders.Preset.LOW) == (flag ? Shaders.Blocked.DEBUG : Shaders.Blocked.NONE));
            Shaders.metalActive = () -> false;
        }

        // 9. Shader Style: Vibrant Visuals runs at every preset (the menus hide the preset), turns Pure Metal's own effects off and greys out the toggles.
        Shaders.metalActive = () -> true;
        setPreset(Shaders.Preset.HIGH);
        Shaders.setStyle(Shaders.Style.VIBRANT_VISUALS);
        check("style is saved", "vibrant_visuals".equals(store.getProperty("shadersStyle")));
        check("Vibrant Visuals at High runs", Shaders.vibrantVisuals());
        check("Vibrant Visuals: no own effects", !Shaders.shadows() && !Shaders.sky() && !Shaders.grading() && !Shaders.clouds() && !Shaders.water()
            && !Shaders.ao() && !Shaders.bloom() && Shaders.quality() == 0 && Shaders.waveMode() == Shaders.Wave.OFF);
        check("Vibrant Visuals: toggles and Waving Leaves greyed out (style)", Shaders.blocked(Shaders.Toggle.SHADOWS) == Shaders.Blocked.STYLE
            && Shaders.waveBlocked() == Shaders.Blocked.STYLE);
        setPreset(Shaders.Preset.OFF);
        check("Vibrant Visuals runs with the preset Off too", Shaders.vibrantVisuals() && !Shaders.sky());
        setPreset(Shaders.Preset.HIGH);
        Shaders.stageStyle(Shaders.Style.PURE_METAL);
        Shaders.commitStaged();
        check("back to Pure Metal: own effects at High again", !Shaders.vibrantVisuals() && Shaders.sky() && Shaders.quality() == 2
            && "pure_metal".equals(store.getProperty("shadersStyle")));
        check("style read from the settings file", Shaders.styleFrom(store) == Shaders.Style.PURE_METAL && Shaders.styleFrom(null) == Shaders.Style.PURE_METAL);
        Shaders.metalActive = () -> false;

        // 8. Sodium shape check for the optional page mixins, against the real Sodium jar (set -Dpuremetal.test.sodiumJar=PATH, with ASM on the classpath).
        String sodiumJar = System.getProperty("puremetal.test.sodiumJar");
        if (sodiumJar == null) {
            System.out.println("skipped the Sodium shape check (no -Dpuremetal.test.sodiumJar)");
        } else {
            check("real Sodium jar passes the page shape check", ShaderToggleShape.refusal(n -> readFromJar(sodiumJar, n, null)) == null);
            check("a Config without applyAllOptions is refused",
                ShaderToggleShape.refusal(n -> readFromJar(sodiumJar, n, "applyAllOptions")) != null);
            check("a missing Option class is refused",
                ShaderToggleShape.refusal(n -> ShaderToggleShape.OPTION.equals(n) ? null : readFromJar(sodiumJar, n, null)) != null);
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
