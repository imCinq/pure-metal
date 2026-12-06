package io.github.imcinq.puremetal.backend;

import java.io.IOException;
import java.io.InputStream;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.util.HexFormat;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.function.Function;
import io.github.imcinq.puremetal.ModPlatform;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/** Compatibility with DH 3.3.x and 3.4.x for Minecraft 26.3 (tested on 3.3.4 and 3.4.0). On by default; -Dpuremetal.experimentalDistantHorizons=false turns it off. */
public final class DistantHorizonsExperiment {
    public static final String PROPERTY = "puremetal.experimentalDistantHorizons";
    // Fingerprints of the official 26.3 release's classes that govern this adapter.
    // Check the class contents, not the ZIP bytes or the mod's filesystem origin.
    private static final Map<String, String> DH_CLASSES_3_3 = Map.of(
            "com/seibel/distanthorizons/api/enums/config/EDhApiRenderingApi.class", "282d54510acb37c249437b5fea65a8929e92d911c666691f99a0a7fd8209b303",
            "com/seibel/distanthorizons/common/render/blaze/BlazeDhRenderApiDefinition.class", "5ab0f3a9a0de82e27c181676e93c85f4b998d7fe07d8acb39be4c44640260c06",
            "com/seibel/distanthorizons/common/wrappers/DependencySetup.class", "66e5ee35784e7c802015a9f0949fb585387d4a4d046f0de2787ef9cc4da0199d",
            "com/seibel/distanthorizons/common/wrappers/VersionConstants.class", "6131c47d6f17250e99c9d9e354312ab9f20257660279e516639c366d4fe5b0c6",
            "com/seibel/distanthorizons/common/wrappers/minecraft/MinecraftRenderWrapper.class", "9c10b82bcf5d939e9b67692097ba5ef9813e62ed23a259cbf1d468a9b30b98c4",
            "com/seibel/distanthorizons/fabric/mixins/client/MixinLightTexture.class", "5717a3c5cc3a5cbffa5ef76cedd36c3c532801f4852db3021dc78b1b1e6dc76e");
    // DH 3.4.0 reports Metal as UNKNOWN; the mixin still maps it to VULKAN so DH hides its OpenGL engine choice.
    private static final Map<String, String> DH_CLASSES_3_4 = Map.of(
            "com/seibel/distanthorizons/api/enums/config/EDhApiRenderingApi.class", "01c1763658bc561648c2735aa089938ce7e9740891adba9033d3bde3e7c8a48f",
            "com/seibel/distanthorizons/common/render/blaze/BlazeDhRenderApiDefinition.class", "e8b914d5a41c09629decaff343d7076c60f8e1cf89916135690df06c24655220",
            "com/seibel/distanthorizons/common/wrappers/DependencySetup.class", "e10a0ba7387c1a63312529ce99ea514f346b774805fcbf966c03a82bd840aaf8",
            "com/seibel/distanthorizons/common/wrappers/VersionConstants.class", "6131c47d6f17250e99c9d9e354312ab9f20257660279e516639c366d4fe5b0c6",
            "com/seibel/distanthorizons/common/wrappers/minecraft/MinecraftRenderWrapper.class", "dc5d9c8a9d52bdc169e4343dc8d61101e9062aec51435caa4993d4fd56e8021e",
            "com/seibel/distanthorizons/fabric/mixins/client/MixinLightTexture.class", "5741e6f44ecc6d1663789ca0abc784dccb25ae892a7526168fe0bdc308a136c6");
    /** Release line ("3.3", "3.4") to its tested version and class fingerprints. */
    private static final Map<String, Map.Entry<String, Map<String, String>>> LINES = Map.of(
            "3.3", Map.entry("3.3.4", DH_CLASSES_3_3),
            "3.4", Map.entry("3.4.0", DH_CLASSES_3_4));
    private static final String TESTED_VERSIONS = "3.3.4 or 3.4.0";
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
        VERSION("DH: off (version)"),
        LOADER("DH: off (Fabric only)"),
        MODIFIED("DH: off (modified build)"),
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
    /** The DH version or engine value the off status is about, for the chat notice; null if none. */
    private static String statusArg;

    /** The preflight's outcome. */
    public static synchronized Status status() {
        enabled();
        return status;
    }

    public static synchronized String statusArg() {
        enabled();
        return statusArg;
    }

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
            if (!"Fabric".equals(platform.loaderName())) {
                LOGGER.warn("Pure Metal: Distant Horizons support is currently Fabric-only (running on {}); the game uses its normal graphics backend instead of Metal.", platform.loaderName());
                return Status.LOADER;
            }
            if (platform.isModLoaded("iris")) {
                LOGGER.warn("Pure Metal: Distant Horizons is installed together with Iris, which Pure Metal's DH support does not cover; the game uses its normal graphics backend instead of Metal.");
                return Status.IRIS;
            }
            String version = mod.get().version();
            if (!isSupportedLine(version)) {
                LOGGER.warn("Pure Metal: Distant Horizons {} found, Pure Metal's DH support needs 3.3.x or 3.4.x (tested on {}); the game uses its normal graphics backend instead of Metal.", version, TESTED_VERSIONS);
                statusArg = version;
                return Status.VERSION;
            }
            var line = LINES.get(lineOf(version));
            String tested = line.getKey();
            if (!hasVerifiedClassesBytes(line.getValue(), path -> platform.readEntry("distanthorizons", path, MAX_CLASS_BYTES))) {
                LOGGER.warn("Pure Metal: this Distant Horizons {} build is modified or unofficial or changed its key classes (they differ from the official {} release); the game uses its normal graphics backend instead of Metal.", version, tested);
                statusArg = version;
                return Status.MODIFIED;
            }
            EngineCheck engine = checkEngine(platform.configDir().resolve("DistantHorizons.toml"));
            if (engine.state() == EngineState.WRONG_ENGINE) {
                LOGGER.warn("Pure Metal: Distant Horizons is set to {} rendering engine, which Pure Metal's DH support cannot use. Set DH's rendering engine to AUTO (renderingEngine in DistantHorizons.toml) and restart; until then the game uses its normal graphics backend instead of Metal.",
                    engine.value() == null ? "an unsupported" : "the " + engine.value());
                statusArg = engine.value();
                return Status.ENGINE;
            }
            if (engine.state() == EngineState.UNREADABLE) {
                LOGGER.warn("Pure Metal: DistantHorizons.toml could not be read or its renderingEngine entry is not understood. Set DH's rendering engine to AUTO and restart; until then the game uses its normal graphics backend instead of Metal.");
                return Status.CONFIG_UNREADABLE;
            }
            if (!tested.equals(version)) {
                LOGGER.warn("Pure Metal: Distant Horizons {} found; its key classes match the official {} release but the tested version is {}, so its behavior with Pure Metal is untested. The DH path is on.", version, tested, tested);
                return Status.ACTIVE_UNTESTED;
            }
            LOGGER.info("Pure Metal: Distant Horizons path is on (DH {} is a tested version). If Metal is selected, DH sees the Vulkan API label while rendering through Metal.", tested);
            return Status.ACTIVE;
        } catch (Exception error) {
            LOGGER.warn("Pure Metal: DH preflight failed; using the normal backend fallback ({})", error.getClass().getSimpleName());
            return Status.ERROR;
        }
    }

    /** True for 3.3.N or 3.4.N with an optional -suffix or +suffix (3.3.4, 3.4.0, 3.3.5-b); bare 3.3, 3.3.garbage, 3.5, 4.0 and odd text are false. */
    static boolean isSupportedLine(String version) {
        return version != null && version.matches("3\\.[34]\\.\\d+(?:[-+][0-9A-Za-z][0-9A-Za-z.+-]*)?");
    }

    /** "3.3" or "3.4" for a version accepted by {@link #isSupportedLine}. */
    static String lineOf(String version) {
        return version.substring(0, 3);
    }

    /** Fingerprints for the release line of a supported version. */
    static Map<String, String> classesFor(String version) {
        return LINES.get(lineOf(version)).getValue();
    }

    static boolean hasVerifiedClasses(Map<String, String> classes, Function<String, Optional<Path>> findPath) throws Exception {
        for (var entry : classes.entrySet()) {
            Optional<Path> path = findPath.apply(entry.getKey());
            if (path.isEmpty() || !Files.isRegularFile(path.get()) || !entry.getValue().equals(sha256(path.get()))) return false;
        }
        return true;
    }

    static boolean hasVerifiedClassesBytes(Map<String, String> classes, Function<String, Optional<byte[]>> readEntry) throws Exception {
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        for (var entry : classes.entrySet()) {
            Optional<byte[]> bytes = readEntry.apply(entry.getKey());
            if (bytes.isEmpty() || bytes.get().length > MAX_CLASS_BYTES) return false;
            digest.reset();
            if (!entry.getValue().equals(HexFormat.of().formatHex(digest.digest(bytes.get())))) return false;
        }
        return true;
    }

    /** Null for a class file above 2 MiB; the limit is enforced while reading, not by an earlier size check. */
    private static String sha256(Path path) throws Exception {
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        long total = 0;
        try (InputStream in = Files.newInputStream(path)) {
            byte[] buffer = new byte[16384];
            int count;
            while ((count = in.read(buffer)) != -1) {
                total += count;
                if (total > MAX_CLASS_BYTES) return null;
                digest.update(buffer, 0, count);
            }
        }
        return HexFormat.of().formatHex(digest.digest());
    }

    /** DH 3.3.4 and 3.4.0 default AUTO to Blaze3D on 26.3. Reject unrecognized or conflicting values. */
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
