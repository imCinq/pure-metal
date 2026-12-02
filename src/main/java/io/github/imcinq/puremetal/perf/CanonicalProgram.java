package io.github.imcinq.puremetal.perf;

import java.nio.ByteBuffer;
import java.util.Map;
import java.util.Set;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.util.shaderc.Shaderc;
import org.lwjgl.util.shaderc.ShadercIncludeResolve;
import org.lwjgl.util.shaderc.ShadercIncludeResultRelease;

/**
 * The shaderc compilations behind the canonical program proof (see {@link CanonicalSpirv}). Both modes mirror the options of the frontend's GlslCompiler
 * (Minecraft 26.3, createBaseShaderOptions and compileToSpv): Vulkan 1.2 target, auto bound uniforms, no preserved bindings, entry point "main", the pipeline's
 * value defines and flags as macros, plus the macros the device adds (RENDERPEARL_*). {@link #exact} is the same compile as the game's (debug info, no
 * optimization) and reproduces its SPIR-V byte for byte; {@link #canonicalHash} is the same compile without debug info (no optimizer: it would fold "x + 0.0"
 * to "x"), and {@link CanonicalSpirv} then removes names and provably dead code, so comments, names and unused locals leave no trace.
 *
 * <p>No game classes: the tools and tests use this class directly.
 */
public final class CanonicalProgram {
    private static final int VULKAN_1_2 = 4202496;

    /** Resolves {@code #include} requests exactly like the game: one pointer to a ShadercIncludeResult per requested name, released through {@link #release}. */
    public interface Includes {
        /** The ShadercIncludeResult address for the requested name ("namespace:path"); never 0 (a missing include is an error result, as in the game). */
        long resolve(String requested);

        /** Called when shaderc is done with a result; the game's own results are cached and released later, so this may do nothing. */
        void release(long result);
    }

    private CanonicalProgram() {
    }

    /**
     * Includes served from text (the offline tools and tests, which have no ShaderSource): lookup maps "namespace:path" to the file text, or null when missing.
     * A missing include becomes an error result like the game's, so the compile fails.
     */
    public static Includes fromText(final java.util.function.Function<String, String> lookup) {
        return new Includes() {
            private final Map<Long, ByteBuffer[]> live = new java.util.concurrent.ConcurrentHashMap<>();

            @Override
            public long resolve(final String requested) {
                String text = lookup.apply(requested);
                ByteBuffer name = MemoryUtil.memUTF8(requested, false);
                ByteBuffer content = MemoryUtil.memUTF8(text == null ? "not found" : text, false);
                ByteBuffer empty = MemoryUtil.memAlloc(1);
                org.lwjgl.util.shaderc.ShadercIncludeResult result = org.lwjgl.util.shaderc.ShadercIncludeResult.malloc();
                result.source_name(text == null ? empty.limit(0) : name);
                result.content(content);
                result.user_data(0L);
                live.put(result.address(), new ByteBuffer[] {name, content, empty});
                return result.address();
            }

            @Override
            public void release(final long result) {
                ByteBuffer[] buffers = live.remove(result);
                if (buffers != null) {
                    for (ByteBuffer buffer : buffers) {
                        MemoryUtil.memFree(buffer);
                    }
                    MemoryUtil.nmemFree(result);
                }
            }
        };
    }

    private static long options(final boolean exact, final Map<String, String> values, final Set<String> flags, final Map<String, String> deviceMacros, final Includes includes,
        final ShadercIncludeResolve[] resolver, final ShadercIncludeResultRelease[] release) {
        long options = Shaderc.shaderc_compile_options_initialize();
        Shaderc.shaderc_compile_options_set_target_env(options, 0, VULKAN_1_2);
        Shaderc.shaderc_compile_options_set_auto_bind_uniforms(options, true);
        Shaderc.shaderc_compile_options_set_preserve_bindings(options, false);
        if (exact) {
            Shaderc.shaderc_compile_options_set_generate_debug_info(options);
        }
        Shaderc.shaderc_compile_options_set_optimization_level(options, 0);
        for (var macro : deviceMacros.entrySet()) {
            Shaderc.shaderc_compile_options_add_macro_definition(options, macro.getKey(), macro.getValue());
        }
        for (var value : values.entrySet()) {
            Shaderc.shaderc_compile_options_add_macro_definition(options, value.getKey(), value.getValue());
        }
        for (String flag : flags) {
            Shaderc.shaderc_compile_options_add_macro_definition(options, flag, "");
        }
        resolver[0] = ShadercIncludeResolve.create((userData, requested, type, requesting, depth) -> includes.resolve(MemoryUtil.memASCII(requested)));
        release[0] = ShadercIncludeResultRelease.create((userData, result) -> includes.release(result));
        Shaderc.shaderc_compile_options_set_include_callbacks(options, resolver[0], release[0], 0L);
        return options;
    }

    /**
     * Compiles one stage. {@code exact}: the game's own compile (its SPIR-V, byte for byte); otherwise the canonical compile.
     *
     * @param deviceMacros the macros GlslCompiler adds for the device (RENDERPEARL_DEPTH_IS_ZERO_TO_ONE, ...), with their (empty) values
     */
    public static ByteBuffer compile(final String source, final String name, final boolean fragment, final Map<String, String> values, final Set<String> flags,
        final Map<String, String> deviceMacros, final Includes includes, final boolean exact) {
        ShadercIncludeResolve[] resolver = new ShadercIncludeResolve[1];
        ShadercIncludeResultRelease[] release = new ShadercIncludeResultRelease[1];
        long compiler = Shaderc.shaderc_compiler_initialize();
        long options = 0L;
        long result = 0L;
        ByteBuffer text = null, file = null, entry = null;
        try {
            if (compiler == 0L) {
                throw new IllegalStateException("shaderc compiler unavailable");
            }
            options = options(exact, values, flags, deviceMacros, includes, resolver, release);
            text = MemoryUtil.memUTF8(source, false);
            file = MemoryUtil.memUTF8(name);
            entry = MemoryUtil.memUTF8("main");
            result = Shaderc.shaderc_compile_into_spv(compiler, text, fragment ? Shaderc.shaderc_glsl_fragment_shader : Shaderc.shaderc_glsl_vertex_shader,
                file, entry, options);
            if (result == 0L || Shaderc.shaderc_result_get_compilation_status(result) != Shaderc.shaderc_compilation_status_success) {
                throw new IllegalStateException("shader compile failed: " + (result == 0L ? "no result" : Shaderc.shaderc_result_get_error_message(result)));
            }
            ByteBuffer bytes = Shaderc.shaderc_result_get_bytes(result);
            ByteBuffer copy = ByteBuffer.allocate(bytes.remaining()).order(bytes.order());
            copy.put(bytes).flip();
            return copy;
        } finally {
            if (result != 0L) {
                Shaderc.shaderc_result_release(result);
            }
            if (options != 0L) {
                Shaderc.shaderc_compile_options_release(options);
            }
            if (compiler != 0L) {
                Shaderc.shaderc_compiler_release(compiler);
            }
            MemoryUtil.memFree(text);
            MemoryUtil.memFree(file);
            MemoryUtil.memFree(entry);
            if (resolver[0] != null) {
                resolver[0].close();
            }
            if (release[0] != null) {
                release[0].close();
            }
        }
    }

    /** The preprocessed text of a compile (for the offline tool, which compiles one representative per distinct text), with the same options. */
    public static String preprocess(final String source, final String name, final boolean fragment, final Map<String, String> values, final Set<String> flags,
        final Map<String, String> deviceMacros, final Includes includes) {
        ShadercIncludeResolve[] resolver = new ShadercIncludeResolve[1];
        ShadercIncludeResultRelease[] release = new ShadercIncludeResultRelease[1];
        long compiler = Shaderc.shaderc_compiler_initialize();
        long options = 0L;
        long result = 0L;
        ByteBuffer text = null, file = null, entry = null;
        try {
            options = options(false, values, flags, deviceMacros, includes, resolver, release);
            text = MemoryUtil.memUTF8(source, false);
            file = MemoryUtil.memUTF8(name);
            entry = MemoryUtil.memUTF8("main");
            result = Shaderc.shaderc_compile_into_preprocessed_text(compiler, text, fragment ? Shaderc.shaderc_glsl_fragment_shader : Shaderc.shaderc_glsl_vertex_shader,
                file, entry, options);
            if (result == 0L || Shaderc.shaderc_result_get_compilation_status(result) != Shaderc.shaderc_compilation_status_success) {
                throw new IllegalStateException("shader preprocess failed");
            }
            return MemoryUtil.memUTF8(Shaderc.shaderc_result_get_bytes(result));
        } finally {
            if (result != 0L) {
                Shaderc.shaderc_result_release(result);
            }
            if (options != 0L) {
                Shaderc.shaderc_compile_options_release(options);
            }
            if (compiler != 0L) {
                Shaderc.shaderc_compiler_release(compiler);
            }
            MemoryUtil.memFree(text);
            MemoryUtil.memFree(file);
            MemoryUtil.memFree(entry);
            if (resolver[0] != null) {
                resolver[0].close();
            }
            if (release[0] != null) {
                release[0].close();
            }
        }
    }

    /** Canonical program hash of one stage (see {@link CanonicalSpirv}): optimization level 0 without debug info, then conservative dead code removal. */
    public static String canonicalHash(final String source, final String name, final boolean fragment, final Map<String, String> values, final Set<String> flags,
        final Map<String, String> deviceMacros, final Includes includes) {
        return CanonicalSpirv.hash(compile(source, name, fragment, values, flags, deviceMacros, includes, false));
    }
}
