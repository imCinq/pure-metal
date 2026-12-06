package io.github.imcinq.puremetal.bench;

import com.google.gson.GsonBuilder;
import com.mojang.logging.LogUtils;
import io.github.imcinq.puremetal.backend.EncodeProfile;
import io.github.imcinq.puremetal.scale.ScaleConfig;
import io.github.imcinq.puremetal.visual.Shaders;
import io.github.imcinq.puremetal.visual.Shaders.Preset;
import io.github.imcinq.puremetal.visual.Shaders.Toggle;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.TreeMap;
import net.minecraft.client.CameraType;
import net.minecraft.client.CloudStatus;
import net.minecraft.client.GraphicsPreset;
import net.minecraft.client.InactivityFpsLimit;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.screens.AccessibilityOnboardingScreen;
import net.minecraft.client.gui.screens.TitleScreen;
import net.minecraft.world.Difficulty;
import net.minecraft.world.level.GameType;
import net.minecraft.world.level.LevelSettings;
import net.minecraft.world.level.WorldDataConfiguration;
import net.minecraft.world.level.levelgen.WorldOptions;
import net.minecraft.world.level.levelgen.presets.WorldPresets;
import org.slf4j.Logger;

/** Automated GPU benchmark. Loom gives it its own game directory, settings, and newly generated world. */
public final class ShaderCostBench {
    public static final boolean ENABLED = Boolean.getBoolean("puremetal.bench.shaders");
    private static final Logger LOGGER = LogUtils.getLogger();
    private static final long SEED = -4585436526842142596L;
    private static final int WIDTH = 2940, HEIGHT = 1846, DISTANCE = 12;
    private static final double X = 67.7, Y = 73.0, Z = 16.9;
    private static final float YAW = 0.0f, PITCH = 8.0f;
    private static final String WORLD = "shader-cost-lake";
    private static final int PREWARM_SECONDS = 30, SETTLE_SECONDS = 3, RECORD_SECONDS = 8;
    private static final int SETTLE_FRAMES = 45;
    public static final double ANIMATION_SECONDS = 37.0;
    private static final long SECOND = 1_000_000_000L;

    private enum Phase { TITLE, JOIN, PREWARM, SETTLE, RECORD, DRAIN, DONE }

    private record Scene(String name, int time) {}
    private record Config(String name, Preset preset, boolean all, Toggle disabled, int probe) {
        Config(final String name, final Preset preset, final boolean all, final Toggle disabled) { this(name, preset, all, disabled, 0); }
    }
    private record Slice(int repeat, Scene scene, Config config) {}
    private record Stats(int samples, double medianMs, double p95Ms, double maxMs) {}
    private record Trial(int repeat, String scene, String config, Map<String, Stats> passes) {}
    private record Setup(String gpu, String api, int width, int height, String seed, double x, double y, double z, float yaw,
                         float pitch, int goldenTime, int noonTime, int renderDistance, int settleSeconds, int settleFrames, int recordSeconds, double animationSeconds) {}
    private record Result(int schema, Setup setup, List<Trial> trials) {}

    private static final Scene GOLDEN = new Scene("golden", 11902);
    private static final Scene NOON = new Scene("noon", 6000);
    private static final List<Slice> SLICES = ENABLED ? slices() : List.of();
    private static final List<Trial> trials = new ArrayList<>();
    private static final Map<String, List<Long>> samples = new TreeMap<>();

    private static Phase phase = Phase.TITLE;
    private static long phaseStart, lastDrain;
    private static int sliceIndex, settleFrames;
    private static Path directory;
    private static Setup setup;

    private ShaderCostBench() {}

    private static List<Slice> slices() {
        if (Boolean.getBoolean("puremetal.bench.ssrProbe")) {
            // short run: Ultra at the golden lake, the water SSR cost probes, forward then reversed
            List<Config> probes = List.of(
                new Config("Ultra (SSR normal)", Preset.ULTRA, false, null, 0),
                new Config("Ultra (SSR 64 blocks)", Preset.ULTRA, false, null, 1),
                new Config("Ultra (SSR 48 steps)", Preset.ULTRA, false, null, 2),
                new Config("Ultra (SSR 3 bisection)", Preset.ULTRA, false, null, 3),
                new Config("Ultra (SSR no march)", Preset.ULTRA, false, null, 4));
            List<Slice> out = new ArrayList<>();
            for (Config c : probes) out.add(new Slice(1, GOLDEN, c));
            for (int i = probes.size() - 1; i >= 0; i--) out.add(new Slice(2, GOLDEN, probes.get(i)));
            return List.copyOf(out);
        }
        List<Config> configs = List.of(
            new Config("Off", Preset.OFF, false, null),
            new Config("Medium (defaults)", Preset.MEDIUM, false, null),
            new Config("Medium (all on)", Preset.MEDIUM, true, null),
            new Config("Medium (Shadows off)", Preset.MEDIUM, true, Toggle.SHADOWS),
            new Config("High", Preset.HIGH, false, null),
            new Config("Medium (Clouds off)", Preset.MEDIUM, true, Toggle.CLOUDS),
            new Config("Ultra", Preset.ULTRA, false, null),
            new Config("Medium (Water off)", Preset.MEDIUM, true, Toggle.WATER),
            new Config("Low", Preset.LOW, false, null),
            new Config("Medium (Glow off)", Preset.MEDIUM, true, Toggle.GLOW)
        );
        List<Slice> slices = new ArrayList<>();
        for (Scene scene : List.of(GOLDEN, NOON)) {
            for (Config config : configs) slices.add(new Slice(1, scene, config));
        }
        // Reverse both condition and lighting order for the second repeat to balance warm-up and thermal drift.
        for (Scene scene : List.of(NOON, GOLDEN)) {
            for (int i = configs.size() - 2; i >= 0; i--) slices.add(new Slice(2, scene, configs.get(i)));
            slices.add(new Slice(2, scene, configs.getLast()));
        }
        return List.copyOf(slices);
    }

    public static void frame(final Minecraft minecraft) {
        try {
            advance(minecraft, System.nanoTime());
        } catch (IOException | RuntimeException error) {
            Phase failed = phase;
            phase = Phase.DONE;
            if (failed == Phase.RECORD || failed == Phase.DRAIN) EncodeProfile.shaderBenchCapture(false);
            LOGGER.error("SHADER-BENCH invalid: {}", error instanceof IOException ? "could not write the result" : error.getMessage());
            minecraft.stop();
        }
    }

    private static void advance(final Minecraft minecraft, final long now) throws IOException {
        if (phase == Phase.DONE) return;
        if (phase == Phase.TITLE) {
            if (minecraft.isGameLoadFinished() && minecraft.gui.overlay() == null
                && (minecraft.gui.screen() instanceof TitleScreen || minecraft.gui.screen() instanceof AccessibilityOnboardingScreen)) {
                open(minecraft, now);
            }
            return;
        }
        if (phase == Phase.JOIN) {
            if (minecraft.player != null && minecraft.gui.screen() == null && minecraft.gui.overlay() == null
                && !minecraft.isPaused() && minecraft.getWindow().isFocused()) {
                configure(minecraft, now);
            } else if (now - phaseStart > 240 * SECOND) {
                throw new IllegalStateException("Timed out joining the benchmark world with the window focused");
            }
            return;
        }
        verifyWindow(minecraft);
        String failure = UserBench.pollSetup();
        if (failure != null) throw new IllegalStateException("The benchmark world setup was rejected");
        Slice slice = SLICES.get(sliceIndex);
        long elapsed = now - phaseStart;
        switch (phase) {
            case PREWARM -> {
                if (elapsed < PREWARM_SECONDS * SECOND || UserBench.setupPending()) return;
                if (!sceneReady(minecraft)) {
                    if (elapsed > 180 * SECOND) throw new IllegalStateException("The benchmark lake chunks did not finish loading");
                    return;
                }
                beginSlice(minecraft, slice, null, now);
            }
            case SETTLE -> {
                settleFrames++;
                if (elapsed < SETTLE_SECONDS * SECOND || settleFrames < SETTLE_FRAMES || UserBench.setupPending()) return;
                verifyScene(minecraft, slice);
                samples.clear();
                if (!EncodeProfile.shaderBenchCapture(true)) throw new IllegalStateException("Could not arm GPU pass timing");
                enter(Phase.RECORD, now);
            }
            case RECORD -> {
                verifyScene(minecraft, slice);
                if (elapsed >= RECORD_SECONDS * SECOND) {
                    EncodeProfile.shaderBenchCapture(false);
                    enter(Phase.DRAIN, now);
                }
                if (now - lastDrain >= 50_000_000L) {
                    drain();
                    lastDrain = now;
                }
            }
            case DRAIN -> {
                if (!drain()) {
                    if (elapsed > 10 * SECOND) throw new IllegalStateException("GPU timing callbacks did not finish");
                    return;
                }
                finishSlice(slice);
                if (++sliceIndex == SLICES.size()) {
                    publish();
                    enter(Phase.DONE, now);
                    LOGGER.info("SHADER-BENCH complete: shader-cost.json and shader-cost.md");
                    minecraft.stop();
                } else {
                    beginSlice(minecraft, SLICES.get(sliceIndex), slice.scene(), now);
                }
            }
            default -> throw new IllegalStateException("Unexpected benchmark state");
        }
    }

    private static void open(final Minecraft minecraft, final long now) {
        String run = System.getProperty("puremetal.bench.shaders.run", "");
        Path gameDir = minecraft.gameDirectory.toPath().toAbsolutePath().normalize();
        if (!run.matches("[A-Za-z0-9][A-Za-z0-9_-]{0,47}") || !gameDir.endsWith(Path.of("build", "shader-bench", run))) {
            throw new IllegalStateException("Use Loom with -PshaderBenchRun to isolate the benchmark settings and world");
        }
        if (Files.exists(gameDir.resolve("shader-cost.json")) || minecraft.getLevelSource().levelExists(WORLD)) {
            throw new IllegalStateException("Use a fresh -PshaderBenchRun identifier");
        }
        if (!PassTiming.ENABLED || Bench.SECONDS > 0) throw new IllegalStateException("Use -PpassTiming without the legacy bench");
        boolean shaderOverride = System.getProperties().stringPropertyNames().stream()
            .anyMatch(key -> key.startsWith("puremetal.shaders"));
        if (shaderOverride) throw new IllegalStateException("Remove the Shaders overrides and isolation flags for this run");
        // Sodium forces exclusive fullscreen on a fresh game directory; the bench measures in normal (non-exclusive) fullscreen.
        minecraft.options.exclusiveFullscreen().set(false);
        minecraft.options.fullscreen().set(true);
        minecraft.getWindow().setExclusiveFullscreen(false);
        minecraft.getWindow().setFullscreen(true);
        minecraft.getWindow().updateFullscreenIfChanged();
        directory = gameDir;
        Shaders.setBenchPreset(Preset.OFF, false, null);
        enter(Phase.JOIN, now);
        LevelSettings level = new LevelSettings("Shader Cost Lake", GameType.SPECTATOR,
            new LevelSettings.DifficultySettings(Difficulty.PEACEFUL, false, false), true, WorldDataConfiguration.DEFAULT);
        minecraft.createWorldOpenFlows().createFreshLevel(WORLD, level, new WorldOptions(SEED, true, false),
            WorldPresets::createNormalWorldDimensions, new TitleScreen());
    }

    private static void configure(final Minecraft minecraft, final long now) {
        String gpu = EncodeProfile.shaderBenchGpu();
        if (gpu == null) throw new IllegalStateException("The Pure Metal backend is required");
        verifyWindow(minecraft);
        var options = minecraft.options;
        options.graphicsPreset().set(GraphicsPreset.FANCY);
        options.framerateLimit().set(260);
        options.inactivityFpsLimit().set(InactivityFpsLimit.MINIMIZED);
        options.enableVsync().set(false);
        options.pauseOnLostFocus = false;
        options.renderDistance().set(DISTANCE);
        options.simulationDistance().set(5);
        options.cloudStatus().set(CloudStatus.FANCY);
        options.fov().set(70);
        options.setCameraType(CameraType.FIRST_PERSON);
        options.broadcastOptions();
        ScaleConfig.setScaleTransient(100);
        if (!minecraft.gui.hud.isHidden()) minecraft.gui.hud.toggle();
        setup = new Setup(gpu, EncodeProfile.metal4Active() ? "Metal 4" : "Metal 3", WIDTH, HEIGHT,
            Long.toString(SEED), X, Y, Z, YAW, PITCH, GOLDEN.time(), NOON.time(), DISTANCE,
            SETTLE_SECONDS, SETTLE_FRAMES, RECORD_SECONDS, ANIMATION_SECONDS);
        UserBench.runSetup(minecraft, "gamerule advance_time false;gamerule advance_weather false;gamerule spawn_mobs false;"
            + "gamerule random_tick_speed 0;weather clear;time set " + GOLDEN.time() + ";tp @s " + X + " " + Y + " " + Z + " " + YAW + " " + PITCH);
        enter(Phase.PREWARM, now);
    }

    private static void verifyWindow(final Minecraft minecraft) {
        var window = minecraft.getWindow();
        if (window.isIconified() || !window.isFocused() || minecraft.gui.screen() != null || minecraft.isPaused() || minecraft.player == null) {
            throw new IllegalStateException("The game lost focus, paused, or left the benchmark world");
        }
        if (window.isExclusiveFullscreen() || window.getWidth() != WIDTH || window.getHeight() != HEIGHT) {
            throw new IllegalStateException("Need a focused, non-exclusive " + WIDTH + "x" + HEIGHT + " framebuffer, got "
                + window.getWidth() + "x" + window.getHeight());
        }
    }

    private static boolean sceneReady(final Minecraft minecraft) {
        var level = minecraft.level;
        if (level == null || minecraft.options.getEffectiveRenderDistance() != DISTANCE || level.getRainLevel(1.0f) > 0.0f) return false;
        // The camera is at chunk (4,1), and the opposite shore is about seven chunks south.
        for (int z = 1; z <= 9; z++) {
            for (int x = 2; x <= 6; x++) {
                if (!level.hasChunk(x, z)) return false;
            }
        }
        return true;
    }

    private static void verifyScene(final Minecraft minecraft, final Slice slice) {
        var player = minecraft.player;
        var target = minecraft.gameRenderer.mainRenderTarget();
        if (minecraft.getFramerateLimitTracker().getFramerateLimit() < 260 || minecraft.options.enableVsync().get()
            || ScaleConfig.scale() != 100 || target.width != WIDTH || target.height != HEIGHT) {
            throw new IllegalStateException("Render size, frame cap, or VSync changed");
        }
        if (player == null || !sceneReady(minecraft) || !player.isSpectator() || minecraft.getCameraEntity() != player
            || !minecraft.options.getCameraType().isFirstPerson()
            || Math.abs(player.getX() - X) > 0.01 || Math.abs(player.getY() - Y) > 0.01 || Math.abs(player.getZ() - Z) > 0.01
            || Math.abs(player.getYRot() - YAW) > 0.01 || Math.abs(player.getXRot() - PITCH) > 0.01) {
            throw new IllegalStateException("The fixed camera, chunk coverage, or weather changed");
        }
        var level = minecraft.level;
        var clock = level.registryAccess().lookupOrThrow(net.minecraft.core.registries.Registries.WORLD_CLOCK)
            .getOrThrow(net.minecraft.world.clock.WorldClocks.OVERWORLD);
        if (Math.floorMod(level.clockManager().getInstance(clock).totalTicks(), 24000L) != slice.scene().time()) {
            throw new IllegalStateException("The benchmark time did not match the scene");
        }
    }

    private static void beginSlice(final Minecraft minecraft, final Slice slice, final Scene previous, final long now) {
        if (!slice.scene().equals(previous)) UserBench.runSetup(minecraft, "time set " + slice.scene().time());
        Config config = slice.config();
        Shaders.setBenchPreset(config.preset(), config.all(), config.disabled());
        io.github.imcinq.puremetal.visual.WaterModel.ssrProbe = config.probe();
        LOGGER.info("SHADER-BENCH slice {}/{} repeat={} {} {}", sliceIndex + 1, SLICES.size(), slice.repeat(), slice.scene().name(), config.name());
        settleFrames = 0;
        enter(Phase.SETTLE, now);
    }

    private static void enter(final Phase next, final long now) {
        phase = next;
        phaseStart = now;
    }

    private static boolean drain() {
        String[] rows = EncodeProfile.drainShaderBench().split("\n");
        for (int i = 1; i < rows.length; i++) {
            int tab = rows[i].indexOf('\t');
            String label = rows[i].substring(0, tab);
            samples.computeIfAbsent(label, unused -> new ArrayList<>()).add(Long.parseLong(rows[i].substring(tab + 1)));
        }
        return Integer.parseInt(rows[0]) == 0;
    }

    private static void finishSlice(final Slice slice) {
        Map<String, Stats> passes = new TreeMap<>();
        samples.forEach((label, values) -> passes.put(label, summarize(values)));
        Stats frame = passes.get("Frame GPU");
        Stats shader = passes.get("Shaders total");
        if (frame == null || shader == null || frame.samples() < 30 || frame.samples() != shader.samples() || passes.containsKey("(more passes)")) {
            throw new IllegalStateException("Incomplete GPU coverage for " + slice.config().name());
        }
        if (slice.config().preset() == Preset.OFF ? shader.maxMs() != 0.0 : shader.medianMs() <= 0.0) {
            throw new IllegalStateException("Unexpected Shaders timing for " + slice.config().name());
        }
        if (Shaders.water()) requirePass(passes, frame, "Pure Metal water resolve");
        if (Shaders.clouds()) requirePass(passes, frame, "Pure Metal clouds");
        if (Shaders.shadows()) requirePass(passes, frame, "Pure Metal sun trace");
        if (Shaders.haze()) requirePass(passes, frame, "Pure Metal haze");
        trials.add(new Trial(slice.repeat(), slice.scene().name(), slice.config().name(), passes));
    }

    private static void requirePass(final Map<String, Stats> passes, final Stats frame, final String label) {
        Stats pass = passes.get(label);
        if (pass == null || pass.samples() < frame.samples() * 0.95) {
            throw new IllegalStateException(label + " did not provide enough GPU samples in the lake scene");
        }
    }

    private static Stats summarize(final List<Long> values) {
        values.sort(Comparator.naturalOrder());
        int n = values.size();
        double median = (values.get((n - 1) / 2) + values.get(n / 2)) / 2e6;
        return new Stats(n, median, values.get((int)Math.ceil(n * 0.95) - 1) / 1e6, values.getLast() / 1e6);
    }

    private static void publish() throws IOException {
        StringBuilder markdown = new StringBuilder("# Shader cost benchmark\n\n");
        markdown.append(setup.gpu()).append(", ").append(setup.api()).append(", ").append(WIDTH).append(" x ").append(HEIGHT)
            .append(", 100% render scale, split pass timing. Times are milliseconds.\n\n");
        markdown.append("| Scene | Config | Repeat | GPU timing | Samples | Median | p95 | Max |\n")
            .append("| --- | --- | --- | --- | ---: | ---: | ---: | ---: |\n");
        for (Trial trial : trials) {
            trial.passes().forEach((label, stats) -> markdown.append(String.format(Locale.ROOT,
                "| %s | %s | %d | %s | %d | %.4f | %.4f | %.4f |%n", trial.scene(), trial.config(), trial.repeat(),
                label, stats.samples(), stats.medianMs(), stats.p95Ms(), stats.maxMs())));
        }
        Files.writeString(directory.resolve("shader-cost.md"), markdown);
        Path temporary = directory.resolve("shader-cost.json.tmp");
        Files.writeString(temporary, new GsonBuilder().setPrettyPrinting().create().toJson(new Result(1, setup, trials)) + "\n");
        Files.move(temporary, directory.resolve("shader-cost.json"), StandardCopyOption.ATOMIC_MOVE);
    }
}
