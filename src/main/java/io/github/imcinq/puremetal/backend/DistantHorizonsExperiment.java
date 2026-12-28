package io.github.imcinq.puremetal.backend;

import java.io.IOException;
import java.io.InputStream;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.util.Locale;
import io.github.imcinq.puremetal.ModPlatform;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/** Compatibility with DH for Minecraft 26.4 and 26.4.1. On by default; -Dpuremetal.experimentalDistantHorizons=false turns it off. */
public final class DistantHorizonsExperiment {
    public static final String PROPERTY = "puremetal.experimentalDistantHorizons";
    private static final java.util.List<String> TESTED_VERSIONS = java.util.List.of("3.4.1", "3.5.0");
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static final int MAX_CLASS_BYTES = 2 * 1024 * 1024;
    private static final int MAX_CONFIG_BYTES = 4 * 1024 * 1024;
    private static Boolean enabled;
    private static Object nonGlApi;

    private DistantHorizonsExperiment() { }

    /** Only called after DH's renderer is loaded and the active device is Metal. */
    public static synchronized Object nonGlApi() {
        if (nonGlApi == null) {
            try {
                Class<?> type = Class.forName("com.seibel.distanthorizons.api.enums.config.EDhApiRenderingApi");
                nonGlApi = type.getField("VULKAN").get(null);
            } catch (ReflectiveOperationException error) {
                throw new IllegalStateException("Pure Metal: DH experiment could not obtain the non-OpenGL API value", error);
            }
        }
        return nonGlApi;
    }

    /** Why the experiment is on or off, computed once by the preflight. The note is the short F3 text; null means nothing to show. */
    public enum Status {
        OFF(null),
        NOT_INSTALLED(null),
        ACTIVE("DH: on"),
        ACTIVE_UNTESTED("DH: on (untested version)"),
        IRIS("DH: off (Iris)"),
        MODIFIED("DH: off (unsupported build)"),
        ENGINE("DH: off (engine setting)"),
        CONFIG_UNREADABLE("DH: off (config unreadable)"),
        ERROR("DH: off (preflight error)");

        private final String note;

        Status(String note) {
            this.note = note;
        }

        public String note() {
            return note;
        }
    }

    enum EngineState { OK, WRONG_ENGINE, UNREADABLE }

    /** The outcome of reading DH's renderingEngine; value is the configured engine when WRONG_ENGINE, else null. */
    record EngineCheck(EngineState state, String value) { }

    private static Status status;

    /** Short F3 text for the current state, or null when DH is not installed or the flag is off. */
    public static synchronized String debugNote() {
        enabled();
        return status.note();
    }

    /** Shared by the mixin plugin and backend; never loads DH classes during backend selection. */
    public static synchronized boolean enabled() {
        if (enabled != null) return enabled;
        status = preflight();
        return enabled = status == Status.ACTIVE || status == Status.ACTIVE_UNTESTED;
    }

    private static Status preflight() {
        String switchValue = System.getProperty(PROPERTY);
        if (switchValue != null && switchValue.trim().equalsIgnoreCase("false")) return Status.OFF;
        try {
            ModPlatform platform = ModPlatform.get();
            var mod = platform.mod("distanthorizons");
            if (mod.isEmpty()) return Status.NOT_INSTALLED;
            if (platform.isModLoaded("iris")) {
                LOGGER.warn("Pure Metal: Distant Horizons is installed together with Iris, which Pure Metal's DH support does not cover; the game uses its normal graphics backend instead of Metal.");
                return Status.IRIS;
            }
            String version = mod.get().version();
            // Any DH version: its classes must keep what Pure Metal relies on (see DistantHorizonsShape), not match a pinned release.
            var classes = platform.classEntries("distanthorizons", 60_000);
            String refusal = classes.isEmpty() ? "its classes could not be listed"
                : DistantHorizonsShape.refusal(classes.get(), entry -> platform.readEntry("distanthorizons", entry, MAX_CLASS_BYTES).orElse(null));
            if (refusal != null) {
                LOGGER.warn("Pure Metal: Distant Horizons {} cannot run on Metal ({}); the game uses its normal graphics backend instead of Metal.", version, refusal);
                return Status.MODIFIED;
            }
            EngineCheck engine = checkEngine(platform.configDir().resolve("DistantHorizons.toml"));
            if (engine.state() == EngineState.WRONG_ENGINE) {
                LOGGER.warn("Pure Metal: Distant Horizons is set to {} rendering engine, which Pure Metal's DH support cannot use. Set DH's rendering engine to AUTO (renderingEngine in DistantHorizons.toml) and restart; until then the game uses its normal graphics backend instead of Metal.",
                    engine.value() == null ? "an unsupported" : "the " + engine.value());
                return Status.ENGINE;
            }
            if (engine.state() == EngineState.UNREADABLE) {
                LOGGER.warn("Pure Metal: DistantHorizons.toml could not be read or its renderingEngine entry is not understood. Set DH's rendering engine to AUTO and restart; until then the game uses its normal graphics backend instead of Metal.");
                return Status.CONFIG_UNREADABLE;
            }
            if (!TESTED_VERSIONS.contains(version)) {
                LOGGER.warn("Pure Metal: Distant Horizons {} found; it keeps everything Pure Metal's DH support relies on, but the tested versions are {}. The DH path is on.", version, TESTED_VERSIONS);
                return Status.ACTIVE_UNTESTED;
            }
            LOGGER.info("Pure Metal: Distant Horizons path is on (tested DH {}). If Metal is selected, DH sees the Vulkan API label while rendering through Metal.", version);
            return Status.ACTIVE;
        } catch (Exception | LinkageError error) {
            LOGGER.warn("Pure Metal: DH preflight failed; using the normal backend fallback ({})", error.getClass().getSimpleName());
            return Status.ERROR;
        }
    }

    /** DH's saved Anti-Aliasing setting: on unless its config says false (on is DH's own default for a new config). */
    public static boolean antiAliasingOn() {
        try {
            Path config = ModPlatform.get().configDir().resolve("DistantHorizons.toml");
            if (Files.notExists(config)) return true;
            return Files.readAllLines(config, StandardCharsets.UTF_8).stream()
                .map(String::strip)
                .noneMatch(line -> line.matches("enableAntiAliasing\\s*=\\s*false\\b.*"));
        } catch (IOException | UncheckedIOException error) {
            return true;
        }
    }

    /** DH 3.3.4 defaults AUTO to Blaze3D on 26.3. Reject unrecognized or conflicting values. */
    static EngineCheck checkEngine(Path config) {
        try {
            return readEngine(config);
        } catch (IOException | UncheckedIOException error) {
            return new EngineCheck(EngineState.UNREADABLE, null);
        }
    }

    private static EngineCheck readEngine(Path config) throws IOException {
        if (Files.notExists(config, LinkOption.NOFOLLOW_LINKS)) return new EngineCheck(EngineState.OK, null);
        // A symlink could point outside the config folder; the limit is enforced while reading.
        if (!Files.isRegularFile(config, LinkOption.NOFOLLOW_LINKS)) return new EngineCheck(EngineState.UNREADABLE, null);
        byte[] bytes;
        try (InputStream in = Files.newInputStream(config, LinkOption.NOFOLLOW_LINKS)) {
            bytes = in.readNBytes(MAX_CONFIG_BYTES + 1);
        }
        if (bytes.length > MAX_CONFIG_BYTES) return new EngineCheck(EngineState.UNREADABLE, null);
        String content = StandardCharsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(bytes)).toString();
        String found = null;
        for (String line : content.split("\\R")) {
            String text = line.strip();
            if (text.startsWith("#") || text.startsWith("[")) continue;
            int equals = text.indexOf('=');
            if (equals < 0) continue;
            String key = text.substring(0, equals).strip();
            int dot = key.lastIndexOf('.');
            if (dot >= 0) key = key.substring(dot + 1).strip();
            if (key.length() >= 2 && ((key.startsWith("\"") && key.endsWith("\""))
                    || (key.startsWith("'") && key.endsWith("'")))) key = key.substring(1, key.length() - 1);
            if (!key.equals("renderingEngine")) continue;
            String value = text.substring(equals + 1).strip();
            int comment = value.indexOf('#');
            if (comment >= 0) value = value.substring(0, comment).strip();
            if (value.length() < 2 || !((value.startsWith("\"") && value.endsWith("\""))
                    || (value.startsWith("'") && value.endsWith("'")))) return new EngineCheck(EngineState.UNREADABLE, null);
            value = value.substring(1, value.length() - 1).toUpperCase(Locale.ROOT);
            // Only a plain engine name is kept for the log; anything else is reported without its text.
            if (!value.equals("AUTO") && !value.equals("BLAZE_3D"))
                return new EngineCheck(EngineState.WRONG_ENGINE, value.matches("[A-Z0-9_]{1,32}") ? value : null);
            if (found != null && !found.equals(value)) return new EngineCheck(EngineState.UNREADABLE, null);
            found = value;
        }
        return new EngineCheck(EngineState.OK, null);
    }
}
