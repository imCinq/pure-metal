package io.github.imcinq.puremetal.backend;

import com.mojang.blaze3d.pipeline.GlslCompiler;
import com.mojang.blaze3d.pipeline.ShaderSource;
import com.mojang.blaze3d.pipeline.ShaderSource.CachedIncludeSource;
import com.mojang.renderpearl.api.pipeline.*;
import io.github.imcinq.puremetal.visual.DhShaderPatch;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.zip.ZipFile;
import net.minecraft.client.renderer.ShaderDefines;
import net.minecraft.resources.Identifier;

/**
 * Offline test of DhShaderPatch on the real DH Blaze3D terrain shaders: GLSL from the DH jar, compiled and translated exactly like the game (GlslCompiler,
 * MetalShaderTranslator), then patched. Writes stock and patched MSL to OUT_DIR for a Metal compile check (xcrun metal -c).
 * Usage (after ./gradlew compileJava): java -cp CLASSES:MC_CLASSPATH io.github.imcinq.puremetal.backend.TestDhShaderPatch OUT_DIR DH_JAR
 */
public final class TestDhShaderPatch {
    static final com.mojang.renderpearl.api.device.DeviceInfo DEVICE_INFO = new com.mojang.renderpearl.api.device.DeviceInfo("headless", "Apple", "test", true, "Metal", 1, null,
        new com.mojang.renderpearl.api.device.DeviceFeatures(false, true, true, true, true, true, true, true, true), java.util.Set.of(),
        new com.mojang.renderpearl.api.device.HintsAndWorkarounds(false, false, true, false), com.mojang.renderpearl.api.device.DeviceType.INTEGRATED);
    record Module(String name, java.nio.ByteBuffer spv, ShaderType type, String entryPoint) implements SpvModule {
        public SpvModule.Reflection reflect() { throw new UnsupportedOperationException(); }
        public SpvModule.Reflection getReflectionInfoIfAvailable() { return null; }
        public void close() {}
    }
    static Module spv(GlslCompiler compiler, String name, String text, ShaderType type, ShaderDefines defines, ShaderSource source) throws Exception {
        return new Module(name, compiler.compileToSpv(name, text, type, defines, source, DEVICE_INFO), type, "main");
    }

    public static void main(String[] args) throws Exception {
        var deviceField = com.mojang.blaze3d.systems.RenderSystem.class.getDeclaredField("DEVICE");
        deviceField.setAccessible(true);
        var info = DEVICE_INFO;
        deviceField.set(null, java.lang.reflect.Proxy.newProxyInstance(TestDhShaderPatch.class.getClassLoader(),
            new Class<?>[] {com.mojang.renderpearl.api.device.GpuDevice.class}, (proxy, method, arguments) -> {
                if (method.getName().equals("getDeviceInfo")) return info;
                throw new AssertionError("Unexpected headless device call " + method);
            }));
        Path out = Path.of(args[0]);
        Files.createDirectories(out);
        String vsh, fsh, decode;
        try (var zip = new ZipFile(args[1])) {
            var include = zip.getEntry("assets/distanthorizons/shaders/include/terrain_decode.glsl");
            decode = include == null ? null : new String(zip.getInputStream(include).readAllBytes(), StandardCharsets.UTF_8);
            vsh = new String(zip.getInputStream(zip.getEntry("assets/distanthorizons/shaders/terrain/blaze/vert.vsh")).readAllBytes(), StandardCharsets.UTF_8);
            fsh = new String(zip.getInputStream(zip.getEntry("assets/distanthorizons/shaders/terrain/blaze/frag.fsh")).readAllBytes(), StandardCharsets.UTF_8);
        }
        ShaderDefines defines = decode == null ? ShaderDefines.EMPTY : ShaderDefines.builder().define("DH_COMPILED_WITH_SHADERC").build();
        ShaderSource source = new ShaderSource() {
            private CachedIncludeSource cached;
            public String getShader(Identifier id, ShaderType type) { return type == ShaderType.VERTEX ? vsh : fsh; }
            public CachedIncludeSource getInclude(Identifier id) {
                if (decode == null || !id.toString().equals("distanthorizons:terrain_decode.glsl"))
                    throw new AssertionError("Unexpected include " + id);
                if (cached == null) cached = CachedIncludeSource.create(id, decode);
                return cached;
            }
            public void close() { if (cached != null) cached.close(); }
        };
        var bindings = new MetalPipeline.Bindings(new UniformType[0], new int[0], new int[0], new int[0], new int[0], new boolean[0]);
        String name = "distanthorizons:terrain/blaze";
        String vertex, fragment;
        try (source; var compiler = new GlslCompiler()) {
            try (var m = spv(compiler, name, vsh, ShaderType.VERTEX, defines, source)) {
                vertex = MetalShaderTranslator.translate(m, bindings, false).source();
            }
            try (var m = spv(compiler, name, fsh, ShaderType.FRAGMENT, defines, source)) {
                fragment = MetalShaderTranslator.translate(m, bindings, false).source();
            }
        }
        Files.writeString(out.resolve("dh-vertex.metal"), vertex);
        Files.writeString(out.resolve("dh-fragment.metal"), fragment);
        String patchedVertex = DhShaderPatch.vertex(vertex);
        String patchedFragment = DhShaderPatch.fragment(fragment, true);
        String legacyFragment = DhShaderPatch.fragment(fragment, false);
        check(patchedVertex != null, "vertex patch must fit " + args[1]);
        check(patchedVertex.contains(decode == null ? "in.materialNormalTile.x == 12u" : ".material == 12u"), "wrong water source");
        check(patchedFragment != null, "fragment patch (water material) must fit " + args[1]);
        check(legacyFragment != null, "fragment patch (no material) must fit " + args[1]);
        check(DhShaderPatch.vertex(patchedVertex) == null, "vertex patch must refuse already patched text");
        check(!legacyFragment.contains("pmDhWater"), "fragment without material must not decode the water bit");
        Files.writeString(out.resolve("dh-vertex-patched.metal"), patchedVertex);
        Files.writeString(out.resolve("dh-fragment-patched.metal"), patchedFragment);
        Files.writeString(out.resolve("dh-fragment-legacy.metal"), legacyFragment);
        System.out.println("PASS DH shader patch fits " + Path.of(args[1]).getFileName());
    }

    static void check(boolean ok, String why) {
        if (!ok) throw new AssertionError(why);
    }
}
