import java.nio.ByteBuffer;
import java.nio.IntBuffer;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.lwjgl.PointerBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.util.shaderc.Shaderc;
import org.lwjgl.util.spvc.Spvc;
import org.lwjgl.util.spvc.SpvcMslResourceBinding;
import org.lwjgl.util.spvc.SpvcReflectedResource;

/**
 * Build-time translation of Pure Metal's Vibrant Visuals pipeline (vibrantvisuals/shaders: GLSL fullscreen passes written for Pure Metal, in the
 * Iris pass conventions its runtime follows) into Metal Shading Language. Nothing of this runs in the game: the game loads the MSL this writes
 * (compiled into a metallib by the build).
 *
 * <p>pipeline.txt in that folder lists the buffers ({@code buffer <index> <format> <clear|keep> <scale or WxH>}) and the passes in frame order
 * ({@code pass <name> <vertex> <fragment>}), # starting a comment. Per pass: includes expanded ("/lib/x.glsl" from the pipeline folder), the loose uniforms moved into one
 * std140 block (the same block in every stage and pass, layout written to the pass table), every sampler given a binding, the fullscreen vertex
 * built-ins (gl_Vertex, gl_MultiTexCoord0, ftransform) made from gl_VertexIndex, then shaderc to SPIR-V and SPIRV-Cross to MSL with the vertex Y
 * flipped (so every texture keeps OpenGL's row order and gl_FragCoord means what it means in OpenGL).
 *
 * <p>java -cp lwjgl.jar:lwjgl-shaderc.jar:lwjgl-spvc.jar:natives... tools/vibrantvisuals/TranslateVibrantVisuals.java PIPELINE_DIR OUT_DIR
 */
public final class TranslateVibrantVisuals {
    /** A fullscreen pass: name, vertex source, fragment source (relative to the pipeline folder). */
    record Pass(String name, String vertex, String fragment) {
    }

    /** The passes in frame order and the buffer lines of the pass table (index to format, clear, size), from pipeline.txt. */
    static final List<Pass> PASSES = new ArrayList<>();
    static final Map<Integer, String[]> BUFFERS = new TreeMap<>();

    /** The dimensions: the define each one adds, and the output folder. */
    static final Map<String, String> DIMENSIONS = new LinkedHashMap<>();

    static {
        DIMENSIONS.put("overworld", "");
        DIMENSIONS.put("nether", "DIM_NETHER");
        DIMENSIONS.put("end", "DIM_END");
    }

    /** Every sampler a pass may bind, in a fixed order (the GLSL binding is the index + 1; binding 0 is the uniform block). */
    static final List<String> SAMPLERS = new ArrayList<>();

    static {
        for (int i = 0; i < 16; i++) {
            SAMPLERS.add("colortex" + i);
        }
        SAMPLERS.addAll(List.of("depthtex0", "depthtex1", "shadowtex0", "cloudTex", "pmWorld", "pmDepth", "pmDhDepth", "pmWater"));
    }

    static final Pattern INCLUDE = Pattern.compile("^[ \\t]*#[ \\t]*include[ \\t]+\"([^\"]+)\"[ \\t]*$", Pattern.MULTILINE);
    static final Pattern VERSION = Pattern.compile("^[ \\t]*#[ \\t]*version[^\\n]*$", Pattern.MULTILINE);
    static final Pattern EXTENSION = Pattern.compile("^[ \\t]*#[ \\t]*extension[^\\n]*$", Pattern.MULTILINE);
    static final Pattern UNIFORM = Pattern.compile(
        "^[ \\t]*uniform[ \\t]+(float|int|uint|bool|vec[234]|ivec[234]|uvec[234]|bvec[234]|mat[234])[ \\t]+([A-Za-z_][A-Za-z0-9_ ,\\t]*);[^\\n]*$",
        Pattern.MULTILINE);
    static final Pattern SAMPLER = Pattern.compile(
        "^[ \\t]*uniform[ \\t]+(sampler2D|sampler3D|usampler2D|isampler2D|sampler2DShadow)[ \\t]+([A-Za-z_][A-Za-z0-9_]*)[ \\t]*;[^\\n]*$", Pattern.MULTILINE);
    static final Pattern TARGETS = Pattern.compile("/\\*\\s*(RENDERTARGETS|DRAWBUFFERS)\\s*:\\s*([0-9, ]+?)\\s*\\*/");
    static final Pattern TARGET_MARK = Pattern.compile("const int VV_RT_([0-9_]+) = 0;");

    static Path root;

    public static void main(final String[] args) throws Exception {
        root = Path.of(args[0]);
        Path out = Path.of(args[1]);
        readPipeline();
        List<String[]> uniforms = masterUniforms();
        Map<String, Integer> offsets = new LinkedHashMap<>();
        int size = std140(uniforms, offsets);
        String block = uniformBlock(uniforms);

        StringBuilder table = new StringBuilder();
        table.append("# Vibrant Visuals pass table, written by tools/vibrantvisuals/TranslateVibrantVisuals.java. Do not edit.\n");
        table.append("ubo ").append(size).append('\n');
        for (String[] u : uniforms) {
            table.append("u ").append(u[1]).append(' ').append(u[0]).append(' ').append(offsets.get(u[1])).append('\n');
        }
        boolean verified = false;
        for (var dim : DIMENSIONS.entrySet()) {
            Path dimOut = out.resolve(dim.getKey());
            Files.createDirectories(dimOut);
            for (Pass pass : PASSES) {
                Stage vs = stage(pass, false, dim.getValue(), block);
                Stage fs = stage(pass, true, dim.getValue(), block);
                checkVaryings(pass, vs, fs);
                if (!verified) {
                    verifyOffsets(fs.spirv, offsets);
                    verified = true;
                }
                Files.writeString(dimOut.resolve(pass.name() + ".vs.metal"), vs.msl);
                Files.writeString(dimOut.resolve(pass.name() + ".fs.metal"), fs.msl);
                // Which samplers a pass really reads can differ between dimensions, so each dimension lists its own.
                table.append("pass ").append(dim.getKey()).append(' ').append(pass.name()).append(" targets ").append(String.join(",", fs.targets)).append('\n');
                table.append("vs ").append(String.join(" ", vs.samplers)).append('\n');
                table.append("fs ").append(String.join(" ", fs.samplers)).append('\n');
                System.out.println(dim.getKey() + " " + pass.name() + " -> targets " + fs.targets + ", vs " + vs.samplers + ", fs " + fs.samplers);
            }
        }
        for (Map.Entry<Integer, String[]> e : BUFFERS.entrySet()) {
            String[] v = e.getValue();
            table.append("buffer ").append(e.getKey()).append(' ').append(v[0]).append(' ').append(v[1]).append(' ').append(v[2]).append('\n');
        }
        Files.writeString(out.resolve("passes.txt"), table.toString());
    }

    record Stage(String msl, List<String> targets, List<String> samplers, byte[] spirv, Map<String, Integer> varyings) {
    }

    /** pipeline.txt: the buffer and pass lines (see the class comment). */
    static void readPipeline() throws Exception {
        for (String raw : Files.readAllLines(root.resolve("pipeline.txt"))) {
            int hash = raw.indexOf('#');
            String line = (hash < 0 ? raw : raw.substring(0, hash)).strip();
            if (line.isEmpty()) {
                continue;
            }
            String[] w = line.split("\\s+");
            if (w[0].equals("buffer") && w.length == 5 && (w[3].equals("clear") || w[3].equals("keep"))) {
                BUFFERS.put(Integer.parseInt(w[1]), new String[] {w[2], w[3], w[4]});
            } else if (w[0].equals("pass") && w.length == 4) {
                PASSES.add(new Pass(w[1], w[2], w[3]));
            } else {
                throw new IllegalStateException("pipeline.txt: cannot read " + line);
            }
        }
        if (PASSES.isEmpty() || !PASSES.get(0).name().equals("pm_depth")) {
            throw new IllegalStateException("pipeline.txt: the first pass must be pm_depth (the runtime runs it again before the composite step)");
        }
    }

    static String source(final String file) throws Exception {
        return Files.readString(root.resolve(file));
    }

    static Stage stage(final Pass pass, final boolean fragment, final String dimDefine, final String block) throws Exception {
        String raw = source(fragment ? pass.fragment() : pass.vertex());
        String text = expand(raw, new LinkedHashSet<>());
        text = VERSION.matcher(text).replaceAll("");
        text = EXTENSION.matcher(text).replaceAll("");
        // RENDERTARGETS comments do not survive the preprocessor: a constant named after them does, and tells which one is active.
        Matcher t = TARGETS.matcher(text);
        StringBuilder sb = new StringBuilder();
        while (t.find()) {
            String list = t.group(1).equals("DRAWBUFFERS") ? String.join(",", t.group(2).replace(" ", "").split("")) : t.group(2).replace(" ", "");
            t.appendReplacement(sb, "const int VV_RT_" + list.replace(',', '_') + " = 0;");
        }
        t.appendTail(sb);
        text = sb.toString();
        text = UNIFORM.matcher(text).replaceAll("");
        Matcher s = SAMPLER.matcher(text);
        sb = new StringBuilder();
        while (s.find()) {
            int index = SAMPLERS.indexOf(s.group(2));
            if (index < 0) {
                throw new IllegalStateException(pass.name() + ": unknown sampler " + s.group(2));
            }
            s.appendReplacement(sb, "layout(set = 0, binding = " + (index + 1) + ") uniform " + s.group(1) + " " + s.group(2) + ";");
        }
        s.appendTail(sb);
        text = sb.toString();

        StringBuilder head = new StringBuilder("#version 450\n");
        if (!dimDefine.isEmpty()) {
            head.append("#define ").append(dimDefine).append('\n');
        }
        head.append("#define PUREMETAL_VIBRANT_VISUALS 1\n");
        head.append(block);
        if (!fragment) {
            // A composite pass covers (0, 0)..(1, 1); one triangle over (0, 0)..(2, 2) covers the same pixels.
            head.append("const vec2 VV_TRI[3] = vec2[](vec2(0.0, 0.0), vec2(2.0, 0.0), vec2(0.0, 2.0));\n");
            head.append("#define gl_Vertex vec4(VV_TRI[gl_VertexIndex], 0.0, 1.0)\n");
            head.append("#define gl_MultiTexCoord0 vec4(VV_TRI[gl_VertexIndex], 0.0, 1.0)\n");
            head.append("#define ftransform() vec4(VV_TRI[gl_VertexIndex] * 2.0 - 1.0, 0.0, 1.0)\n");
        }
        String full = head + text;
        String label = pass.name() + (fragment ? ".fsh" : ".vsh");
        String preprocessed = preprocess(full, fragment, label);
        List<String> targets = new ArrayList<>();
        if (fragment) {
            Matcher m = TARGET_MARK.matcher(preprocessed);
            String found = null;
            while (m.find()) {
                if (found != null && !found.equals(m.group(1))) {
                    throw new IllegalStateException(label + ": two active RENDERTARGETS " + found + " and " + m.group(1));
                }
                found = m.group(1);
            }
            if (found == null) {
                targets.add(pass.name().equals("final") ? "out" : "0");
            } else {
                for (String id : found.split("_")) {
                    targets.add(id);
                }
            }
        }
        byte[] spirv = compile(preprocessed, fragment, label);
        Map<String, Integer> varyings = new TreeMap<>();
        List<String> samplers = new ArrayList<>();
        String entry = "vv_" + pass.name() + (fragment ? "_fs" : "_vs");
        String msl = translate(spirv, fragment, entry, samplers, varyings, label);
        return new Stage(msl, targets, samplers, spirv, varyings);
    }

    /** Expands the includes ("/lib/x.glsl" is from the pipeline folder; a path without the slash is relative to it too). */
    static String expand(final String text, final Set<String> stack) throws Exception {
        Matcher m = INCLUDE.matcher(text);
        StringBuilder sb = new StringBuilder();
        while (m.find()) {
            String name = m.group(1);
            String rel = name.startsWith("/") ? name.substring(1) : name;
            Path file = root.resolve(rel);
            if (!Files.exists(file)) {
                throw new IllegalStateException("missing include " + name);
            }
            if (!stack.add(rel)) {
                throw new IllegalStateException("recursive include " + name);
            }
            String body = expand(Files.readString(file), stack);
            stack.remove(rel);
            m.appendReplacement(sb, Matcher.quoteReplacement(body));
        }
        m.appendTail(sb);
        return sb.toString();
    }

    /** Every loose uniform the pipeline declares (one entry per name, the first type seen), ordered for a compact std140 block. */
    static List<String[]> masterUniforms() throws Exception {
        Map<String, String> found = new LinkedHashMap<>();
        List<Path> all;
        try (var walk = Files.walk(root)) {
            all = walk.filter(p -> p.toString().endsWith(".glsl") || p.toString().endsWith(".fsh") || p.toString().endsWith(".vsh")).sorted().toList();
        }
        for (Path file : all) {
            Matcher m = UNIFORM.matcher(Files.readString(file));
            while (m.find()) {
                for (String name : m.group(2).split(",")) {
                    String n = name.trim();
                    String old = found.putIfAbsent(n, m.group(1));
                    if (old != null && !old.equals(m.group(1))) {
                        throw new IllegalStateException("uniform " + n + " declared as " + old + " and " + m.group(1));
                    }
                }
            }
        }
        List<String[]> list = new ArrayList<>();
        for (var e : found.entrySet()) {
            list.add(new String[] {e.getValue(), e.getKey()});
        }
        list.sort((a, b) -> {
            int c = Integer.compare(align(b[0]) * 100 + size(b[0]), align(a[0]) * 100 + size(a[0]));
            return c != 0 ? c : a[1].compareTo(b[1]);
        });
        return list;
    }

    static int align(final String type) {
        return switch (type) {
            case "mat2", "mat3", "mat4", "vec3", "vec4", "ivec3", "ivec4", "uvec3", "uvec4", "bvec3", "bvec4" -> 16;
            case "vec2", "ivec2", "uvec2", "bvec2" -> 8;
            default -> 4;
        };
    }

    static int size(final String type) {
        return switch (type) {
            case "mat4" -> 64;
            case "mat3" -> 48;
            case "mat2" -> 32;
            case "vec4", "ivec4", "uvec4", "bvec4" -> 16;
            case "vec3", "ivec3", "uvec3", "bvec3" -> 12;
            case "vec2", "ivec2", "uvec2", "bvec2" -> 8;
            default -> 4;
        };
    }

    static int std140(final List<String[]> uniforms, final Map<String, Integer> offsets) {
        int offset = 0;
        for (String[] u : uniforms) {
            int a = align(u[0]);
            offset = (offset + a - 1) / a * a;
            offsets.put(u[1], offset);
            offset += size(u[0]);
        }
        return (offset + 15) / 16 * 16;
    }

    static String uniformBlock(final List<String[]> uniforms) {
        StringBuilder sb = new StringBuilder("layout(std140, set = 0, binding = 0) uniform VVUniforms {\n");
        for (String[] u : uniforms) {
            sb.append("    ").append(u[0]).append(' ').append(u[1]).append(";\n");
        }
        return sb.append("};\n").toString();
    }

    static String preprocess(final String source, final boolean fragment, final String label) {
        long compiler = Shaderc.shaderc_compiler_initialize();
        long options = options();
        long result = Shaderc.shaderc_compile_into_preprocessed_text(compiler, source,
            fragment ? Shaderc.shaderc_glsl_fragment_shader : Shaderc.shaderc_glsl_vertex_shader, label, "main", options);
        try {
            if (Shaderc.shaderc_result_get_compilation_status(result) != Shaderc.shaderc_compilation_status_success) {
                throw new IllegalStateException(label + ": " + Shaderc.shaderc_result_get_error_message(result));
            }
            ByteBuffer bytes = Shaderc.shaderc_result_get_bytes(result);
            return MemoryUtil.memUTF8(bytes, bytes.remaining());
        } finally {
            Shaderc.shaderc_result_release(result);
            Shaderc.shaderc_compile_options_release(options);
            Shaderc.shaderc_compiler_release(compiler);
        }
    }

    static long options() {
        long options = Shaderc.shaderc_compile_options_initialize();
        Shaderc.shaderc_compile_options_set_target_env(options, Shaderc.shaderc_target_env_vulkan, Shaderc.shaderc_env_version_vulkan_1_1);
        Shaderc.shaderc_compile_options_set_auto_map_locations(options, true);
        // Level zero keeps the names (varyings are matched by name); the Metal compiler optimizes the MSL anyway.
        Shaderc.shaderc_compile_options_set_optimization_level(options, Shaderc.shaderc_optimization_level_zero);
        return options;
    }

    static byte[] compile(final String source, final boolean fragment, final String label) {
        long compiler = Shaderc.shaderc_compiler_initialize();
        long options = options();
        long result = Shaderc.shaderc_compile_into_spv(compiler, source,
            fragment ? Shaderc.shaderc_glsl_fragment_shader : Shaderc.shaderc_glsl_vertex_shader, label, "main", options);
        try {
            if (Shaderc.shaderc_result_get_compilation_status(result) != Shaderc.shaderc_compilation_status_success) {
                throw new IllegalStateException(label + ": " + Shaderc.shaderc_result_get_error_message(result));
            }
            ByteBuffer bytes = Shaderc.shaderc_result_get_bytes(result);
            byte[] copy = new byte[bytes.remaining()];
            bytes.get(copy);
            return copy;
        } finally {
            Shaderc.shaderc_result_release(result);
            Shaderc.shaderc_compile_options_release(options);
            Shaderc.shaderc_compiler_release(compiler);
        }
    }

    static final int DECORATION_LOCATION = 30;
    static final int DECORATION_BINDING = 33;

    /**
     * SPIR-V to MSL. The uniform block goes to buffer 0 of both stages; each sampler the stage really uses gets the next texture and sampler
     * index (listed in {@code samplers} in index order). {@code varyings}: the stage's interface variables by name and location.
     */
    static String translate(final byte[] spirvBytes, final boolean fragment, final String entry, final List<String> samplers,
        final Map<String, Integer> varyings, final String label) {
        int model = fragment ? 4 : 0;
        ByteBuffer raw = MemoryUtil.memAlloc(spirvBytes.length).put(spirvBytes).flip();
        IntBuffer spirv = raw.asIntBuffer();
        long context = 0L;
        try (MemoryStack stack = MemoryStack.stackPush()) {
            PointerBuffer ptr = stack.callocPointer(1);
            check(Spvc.spvc_context_create(ptr), label);
            context = ptr.get(0);
            check(Spvc.spvc_context_parse_spirv(context, spirv, spirv.remaining(), ptr), label);
            long ir = ptr.get(0);
            check(Spvc.spvc_context_create_compiler(context, Spvc.SPVC_BACKEND_MSL, ir, Spvc.SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, ptr), label);
            long compiler = ptr.get(0);
            check(Spvc.spvc_compiler_create_compiler_options(compiler, ptr), label);
            long options = ptr.get(0);
            Spvc.spvc_compiler_options_set_uint(options, Spvc.SPVC_COMPILER_OPTION_MSL_VERSION, 30000);
            Spvc.spvc_compiler_options_set_uint(options, Spvc.SPVC_COMPILER_OPTION_MSL_PLATFORM, Spvc.SPVC_MSL_PLATFORM_MACOS);
            Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_MSL_ENABLE_POINT_SIZE_BUILTIN, false);
            if (!fragment) {
                Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_FLIP_VERTEX_Y, true);
            }
            check(Spvc.spvc_compiler_install_compiler_options(compiler, options), label);

            // Only what the entry point really reads (shared files declare samplers that most passes never touch).
            check(Spvc.spvc_compiler_get_active_interface_variables(compiler, ptr), label);
            long active = ptr.get(0);
            check(Spvc.spvc_compiler_create_shader_resources_for_active_variables(compiler, ptr, active), label);
            long resources = ptr.get(0);
            PointerBuffer count = stack.callocPointer(1);
            SpvcMslResourceBinding binding = SpvcMslResourceBinding.calloc(stack);

            check(Spvc.spvc_resources_get_resource_list_for_type(resources, Spvc.SPVC_RESOURCE_TYPE_UNIFORM_BUFFER, ptr, count), label);
            for (int i = 0; i < (int)count.get(0); i++) {
                SpvcReflectedResource r = SpvcReflectedResource.create(ptr.get(0) + (long)i * SpvcReflectedResource.SIZEOF);
                Spvc.spvc_msl_resource_binding_init(binding);
                binding.stage(model).desc_set(0).binding(Spvc.spvc_compiler_get_decoration(compiler, r.id(), DECORATION_BINDING)).msl_buffer(0);
                check(Spvc.spvc_compiler_msl_add_resource_binding(compiler, binding), label);
            }
            check(Spvc.spvc_resources_get_resource_list_for_type(resources, Spvc.SPVC_RESOURCE_TYPE_SAMPLED_IMAGE, ptr, count), label);
            TreeMap<Integer, String> byBinding = new TreeMap<>();
            for (int i = 0; i < (int)count.get(0); i++) {
                SpvcReflectedResource r = SpvcReflectedResource.create(ptr.get(0) + (long)i * SpvcReflectedResource.SIZEOF);
                int b = Spvc.spvc_compiler_get_decoration(compiler, r.id(), DECORATION_BINDING);
                byBinding.put(b, SAMPLERS.get(b - 1));
            }
            if (byBinding.size() > 16) {
                throw new IllegalStateException(label + ": " + byBinding.size() + " samplers, Metal allows 16 per stage");
            }
            int slot = 0;
            for (var e : byBinding.entrySet()) {
                Spvc.spvc_msl_resource_binding_init(binding);
                binding.stage(model).desc_set(0).binding(e.getKey()).msl_texture(slot).msl_sampler(slot);
                check(Spvc.spvc_compiler_msl_add_resource_binding(compiler, binding), label);
                samplers.add(slot + ":" + e.getValue());
                slot++;
            }
            int[] io = {fragment ? Spvc.SPVC_RESOURCE_TYPE_STAGE_INPUT : Spvc.SPVC_RESOURCE_TYPE_STAGE_OUTPUT};
            for (int type : io) {
                check(Spvc.spvc_resources_get_resource_list_for_type(resources, type, ptr, count), label);
                for (int i = 0; i < (int)count.get(0); i++) {
                    SpvcReflectedResource r = SpvcReflectedResource.create(ptr.get(0) + (long)i * SpvcReflectedResource.SIZEOF);
                    varyings.put(r.nameString(), Spvc.spvc_compiler_get_decoration(compiler, r.id(), DECORATION_LOCATION));
                }
            }
            check(Spvc.spvc_compiler_rename_entry_point(compiler, "main", entry, model), label);
            check(Spvc.spvc_compiler_set_entry_point(compiler, entry, model), label);
            check(Spvc.spvc_compiler_compile(compiler, ptr), label);
            return MemoryUtil.memUTF8(ptr.get(0));
        } finally {
            if (context != 0L) {
                Spvc.spvc_context_destroy(context);
            }
            MemoryUtil.memFree(raw);
        }
    }

    /** The vertex outputs a fragment stage reads must sit at the same locations (shaderc maps them per stage in declaration order). */
    static void checkVaryings(final Pass pass, final Stage vs, final Stage fs) {
        for (var e : fs.varyings.entrySet()) {
            Integer at = vs.varyings.get(e.getKey());
            if (at == null || !at.equals(e.getValue())) {
                throw new IllegalStateException(pass.name() + ": varying " + e.getKey() + " is at " + e.getValue() + " in the fragment, " + at + " in the vertex stage");
            }
        }
    }

    /** Compares the std140 offsets this tool computed with the ones glslang gave the block (any stage that declares it). */
    static void verifyOffsets(final byte[] spirvBytes, final Map<String, Integer> offsets) {
        ByteBuffer raw = MemoryUtil.memAlloc(spirvBytes.length).put(spirvBytes).flip();
        long context = 0L;
        try (MemoryStack stack = MemoryStack.stackPush()) {
            PointerBuffer ptr = stack.callocPointer(1);
            check(Spvc.spvc_context_create(ptr), "verify");
            context = ptr.get(0);
            check(Spvc.spvc_context_parse_spirv(context, raw.asIntBuffer(), spirvBytes.length / 4, ptr), "verify");
            long ir = ptr.get(0);
            check(Spvc.spvc_context_create_compiler(context, Spvc.SPVC_BACKEND_NONE, ir, Spvc.SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, ptr), "verify");
            long compiler = ptr.get(0);
            check(Spvc.spvc_compiler_create_shader_resources(compiler, ptr), "verify");
            long resources = ptr.get(0);
            PointerBuffer count = stack.callocPointer(1);
            check(Spvc.spvc_resources_get_resource_list_for_type(resources, Spvc.SPVC_RESOURCE_TYPE_UNIFORM_BUFFER, ptr, count), "verify");
            if (count.get(0) != 1) {
                throw new IllegalStateException("expected one uniform block, found " + count.get(0));
            }
            SpvcReflectedResource r = SpvcReflectedResource.create(ptr.get(0));
            long type = Spvc.spvc_compiler_get_type_handle(compiler, r.base_type_id());
            int members = Spvc.spvc_type_get_num_member_types(type);
            if (members != offsets.size()) {
                throw new IllegalStateException("uniform block has " + members + " members, expected " + offsets.size());
            }
            IntBuffer off = stack.mallocInt(1);
            int index = 0;
            for (var e : offsets.entrySet()) {
                check(Spvc.spvc_compiler_type_struct_member_offset(compiler, type, index, off), "verify");
                if (off.get(0) != e.getValue()) {
                    throw new IllegalStateException("uniform " + e.getKey() + " at " + off.get(0) + ", computed " + e.getValue());
                }
                index++;
            }
            System.out.println("uniform block verified: " + members + " members");
        } finally {
            if (context != 0L) {
                Spvc.spvc_context_destroy(context);
            }
            MemoryUtil.memFree(raw);
        }
    }

    static void check(final int result, final String label) {
        if (result != Spvc.SPVC_SUCCESS) {
            throw new IllegalStateException(label + ": SPIRV-Cross error " + result);
        }
    }
}
