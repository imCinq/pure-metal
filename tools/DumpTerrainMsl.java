import java.nio.ByteBuffer;
import java.nio.IntBuffer;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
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
 * Headless (no game, no window): reproduces the GLSL -> SPIR-V -> SPIRV-Cross MSL translation Pure Metal applies to the
 * Sodium terrain shaders, using the same shaderc options as the frontend's GlslCompiler and the same SPIRV-Cross options
 * as MetalShaderTranslator. Needs only the LWJGL core, shaderc and spvc jars (plus macOS natives) on the class path.
 *
 * java -cp lwjgl.jar:lwjgl-shaderc.jar:lwjgl-spvc.jar:natives... tools/DumpTerrainMsl.java SODIUM_SHADER_DIR MC_INCLUDE_DIR OUT_DIR [vanilla]
 *   SODIUM_SHADER_DIR = assets/sodium/shaders extracted from the Sodium jar; MC_INCLUDE_DIR = directory holding oit.glsl.
 *   With "vanilla" the first argument is assets/minecraft/shaders (core/terrain.vsh/fsh, from the Minecraft client jar) and the
 *   second its include directory; that is what Pure Metal draws terrain with. Bindings: Globals 0, Projection 1, TerrainUniform 2,
 *   Fog 3 (buffers); Sampler0 texture 0 / sampler 0, Sampler2 texture 1 / sampler 1.
 */
public final class DumpTerrainMsl {
    /** The unified uniform order the frontend would produce for the Sodium terrain pipeline (vertex first, then fragment). */
    private static final List<String> ORDER = List.of("u_Globals", "u_SectionTimeInfo", "u_LightTex", "u_BlockTex");
    private static final Pattern INCLUDE = Pattern.compile("^\\s*#include\\s+<(\\w+):([\\w./]+)>\\s*$", Pattern.MULTILINE);

    /** earlyOut: also dump the fragment with the mod's bit identical RGSS early-out injected (a stronger baseline). */
    record Variant(String name, Map<String, String> defines, boolean earlyOut) {
    }

    private static boolean vanilla;

    /**
     * With -Dpm.lightpack=true (build/classes/java/main and build/resources/main on the class path) the opaque and cutout variants get the light packing patch
     * (lod/LightPackShaderPatch: light packing and Vibrant Visuals' G-buffer), as the game's opaque window draws them.
     */
    private static String lightPack(final String name, final String source, final boolean fragment) throws Exception {
        if (!Boolean.getBoolean("pm.lightpack") || !(name.contains("solid") || name.contains("cutout"))) {
            return source;
        }
        return (String) Class.forName("io.github.imcinq.puremetal.lod.LightPackShaderPatch").getMethod("patch", String.class, boolean.class, boolean.class)
            .invoke(null, source, !vanilla, !fragment);
    }

    /** Vanilla core/terrain with MULTIDRAW_TERRAIN (chunk position and visibility are vertex attributes), plain and with the RGSS early-out. */
    private static void mainVanilla(final Path shaders, final Path include, final Path out) throws Exception {
        String flags = "MULTIDRAW_TERRAIN,USE_FOG";
        List<Variant> variants = List.of(
            new Variant("vsolid", def(flags), false), new Variant("vsolid-eo", def(flags), true),
            new Variant("vcutout", def(flags + ",ALPHA_CUTOUT=0.5"), false), new Variant("vcutout-eo", def(flags + ",ALPHA_CUTOUT=0.5"), true),
            // the translucent shapes that draw water: classic, and the three OIT stages (RenderPipelines.OIT_*_SNIPPET defines)
            new Variant("vtrans", def(flags + ",ALPHA_CUTOUT=0.1"), false),
            new Variant("voit-bounds", def(flags + ",ALPHA_CUTOUT=0.1,OIT,OIT_WAVELET_RANK=2,OIT_COEFF_COUNT=8,OIT_COEFF_ATTACHMENT_COUNT=2,OIT_ALPHA_ONLY,OIT_DEPTH_BOUNDS"), false),
            new Variant("voit-trans", def(flags + ",ALPHA_CUTOUT=0.1,OIT,OIT_WAVELET_RANK=2,OIT_COEFF_COUNT=8,OIT_COEFF_ATTACHMENT_COUNT=2,OIT_ALPHA_ONLY,OIT_TRANSMITTANCE"), false),
            new Variant("voit-acc", def(flags + ",ALPHA_CUTOUT=0.1,OIT,OIT_WAVELET_RANK=2,OIT_COEFF_COUNT=8,OIT_COEFF_ATTACHMENT_COUNT=2,OIT_ACCUMULATE"), false));
        for (Variant v : variants) {
            for (boolean fragment : new boolean[] {false, true}) {
                String source = inline(Files.readString(shaders.resolve("core/terrain." + (fragment ? "fsh" : "vsh"))), shaders, include);
                if (fragment && v.earlyOut()) {
                    String early = Files.readString(Path.of("src/main/resources/assets/puremetal/shaders/rgss_early_out_vanilla.glsl"));
                    String old = "(UseRgss == 1 ? sampleRGSS(Sampler0, texCoord0, 1.0f / TextureSize) : sampleNearest(Sampler0, texCoord0, 1.0f / TextureSize))";
                    if (!source.contains(old)) {
                        throw new IllegalStateException("vanilla sample expression not found");
                    }
                    source = source.replace("void main() {", early + "\nvoid main() {").replace(old, old.replace("sampleRGSS(", "pmSampleRGSS("));
                }
                byte[] spirv = compile(lightPack(v.name(), source, fragment), fragment, v.defines());
                Files.writeString(out.resolve(v.name() + (fragment ? "-fragment.metal" : "-vertex.metal")), translate(spirv, fragment));
            }
            System.out.println("dumped " + v.name());
        }
    }

    public static void main(final String[] args) throws Exception {
        if (args.length > 3 && args[3].equals("vanilla")) {
            vanilla = true;
            Path out = Path.of(args[2]);
            Files.createDirectories(out);
            mainVanilla(Path.of(args[0]), Path.of(args[1]), out);
            return;
        }
        Path sodium = Path.of(args[0]);
        Path mc = Path.of(args[1]);
        Path out = Path.of(args[2]);
        Files.createDirectories(out);
        String flags = "MULTIDRAW_TERRAIN,USE_VERTEX_COMPRESSION";
        List<Variant> variants = List.of(
            new Variant("solid-fog", def(flags + ",USE_FOG"), false),
            new Variant("solid-fog-eo", def(flags + ",USE_FOG"), true),
            new Variant("cutout-fog", def(flags + ",USE_FOG,ALPHA_CUTOUT=0.5"), false),
            new Variant("cutout-fog-eo", def(flags + ",USE_FOG,ALPHA_CUTOUT=0.5"), true),
            new Variant("cutout01-fog", def(flags + ",USE_FOG,ALPHA_CUTOUT=0.1"), false),
            new Variant("trans-fog", def(flags + ",USE_FOG"), false),
            new Variant("oit-bounds", def(flags + ",USE_FOG,OIT,OIT_WAVELET_RANK=2,OIT_COEFF_COUNT=8,OIT_COEFF_ATTACHMENT_COUNT=2,OIT_ALPHA_ONLY,OIT_DEPTH_BOUNDS"), false),
            new Variant("oit-trans", def(flags + ",USE_FOG,OIT,OIT_WAVELET_RANK=2,OIT_COEFF_COUNT=8,OIT_COEFF_ATTACHMENT_COUNT=2,OIT_ALPHA_ONLY,OIT_TRANSMITTANCE"), false),
            new Variant("oit-acc", def(flags + ",USE_FOG,OIT,OIT_WAVELET_RANK=2,OIT_COEFF_COUNT=8,OIT_COEFF_ATTACHMENT_COUNT=2,OIT_ACCUMULATE"), false));
        for (Variant v : variants) {
            for (boolean fragment : new boolean[] {false, true}) {
                String path = "blocks/block_layer_opaque." + (fragment ? "fsh" : "vsh");
                String source = inline(Files.readString(sodium.resolve(path)), sodium, mc);
                if (fragment && v.earlyOut()) {
                    String early = Files.readString(Path.of("src/main/resources/assets/puremetal/shaders/rgss_early_out_sodium.glsl"));
                    source = source.replace("void main() {", early + "\nvoid main() {");
                    source = source.replace("u_UseRGSS ? sampleRGSS(u_BlockTex", "u_UseRGSS ? pmSampleRGSS(u_BlockTex");
                }
                byte[] spirv = compile(lightPack(v.name(), source, fragment), fragment, v.defines());
                String msl = translate(spirv, fragment);
                Files.writeString(out.resolve(v.name() + (fragment ? "-fragment.metal" : "-vertex.metal")), msl);
            }
            System.out.println("dumped " + v.name());
        }
    }

    private static Map<String, String> def(final String list) {
        java.util.LinkedHashMap<String, String> map = new java.util.LinkedHashMap<>();
        for (String item : list.split(",")) {
            String[] kv = item.split("=", 2);
            map.put(kv[0], kv.length > 1 ? kv[1] : "");
        }
        return map;
    }

    private static String inline(final String text, final Path sodium, final Path mc) throws Exception {
        Matcher m = INCLUDE.matcher(text);
        StringBuilder sb = new StringBuilder();
        while (m.find()) {
            Path file = m.group(1).equals("sodium") ? sodium.resolve("include").resolve(m.group(2)) : mc.resolve(m.group(2));
            // Every include must exist: a skipped one silently drops code (the OIT stages' depth output was missed that way).
            if (!Files.exists(file)) {
                throw new IllegalStateException("missing include " + m.group(0).trim() + " (MC_INCLUDE_DIR must hold every minecraft include, oit*.glsl too)");
            }
            String body = inline(Files.readString(file), sodium, mc);
            m.appendReplacement(sb, Matcher.quoteReplacement(body));
        }
        m.appendTail(sb);
        return sb.toString();
    }

    private static byte[] compile(final String source, final boolean fragment, final Map<String, String> defines) {
        long compiler = Shaderc.shaderc_compiler_initialize();
        long options = Shaderc.shaderc_compile_options_initialize();
        // Mirrors GlslCompiler.createBaseShaderOptions: Vulkan 1.2, auto bound uniforms, debug info, no optimization.
        Shaderc.shaderc_compile_options_set_target_env(options, 0, 4202496);
        Shaderc.shaderc_compile_options_set_auto_bind_uniforms(options, true);
        Shaderc.shaderc_compile_options_set_preserve_bindings(options, false);
        Shaderc.shaderc_compile_options_set_generate_debug_info(options);
        Shaderc.shaderc_compile_options_set_optimization_level(options, 0);
        // The device macros GlslCompiler adds on the Metal device (CanonicalTerrainPins.TABLE_MACROS): explicit depth invariance makes the OIT stages
        // write gl_FragDepth.
        Shaderc.shaderc_compile_options_add_macro_definition(options, "RENDERPEARL_DEPTH_IS_ZERO_TO_ONE", "");
        Shaderc.shaderc_compile_options_add_macro_definition(options, "RENDERPEARL_EXPLICIT_DEPTH_INVARIANCE", "");
        Shaderc.shaderc_compile_options_add_macro_definition(options, "RENDERPEARL_INSTANCE_INDEX_INCLUDES_BASE_INSTANCE", "");
        for (var e : defines.entrySet()) {
            Shaderc.shaderc_compile_options_add_macro_definition(options, e.getKey(), e.getValue());
        }
        long result = Shaderc.shaderc_compile_into_spv(compiler, source, fragment ? Shaderc.shaderc_glsl_fragment_shader : Shaderc.shaderc_glsl_vertex_shader,
            vanilla ? "terrain" : "block_layer_opaque", "main", options);
        if (Shaderc.shaderc_result_get_compilation_status(result) != Shaderc.shaderc_compilation_status_success) {
            throw new IllegalStateException(Shaderc.shaderc_result_get_error_message(result));
        }
        ByteBuffer bytes = Shaderc.shaderc_result_get_bytes(result);
        byte[] copy = new byte[bytes.remaining()];
        bytes.get(copy);
        Shaderc.shaderc_result_release(result);
        Shaderc.shaderc_compile_options_release(options);
        Shaderc.shaderc_compiler_release(compiler);
        return copy;
    }

    private static String translate(final byte[] spirvBytes, final boolean fragment) {
        int model = fragment ? 4 : 0;
        ByteBuffer raw = MemoryUtil.memAlloc(spirvBytes.length).put(spirvBytes).flip();
        IntBuffer spirv = raw.asIntBuffer();
        long context = 0L;
        try (MemoryStack stack = MemoryStack.stackPush()) {
            PointerBuffer ptr = stack.callocPointer(1);
            check(Spvc.spvc_context_create(ptr));
            context = ptr.get(0);
            check(Spvc.spvc_context_parse_spirv(context, spirv, spirv.remaining(), ptr));
            long ir = ptr.get(0);
            check(Spvc.spvc_context_create_compiler(context, Spvc.SPVC_BACKEND_MSL, ir, Spvc.SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, ptr));
            long compiler = ptr.get(0);
            check(Spvc.spvc_compiler_create_compiler_options(compiler, ptr));
            long options = ptr.get(0);
            // Same options as MetalShaderTranslator (non point pipeline).
            Spvc.spvc_compiler_options_set_uint(options, Spvc.SPVC_COMPILER_OPTION_MSL_VERSION, 30000);
            Spvc.spvc_compiler_options_set_uint(options, Spvc.SPVC_COMPILER_OPTION_MSL_PLATFORM, Spvc.SPVC_MSL_PLATFORM_MACOS);
            Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_MSL_TEXTURE_BUFFER_NATIVE, true);
            Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_MSL_ENABLE_POINT_SIZE_BUILTIN, false);
            Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_MSL_ENABLE_POINT_SIZE_DEFAULT, false);
            if (!fragment) {
                Spvc.spvc_compiler_options_set_bool(options, Spvc.SPVC_COMPILER_OPTION_FLIP_VERTEX_Y, true);
            }
            check(Spvc.spvc_compiler_install_compiler_options(compiler, options));

            check(Spvc.spvc_compiler_create_shader_resources(compiler, ptr));
            long resources = ptr.get(0);
            PointerBuffer count = stack.callocPointer(1);
            SpvcMslResourceBinding binding = SpvcMslResourceBinding.calloc(stack);
            List<String> seen = new ArrayList<>();
            int[] types = {Spvc.SPVC_RESOURCE_TYPE_UNIFORM_BUFFER, Spvc.SPVC_RESOURCE_TYPE_SAMPLED_IMAGE};
            for (int type : types) {
                check(Spvc.spvc_resources_get_resource_list_for_type(resources, type, ptr, count));
                for (int i = 0; i < (int) count.get(0); i++) {
                    SpvcReflectedResource r = SpvcReflectedResource.create(ptr.get(0) + (long) i * SpvcReflectedResource.SIZEOF);
                    String name = r.nameString();
                    int glslangBinding = Spvc.spvc_compiler_get_decoration(compiler, r.id(), 33);
                    if (vanilla) {
                        System.out.println("  " + (fragment ? "fragment" : "vertex") + " resource " + name + " glslang binding " + glslangBinding);
                    } else if (ORDER.indexOf(name) < 0 && !name.startsWith("Oit") && !name.startsWith("Coeff") && !name.contains("Depth") && !name.equals("Projection")) {
                        throw new IllegalStateException("unexpected resource " + name);
                    }
                    // Counters like MetalPipeline.Bindings.of: buffers, textures (incl. texel buffers) and samplers count separately.
                    boolean ubo = type == Spvc.SPVC_RESOURCE_TYPE_UNIFORM_BUFFER;
                    int buffer = vanilla && ubo ? vanillaBuffer(name) : 0;
                    int texture = vanilla ? (ubo ? 0 : vanillaTexture(name)) : textureIndex(name);
                    int sampler = vanilla ? (ubo ? 0 : vanillaTexture(name)) : samplerIndex(name);
                    Spvc.spvc_msl_resource_binding_init(binding);
                    binding.stage(model).desc_set(0).binding(glslangBinding).msl_buffer(buffer).msl_texture(texture).msl_sampler(sampler);
                    check(Spvc.spvc_compiler_msl_add_resource_binding(compiler, binding));
                    seen.add(name + "=set0/binding" + glslangBinding + " tex" + texture + " smp" + sampler);
                }
            }
            Spvc.spvc_msl_resource_binding_init(binding);
            binding.stage(model).desc_set(Spvc.SPVC_MSL_PUSH_CONSTANT_DESC_SET).binding(Spvc.SPVC_MSL_PUSH_CONSTANT_BINDING).msl_buffer(15);
            check(Spvc.spvc_compiler_msl_add_resource_binding(compiler, binding));
            check(Spvc.spvc_compiler_set_entry_point(compiler, "main", model));
            check(Spvc.spvc_compiler_compile(compiler, ptr));
            return MemoryUtil.memUTF8(ptr.get(0));
        } finally {
            if (context != 0L) {
                Spvc.spvc_context_destroy(context);
            }
            MemoryUtil.memFree(raw);
        }
    }

    private static int vanillaBuffer(final String name) {
        return switch (name) {
            case "Globals" -> 0;
            case "Projection" -> 1;
            case "TerrainUniform" -> 2;
            case "Fog" -> 3;
            default -> 4; // the OIT stages' extra buffers (binding indices do not matter for a compile check)
        };
    }

    private static int vanillaTexture(final String name) {
        return switch (name) {
            case "Sampler0" -> 0;
            case "Sampler2" -> 1;
            default -> 2; // the OIT stages' depth bounds and coefficient samplers
        };
    }

    /** u_Globals is the only uniform buffer (buffer 0); textures are numbered in ORDER among non-buffer uniforms. */
    private static int textureIndex(final String name) {
        return switch (name) {
            case "u_SectionTimeInfo" -> 0;
            case "u_LightTex" -> 1;
            case "u_BlockTex" -> 2;
            default -> 0;
        };
    }

    private static int samplerIndex(final String name) {
        return switch (name) {
            case "u_LightTex" -> 0;
            case "u_BlockTex" -> 1;
            default -> 0;
        };
    }

    private static void check(final int result) {
        if (result != Spvc.SPVC_SUCCESS) {
            throw new IllegalStateException("SPIRV-Cross error " + result);
        }
    }
}
