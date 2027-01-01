package io.github.imcinq.puremetal.backend;

import com.mojang.renderpearl.api.pipeline.ShaderType;
import com.mojang.renderpearl.api.pipeline.SpvModule;
import java.nio.IntBuffer;
import java.util.ArrayList;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.lwjgl.PointerBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.util.spvc.Spvc;
import org.lwjgl.util.spvc.SpvcMslResourceBinding;

/** SPIR-V (from the frontend's GLSL compiler) to Metal Shading Language, via SPIRV-Cross. */
final class MetalShaderTranslator {
    private static final int MSL_VERSION_3_0 = 30000;
    private static final int EXECUTION_MODEL_VERTEX = 0;
    private static final int EXECUTION_MODEL_FRAGMENT = 4;
    private static final Pattern HELPER_TEXEL_PARAM = Pattern.compile("texture_buffer<uint(?:,\\s*access::read)?>\\s+([A-Za-z_][A-Za-z0-9_]*)");

    record Result(String source, String entryPoint) {
    }

    private MetalShaderTranslator() {
    }

    // Match only the known SPIRV-Cross output. Changed shader shapes keep their original code.
    private static final String LOD_SAMPLE = "float4 pmSampleLod(texture2d<float> atlas, sampler atlasSmplr, "
        + "thread const float2& uv, thread const float2& pixelSize, thread const bool& rgss, "
        + "thread const float3& localPos, thread const uint& repeatFace)\n{";
    private static final String UNPACK_COLOR = "float4(float(_packed & 255u), float((_packed >> 8u) & 255u), "
        + "float((_packed >> 16u) & 255u), float((_packed >> 24u) & 255u))";
    private static final String UNPACK_POSITION = "float3(float((_packed & 255) - 7), "
        + "float(((_packed >> 8) & 255) - 7), float(((_packed >> 16) & 255) - 7))";

    private static final Pattern SODIUM_POSITION = Pattern.compile(
        "float3 position = \\(_vert_position \\+ translation\\) - ([A-Za-z_]\\w*)\\.u_CameraOffset;");
    private static final Pattern VANILLA_POSITION = Pattern.compile(
        "float3 pos = \\(vertexData\\.position \\+ float3\\(in\\.ChunkPosition - int3\\((\\w+)\\.CameraBlockPos\\)\\)\\) \\+ float3\\((\\w+)\\.CameraOffset\\);");

    /**
     * Relaxed math may add the camera and the section offset in any order, so the corner two sections share could round differently and leave a gap that shows
     * the sky. Adding the block offsets as whole steps (Sodium stores 1/32768 block) gives both sides the same number before the camera is taken off.
     */
    static Result closeSectionGaps(final Result stage) {
        String source = stage.source();
        source = SODIUM_POSITION.matcher(source).replaceFirst(
            "float3 position = (float3(int3(rint(_vert_position * 32768.0)) + int3(rint(translation)) * 32768) * 3.0517578125e-05) - $1.u_CameraOffset;");
        source = VANILLA_POSITION.matcher(source).replaceFirst(
            "float3 pos = (float3(int3(rint(vertexData.position * 65536.0)) + (in.ChunkPosition - int3($1.CameraBlockPos)) * 65536) * 1.52587890625e-05) + float3($2.CameraOffset);");
        return new Result(source, stage.entryPoint());
    }

    static Result optimizeTerrain(Result stage, boolean fragment) {
        String source = stage.source();
        if (fragment) {
            // The repeat marker is flat across each primitive. Ordinary faces can bypass the
            // local-position derivatives and projection while keeping the same atlas filtering.
            if (!source.contains(LOD_SAMPLE) || !source.contains("repeatFace == 0u")
                || !source.contains("pmSampleRGSS(atlas, atlasSmplr,")
                || !source.contains("sampleNearest(atlas, atlasSmplr,")) return stage;
            source = source.replace(LOD_SAMPLE, LOD_SAMPLE
                + "\n if (repeatFace == 0u) { if (rgss) return pmSampleRGSS(atlas, atlasSmplr, uv, pixelSize);"
                + " return sampleNearest(atlas, atlasSmplr, uv, pixelSize); }\n");
        } else {
            // Apple GPUs read the low byte first. Convert before subtracting the signed position bias.
            if (!source.contains("VertexData decodeVertex(") || !source.contains(UNPACK_COLOR)
                || !source.contains(UNPACK_POSITION)) return stage;
            source = source.replace(UNPACK_COLOR, "float4(as_type<uchar4>(_packed))")
                .replace(UNPACK_POSITION, "(float3(as_type<uchar4>(_packed).xyz)-7.0f)");
        }
        return new Result(source, stage.entryPoint());
    }

    static Result translate(final SpvModule shader, final MetalPipeline.Bindings bindings, final boolean points) {
        int model = shader.type() == ShaderType.VERTEX ? EXECUTION_MODEL_VERTEX : EXECUTION_MODEL_FRAGMENT;
        IntBuffer spirv = shader.spv().asIntBuffer();
        long context = 0L;
        try (MemoryStack stack = MemoryStack.stackPush()) {
            PointerBuffer ptr = stack.callocPointer(1);
            check(Spvc.spvc_context_create(ptr), "create context");
            context = ptr.get(0);
            check(Spvc.spvc_context_parse_spirv(context, spirv, spirv.remaining(), ptr), "parse SPIR-V");
            long ir = ptr.get(0);
            check(Spvc.spvc_context_create_compiler(context, Spvc.SPVC_BACKEND_MSL, ir, Spvc.SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, ptr), "create compiler");
            long compiler = ptr.get(0);

            check(Spvc.spvc_compiler_create_compiler_options(compiler, ptr), "create options");
            long options = ptr.get(0);
            Spvc.spvc_compiler_options_set_uint(options, Spvc.SPVC_COMPILER_OPTION_MSL_VERSION, MSL_VERSION_3_0);
            Spvc.spvc_compiler_options_set_uint(options, Spvc.SPVC_COMPILER_OPTION_MSL_PLATFORM, Spvc.SPVC_MSL_PLATFORM_MACOS);
            Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_MSL_TEXTURE_BUFFER_NATIVE, true);
            // Metal rejects a [[point_size]] output on non-point pipelines.
            Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_MSL_ENABLE_POINT_SIZE_BUILTIN, points);
            Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_MSL_ENABLE_POINT_SIZE_DEFAULT, points);
            if (model == EXECUTION_MODEL_VERTEX) {
                // Metal's NDC Y points the other way from Vulkan's. Flipping keeps render targets laid out exactly
                // like the Vulkan backend's; the present pass flips back, as VulkanGpuSurface does.
                Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_FLIP_VERTEX_Y, true);
            }
            check(Spvc.spvc_compiler_install_compiler_options(compiler, options), "install options");

            SpvcMslResourceBinding binding = SpvcMslResourceBinding.calloc(stack);
            for (int i = 0; i < bindings.count(); i++) {
                Spvc.spvc_msl_resource_binding_init(binding);
                binding.stage(model).desc_set(0).binding(bindings.spvBindings()[i])
                    .msl_buffer(bindings.bufferIndex(i))
                    .msl_texture(bindings.textureIndex(i))
                    .msl_sampler(bindings.samplerIndex(i));
                check(Spvc.spvc_compiler_msl_add_resource_binding(compiler, binding), "add resource binding");
            }
            Spvc.spvc_msl_resource_binding_init(binding);
            binding.stage(model)
                .desc_set(Spvc.SPVC_MSL_PUSH_CONSTANT_DESC_SET)
                .binding(Spvc.SPVC_MSL_PUSH_CONSTANT_BINDING)
                .msl_buffer(MetalPipeline.PUSH_CONSTANT_INDEX);
            check(Spvc.spvc_compiler_msl_add_resource_binding(compiler, binding), "add push constant binding");

            check(Spvc.spvc_compiler_set_entry_point(compiler, shader.entryPoint(), model), "set entry point");
            check(Spvc.spvc_compiler_compile(compiler, ptr), "compile to MSL");
            String source = MemoryUtil.memUTF8(ptr.get(0));
            String entry = Spvc.spvc_compiler_get_cleansed_entry_point_name(compiler, shader.entryPoint(), model);
            return new Result(source, entry);
        } finally {
            if (context != 0L) {
                Spvc.spvc_context_destroy(context);
            }
        }
    }

    /**
     * Promotes read-only {@code RGBA32_UINT} {@code texture_buffer<uint>} bindings (such as vanilla 26.4's
     * {@code TerrainVertexBuffer}) to direct {@code const device uint4*} buffer pointers across all stages of a pipeline.
     * Direct device-buffer loads bypass the Apple Silicon TMU and avoid per-pass {@code MTLTexture} buffer views while
     * reading the exact same {@code RGBA32_UINT} bytes. If any stage has an unsupported usage (e.g. {@code get_width()}
     * or mixed non-promoted {@code texture_buffer<uint>} parameters), leaves every stage and binding untouched.
     */
    static void promoteDirectTexelBuffers(final List<Result> stages, final MetalPipeline.Bindings bindings) {
        boolean anyCandidate = false;
        for (int i = 0; i < bindings.count(); i++) {
            if (bindings.directTexel(i)) {
                anyCandidate = true;
                break;
            }
        }
        if (!anyCandidate) {
            return;
        }
        List<Result> rewritten = new ArrayList<>(stages.size());
        for (Result stage : stages) {
            String src = rewriteDirectTexelStage(stage.source(), bindings);
            if (src == null) {
                bindings.disableDirectTexel();
                return;
            }
            rewritten.add(src.equals(stage.source()) ? stage : new Result(src, stage.entryPoint()));
        }
        for (int i = 0; i < stages.size(); i++) {
            stages.set(i, rewritten.get(i));
        }
    }

    private static @org.jspecify.annotations.Nullable String rewriteDirectTexelStage(
        final String source, final MetalPipeline.Bindings bindings
    ) {
        if (!source.contains("texture_buffer<uint")) {
            return source;
        }
        String src = source;
        List<String> names = new ArrayList<>();
        for (int i = 0; i < bindings.count(); i++) {
            if (!bindings.directTexel(i)) {
                continue;
            }
            int tex = bindings.textureIndex(i);
            int buf = bindings.bufferIndex(i);
            Pattern entryPattern = Pattern.compile(
                "texture_buffer<uint(?:,\\s*access::read)?>\\s+([A-Za-z_][A-Za-z0-9_]*)\\s+\\[\\[texture\\(" + tex + "\\)\\]\\]"
            );
            Matcher m = entryPattern.matcher(src);
            if (!m.find()) {
                if (src.contains("[[texture(" + tex + ")]]")) {
                    return null;
                }
                continue;
            }
            String ident = m.group(1);
            names.add(ident);
            src = m.replaceFirst("const device uint4* " + Matcher.quoteReplacement(ident) + " [[buffer(" + buf + ")]]");
        }
        if (names.isEmpty()) {
            // Stage uses texture_buffer<uint> for a non-promoted binding; abort safely.
            return null;
        }
        // Also rewrite any helper function parameters passing the texture_buffer<uint> by value (e.g. decodeVertex).
        Matcher helper = HELPER_TEXEL_PARAM.matcher(src);
        StringBuilder sb = new StringBuilder(src.length());
        while (helper.find()) {
            String param = helper.group(1);
            // Refuse if this looks like another entry-point [[texture(N)]] binding that wasn't promoted.
            int after = helper.end();
            while (after < src.length() && Character.isWhitespace(src.charAt(after))) {
                after++;
            }
            if (after + 1 < src.length() && src.charAt(after) == '[' && src.charAt(after + 1) == '[') {
                return null;
            }
            names.add(param);
            helper.appendReplacement(sb, "const device uint4* " + Matcher.quoteReplacement(param));
        }
        helper.appendTail(sb);
        src = sb.toString();
        if (src.contains("texture_buffer<uint")) {
            return null;
        }
        for (String name : names) {
            src = rewriteReadCalls(src, name);
            if (src == null) {
                return null;
            }
        }
        return src;
    }

    /** Rewrites every {@code <name>.read(<expr>)} into {@code <name>[<expr>]}; returns null if any other {@code <name>.} member is accessed. */
    private static @org.jspecify.annotations.Nullable String rewriteReadCalls(final String src, final String name) {
        String dot = name + ".";
        String readPrefix = name + ".read(";
        int idx = 0;
        StringBuilder out = new StringBuilder(src.length());
        while (true) {
            int pos = src.indexOf(dot, idx);
            if (pos < 0) {
                out.append(src, idx, src.length());
                return out.toString();
            }
            if (pos > 0 && isIdentChar(src.charAt(pos - 1))) {
                out.append(src, idx, pos + dot.length());
                idx = pos + dot.length();
                continue;
            }
            if (!src.startsWith(readPrefix, pos)) {
                return null;
            }
            int open = pos + readPrefix.length() - 1;
            int depth = 1;
            int cur = open + 1;
            while (cur < src.length() && depth > 0) {
                char ch = src.charAt(cur++);
                if (ch == '(') depth++;
                else if (ch == ')') depth--;
            }
            if (depth != 0) {
                return null;
            }
            out.append(src, idx, pos).append(name).append('[').append(src, open + 1, cur - 1).append(']');
            idx = cur;
        }
    }

    private static boolean isIdentChar(final char c) {
        return Character.isLetterOrDigit(c) || c == '_';
    }

    private static void check(final int result, final String what) {
        if (result != Spvc.SPVC_SUCCESS) {
            throw new IllegalStateException("SPIRV-Cross failed to " + what + " (error " + result + ")");
        }
    }
}
