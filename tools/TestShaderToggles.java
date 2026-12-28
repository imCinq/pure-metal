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
 * Offline test of the Shaders preset toggles (Shader Shadows, Volumetric Clouds, Water Effects, Glow and Light Shafts). Never writes the real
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

    static void allToggles(final boolean on) {
        for (Shaders.Toggle t : Shaders.Toggle.values()) {
            Shaders.setToggle(t, on);
        }
    }

    static int quality(final Shaders.Preset value) {
        Shaders.setPreset(value);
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
            case REFLECTIVE -> flagFalse("puremetal.shadersReflective");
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
            Shaders.setPreset(p);
            boolean ok = true;
            for (Shaders.Toggle t : Shaders.Toggle.values()) {
                ok &= Shaders.isOn(t) == Shaders.presetDefault(p, t);
            }
            check("preset " + p + " sets the toggles to its defaults", ok);
        }
        Shaders.setPreset(Shaders.Preset.MEDIUM);
        check("Medium: Glow defaults off", !Shaders.isOn(Shaders.Toggle.GLOW));
        check("Medium: Shadows, Clouds, Water default on", Shaders.isOn(Shaders.Toggle.SHADOWS) && Shaders.isOn(Shaders.Toggle.CLOUDS)
            && Shaders.isOn(Shaders.Toggle.WATER));
        check("Medium: Reflective Materials off and blocked HIGH", !Shaders.isOn(Shaders.Toggle.REFLECTIVE)
            && Shaders.blocked(Shaders.Toggle.REFLECTIVE, Shaders.Preset.MEDIUM) == Shaders.Blocked.HIGH);
        check("High and Ultra: Reflective Materials default on", Shaders.presetDefault(Shaders.Preset.HIGH, Shaders.Toggle.REFLECTIVE)
            && Shaders.presetDefault(Shaders.Preset.ULTRA, Shaders.Toggle.REFLECTIVE));
        check("High: Glow defaults on", Shaders.presetDefault(Shaders.Preset.HIGH, Shaders.Toggle.GLOW));
        check("Ultra: all default on", Shaders.presetDefault(Shaders.Preset.ULTRA, Shaders.Toggle.GLOW));

        Shaders.setPreset(Shaders.Preset.HIGH);
        Shaders.setPreset(Shaders.Preset.OFF);
        check("preset OFF is saved", "off".equals(store.getProperty("shaders")));

        // 2. Off and Low ignore the toggles.
        for (Shaders.Preset p : new Shaders.Preset[] {Shaders.Preset.OFF, Shaders.Preset.LOW}) {
            Shaders.setPreset(p);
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
        Shaders.setPreset(Shaders.Preset.OFF);
        check("Off: ao() false", !Shaders.ao());
        Shaders.setPreset(Shaders.Preset.LOW);
        check("Low: ao() true regardless of the Shader Shadows toggle", Shaders.ao());
        allToggles(false);
        check("Low: ao() true with the Shader Shadows toggle off", Shaders.ao());

        // 3. Medium: each toggle switches off its own effects and only those (where no dev flag forces them).
        Shaders.setPreset(Shaders.Preset.MEDIUM);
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
                case REFLECTIVE -> check("Medium: reflections() is off whatever the toggle says", !Shaders.reflections());
            }
        }

        // 3b. SSR is High only: it follows Water Effects at High.
        Shaders.setPreset(Shaders.Preset.HIGH);
        allToggles(true);
        check("High: reflections() follows its toggle (on)", Shaders.reflections() != forcedBy(Shaders.Toggle.REFLECTIVE));
        Shaders.setToggle(Shaders.Toggle.REFLECTIVE, false);
        check("High: reflections() follows its toggle (off)", !Shaders.reflections());
        Shaders.setToggle(Shaders.Toggle.REFLECTIVE, true);
        if (!flagFalse("puremetal.shadersWater")) {
            check("High all on: waterSsr() true", Shaders.waterSsr());
            Shaders.setToggle(Shaders.Toggle.WATER, false);
            check("High: WATER off turns off waterSsr()", !Shaders.waterSsr());
            Shaders.setToggle(Shaders.Toggle.WATER, true);
        }

        // 3c. One Apply: the preset reset runs first, then the explicit toggle edits, whatever the setter order.
        Shaders.setPreset(Shaders.Preset.MEDIUM);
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
        Shaders.setPreset(Shaders.Preset.ULTRA);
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
            Shaders.setPreset(Shaders.Preset.HIGH);
            check("High: waterSsr() true", Shaders.waterSsr());
            Shaders.setPreset(Shaders.Preset.ULTRA);
            check("Ultra: waterSsr() true (High-only gate)", Shaders.waterSsr());
            Shaders.setPreset(Shaders.Preset.MEDIUM);
            check("Medium: waterSsr() false", !Shaders.waterSsr());
        }
        // Persistence: old config values, and the ultra round trip.
        check("old config high parses to High", Shaders.parse("high", "test") == Shaders.Preset.HIGH);
        check("ultra parses to Ultra", Shaders.parse("ultra", "test") == Shaders.Preset.ULTRA);
        check("unknown value falls back to Off", Shaders.parse("bogus", "test") == Shaders.Preset.OFF);
        Shaders.setPreset(Shaders.Preset.ULTRA);
        Shaders.setToggle(Shaders.Toggle.CLOUDS, false);
        int ultraBits = Shaders.bitsFrom(store, Shaders.Preset.ULTRA);
        check("ultra round trip keeps clouds off", !Shaders.onIn(ultraBits, Shaders.Toggle.CLOUDS));
        check("ultra round trip keeps water on", Shaders.onIn(ultraBits, Shaders.Toggle.WATER));
        Properties oldHigh = new Properties();
        oldHigh.setProperty("shaders", "high");
        check("old high config with no toggle keys: water on", Shaders.onIn(Shaders.bitsFrom(oldHigh, Shaders.Preset.HIGH), Shaders.Toggle.WATER));
        allToggles(true);
        Shaders.setPreset(Shaders.Preset.HIGH);
        Shaders.setPreset(Shaders.Preset.MEDIUM);

        // 4. Persistence: the saved text, and a reload from it, keep the toggles.
        Shaders.setPreset(Shaders.Preset.HIGH);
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
        Shaders.setPreset(Shaders.Preset.MEDIUM);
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
        Shaders.setPreset(Shaders.Preset.HIGH);
        for (Shaders.Toggle t : Shaders.Toggle.values()) {
            Shaders.Blocked b = Shaders.blocked(t, Shaders.Preset.HIGH);
            if (forcedBy(t)) {
                check("forced flag disables " + t, b == Shaders.Blocked.DEBUG);
            } else if (t == Shaders.Toggle.WATER || t == Shaders.Toggle.REFLECTIVE) {
                check(t + " blocked METAL while Metal renderer is off", b == Shaders.Blocked.METAL);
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

        // 7. Wind Strength replaces both legacy modes and stays editable at zero.
        {
            boolean flag = flagFalse("puremetal.shadersWaving");
            Shaders.metalActive = () -> true;
            Properties saved = new Properties();
            check("default wind", Shaders.waveStrengthFrom(null) == 100 && Shaders.waveStrengthFrom(saved) == 100);
            saved.setProperty("shadersWindStrength", "135");
            for (String mode : new String[] {"leaves", "plants"}) {
                saved.setProperty("shadersWaving", mode);
                check(mode + " keeps strength", Shaders.waveStrengthFrom(saved) == 135);
            }
            saved.setProperty("shadersWaving", " OFF ");
            check("legacy off from preset Off keeps strength", Shaders.waveStrengthFrom(saved) == 135);
            Properties moved = new Properties();
            moved.putAll(saved);
            Shaders.store(moved, Shaders.Preset.HIGH, 0);
            check("preset change from Off settles legacy off", !moved.containsKey("shadersWaving") && Shaders.waveStrengthFrom(moved) == 135);
            saved.setProperty("shaders", "high");
            check("legacy off overrides strength", Shaders.waveStrengthFrom(saved) == 0);
            Shaders.storeWaveStrength(saved, 1);
            check("reenabling clears legacy off", !saved.containsKey("shadersWaving") && Shaders.waveStrengthFrom(saved) == 1);
            check("bounds", Shaders.clampWaveStrength(-1) == 0 && Shaders.clampWaveStrength(201) == 200);
            Shaders.setWaveStrengthPercent(100);
            Shaders.setPreset(Shaders.Preset.OFF);
            check("shaders off suppresses wind", Shaders.waveStrengthScale() == 0 && Shaders.waveStrengthPercent() == 100);
            for (Shaders.Preset p : PRESETS) {
                if (p == Shaders.Preset.OFF) continue;
                Shaders.setPreset(p);
                check("default sway " + p, Shaders.waveStrengthScale() == (flag ? 0f : 1f));
                Shaders.setWaveStrengthPercent(0);
                check("zero disables wind " + p, Shaders.waveStrengthScale() == 0 && Shaders.waveStrengthFrom(store) == 0);
                check("editable at zero " + p, Shaders.waveBlocked() == (flag ? Shaders.Blocked.DEBUG : Shaders.Blocked.NONE));
                Shaders.setWaveStrengthPercent(100);
            }
            Shaders.stageWaveStrength(0);
            Shaders.stagePreset(Shaders.Preset.HIGH);
            Shaders.commitStaged();
            Shaders.setPreset(Shaders.Preset.LOW);
            check("preset changes preserve Off", Shaders.waveStrengthPercent() == 0 && Shaders.waveStrengthFrom(store) == 0);
            Shaders.stageWaveStrength(200);
            Shaders.commitStaged();
            check("Apply restores wind", Shaders.waveStrengthScale() == (flag ? 0f : 2f) && Shaders.waveStrengthFrom(store) == 200);
            // blocked by the renderer
            Shaders.metalActive = () -> false;
            check("no Metal renderer greys it out", Shaders.waveBlocked(Shaders.Preset.HIGH) == (flag ? Shaders.Blocked.DEBUG : Shaders.Blocked.METAL));
            Shaders.metalActive = () -> true;
            check("Off preset reports PRESET whatever else", Shaders.waveBlocked(Shaders.Preset.OFF) == Shaders.Blocked.PRESET);
            // Low is NOT blocked (the four toggles are)
            check("Low: toggles blocked, wind available", Shaders.blocked(Shaders.Toggle.CLOUDS, Shaders.Preset.LOW) == Shaders.Blocked.PRESET
                && Shaders.waveBlocked(Shaders.Preset.LOW) == (flag ? Shaders.Blocked.DEBUG : Shaders.Blocked.NONE));
            Shaders.metalActive = () -> false;
        }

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

        check("colored light defaults to 60", Shaders.readColoredLight(null) == 60);
        for (Shaders.Preset p : Shaders.Preset.values()) {
            check("color requires shadows " + p, !Shaders.coloredLightEnabled(p, false));
            check("color tier " + p, Shaders.coloredLightEnabled(p, true) ==
                (!flagFalse("puremetal.shadersShadows") && (p == Shaders.Preset.HIGH || p == Shaders.Preset.ULTRA)));
        }
        Shaders.stageColoredLight(37);
        Shaders.commitStaged();
        check("color saved on apply", Shaders.readColoredLight(store) == 37);
        Shaders.setColoredLightPercent(-1);
        check("zero disables color", Shaders.coloredLightStrength() == 0 && Shaders.readColoredLight(store) == 0);
        Shaders.setColoredLightPercent(101);
        check("color capped at 100", Shaders.readColoredLight(store) == 100);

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
