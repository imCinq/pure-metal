package io.github.imcinq.puremetal.backend;

import io.github.imcinq.puremetal.ModPlatform;
import io.github.imcinq.puremetal.Redact;
import java.io.IOException;
import java.io.InputStream;
import java.io.Reader;
import java.io.StringReader;
import java.io.Writer;
import java.nio.charset.StandardCharsets;
import java.nio.file.AtomicMoveNotSupportedException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.Optional;
import java.util.Properties;
import java.util.Set;
import java.util.function.Function;
import org.jspecify.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Remembers which mod made Metal turn off, so both settings screens can say so. Two sources write the record into
 * config/puremetal-metal-off.properties: the start-up check ("preflight": a known OpenGL mod is installed, so Metal is off
 * this launch) and the post-crash attribution ("crash": the previous Metal session crashed in a direct OpenGL call
 * that maps to exactly one mod). Only mod ids and display names are stored, never paths. A record is shown only while that
 * very mod, in that very version, is still loaded; otherwise it is dropped. A crash record is dropped after the player has
 * been shown it once. This class never throws and never blocks startup.
 */
public final class MetalOffNote {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static final String FILE_NAME = "puremetal-metal-off.properties";
    private static final String VERSION = "1";
    private static final String PREFLIGHT = "preflight";
    private static final String CRASH = "crash";
    private static final int MAX_BYTES = 2048;
    private static final int MAX_NAME_CHARS = 64;
    /** Never blamed: Pure Metal itself, Minecraft and the loaders. */
    private static final Set<String> NEVER = Set.of(
        "minecraft", "java", "fabricloader", "fabric-loader", "neoforge", "forge", "fml", "mixin", "mixinextras", "puremetal"
    );

    private static boolean loaded;
    private static @Nullable Culprit cached;
    private static boolean warned;

    private MetalOffNote() {
    }

    /** What the mod does that made Metal turn off. */
    public enum Reason {
        OPENGL("opengl"),
        INCOMPATIBLE("incompatible");

        private final String id;

        Reason(final String id) {
            this.id = id;
        }

        public String id() {
            return this.id;
        }

        static @Nullable Reason of(final @Nullable String id) {
            for (Reason r : values()) {
                if (r.id.equals(id)) {
                    return r;
                }
            }
            return null;
        }
    }

    public record Culprit(String modId, String modName, String modVersion, Reason reason) {
    }

    /** Records the mod named by a post-crash attribution, only when Metal is confirmed to have been the active backend. */
    public static void recordCrash(final DirectGlCrashAttribution.Attribution attribution) {
        try {
            if (!attribution.confirmedMetal() || attribution.modId() == null) {
                return;
            }
            ModPlatform platform = ModPlatform.get();
            write(file(platform), CRASH, attribution.modId(), attribution.modName(), Reason.OPENGL, platform::mod);
        } catch (Throwable t) {
            warnOnce(t);
        }
    }

    /** Records a mod that makes Metal refuse to start on this launch. */
    public static void recordPreflight(final @Nullable String modId, final Reason reason) {
        try {
            if (modId == null) {
                return;
            }
            ModPlatform platform = ModPlatform.get();
            write(file(platform), PREFLIGHT, modId, null, reason, platform::mod);
        } catch (Throwable t) {
            warnOnce(t);
        }
    }

    /** Drops a start-up record once no installed mod blocks Metal any more (a crash record is left for the player to see). */
    public static void clearPreflight() {
        try {
            clearPreflight(file(ModPlatform.get()));
        } catch (Throwable t) {
            warnOnce(t);
        }
    }

    /** The mod to name in the note, or null. Loaded once per launch; a crash record is removed after this first read. */
    public static synchronized @Nullable Culprit current() {
        if (!loaded) {
            loaded = true;
            try {
                ModPlatform platform = ModPlatform.get();
                cached = load(file(platform), platform::mod, true);
            } catch (Throwable t) {
                warnOnce(t);
            }
        }
        return cached;
    }

    private static Path file(final ModPlatform platform) {
        return platform.configDir().resolve(FILE_NAME);
    }

    // Package-visible core, free of loader calls, for the offline test.

    static boolean write(
        final Path file, final String source, final String modId, final @Nullable String modName, final Reason reason,
        final Function<String, Optional<ModPlatform.ModMeta>> lookup
    ) {
        try {
            String id = modId.strip();
            if (id.isEmpty() || id.length() > 64 || NEVER.contains(id)) {
                return false;
            }
            Optional<ModPlatform.ModMeta> mod = lookup.apply(id);
            if (mod.isEmpty() || NEVER.contains(mod.get().id())) {
                return false;
            }
            String name = cleanName(modName != null ? modName : mod.get().name(), id);
            Properties p = new Properties();
            p.setProperty("version", VERSION);
            p.setProperty("source", source);
            p.setProperty("modId", id);
            p.setProperty("modName", name);
            p.setProperty("modVersion", cleanName(mod.get().version(), "unknown"));
            p.setProperty("reason", reason.id());
            Path parent = file.toAbsolutePath().getParent();
            if (parent != null) {
                Files.createDirectories(parent);
            }
            Path tmp = Files.createTempFile(parent, "puremetal", ".tmp");
            try (Writer out = Files.newBufferedWriter(tmp)) {
                p.store(out, "Pure Metal: the mod that made Metal turn off; removed once it is gone or has been shown");
            }
            try {
                Files.move(tmp, file, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
            } catch (AtomicMoveNotSupportedException e) {
                Files.move(tmp, file, StandardCopyOption.REPLACE_EXISTING);
            }
            return true;
        } catch (IOException | RuntimeException e) {
            LOGGER.debug("Pure Metal could not write the Metal-off record: {}", Redact.error(e));
            return false;
        }
    }

    static void clearPreflight(final Path file) {
        try {
            Properties p = read(file);
            if (p != null && PREFLIGHT.equals(p.getProperty("source"))) {
                Files.deleteIfExists(file);
            }
        } catch (IOException | RuntimeException e) {
            LOGGER.debug("Pure Metal could not clear the Metal-off record: {}", Redact.error(e));
        }
    }

    /** Reads and validates the record; drops it when invalid, when its mod is gone or updated, or (crash source) once taken. */
    static @Nullable Culprit load(final Path file, final Function<String, Optional<ModPlatform.ModMeta>> lookup, final boolean consumeCrash) {
        try {
            Properties p = read(file);
            if (p == null) {
                return null;
            }
            String id = p.getProperty("modId", "");
            Reason reason = Reason.of(p.getProperty("reason"));
            String version = p.getProperty("modVersion", "");
            String source = p.getProperty("source", "");
            Optional<ModPlatform.ModMeta> mod = id.isEmpty() || NEVER.contains(id) ? Optional.empty() : lookup.apply(id);
            boolean valid = VERSION.equals(p.getProperty("version")) && reason != null
                && (PREFLIGHT.equals(source) || CRASH.equals(source))
                && mod.isPresent() && cleanName(mod.get().version(), "unknown").equals(version);
            if (!valid) {
                Files.deleteIfExists(file);
                return null;
            }
            if (consumeCrash && CRASH.equals(source)) {
                Files.deleteIfExists(file);
            }
            return new Culprit(id, cleanName(p.getProperty("modName", id), id), version, reason);
        } catch (IOException | RuntimeException e) {
            LOGGER.debug("Pure Metal could not read the Metal-off record: {}", Redact.error(e));
            return null;
        }
    }

    private static @Nullable Properties read(final Path file) throws IOException {
        if (!Files.isRegularFile(file)) {
            return null;
        }
        byte[] bytes;
        try (InputStream in = Files.newInputStream(file)) {
            bytes = in.readNBytes(MAX_BYTES + 1);
        }
        if (bytes.length > MAX_BYTES) {
            return null;
        }
        Properties p = new Properties();
        try (Reader in = new StringReader(new String(bytes, StandardCharsets.UTF_8))) {
            p.load(in);
        }
        return p;
    }

    /** Flattens control and separator characters, drops anything path-like, and caps the length. */
    static String cleanName(final @Nullable String value, final String fallback) {
        if (value == null) {
            return fallback;
        }
        StringBuilder out = new StringBuilder(value.length());
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            int type = Character.getType(c);
            out.append(Character.isISOControl(c) || type == Character.LINE_SEPARATOR || type == Character.PARAGRAPH_SEPARATOR ? ' ' : c);
        }
        String s = Redact.home(out.toString()).trim();
        if (s.contains("/") || s.contains("\\") || s.isEmpty()) {
            return fallback;
        }
        return s.length() > MAX_NAME_CHARS ? s.substring(0, MAX_NAME_CHARS).trim() : s;
    }

    private static void warnOnce(final Throwable t) {
        if (!warned) {
            warned = true;
            LOGGER.warn("Pure Metal could not keep the Metal-off note: {}", Redact.error(t));
        }
    }
}
