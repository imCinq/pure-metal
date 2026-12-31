package io.github.imcinq.puremetal.backend;

import com.mojang.renderpearl.api.pipeline.*;
import com.mojang.blaze3d.pipeline.GlslCompiler;
import com.mojang.blaze3d.pipeline.RenderPipeline;
import com.mojang.blaze3d.pipeline.ShaderSource;
import com.mojang.blaze3d.pipeline.ShaderSource.CachedIncludeSource;
import io.github.imcinq.puremetal.lod.LodTextureRepeat;
import java.nio.file.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import net.minecraft.client.renderer.ShaderDefines;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.resources.Identifier;
import net.minecraft.core.Direction;
import org.joml.Vector3f;
import io.github.imcinq.puremetal.perf.TerrainShaderProof;
import com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline.CreateInfo;

public class TestLodTextureShaders {
    static void check(boolean ok, String why) { if (!ok) throw new AssertionError(why); }
    /** The Metal device as GlslCompiler sees it (26.4 passes the DeviceInfo to every compile): zero-to-one depth, explicit depth invariance, draw parameters. */
    static final com.mojang.renderpearl.api.device.DeviceInfo DEVICE_INFO=new com.mojang.renderpearl.api.device.DeviceInfo("headless","Apple","test",true,"Metal",1,null,
        new com.mojang.renderpearl.api.device.DeviceFeatures(false,true,true,true,true,true,true,true,true),Set.of(),
        new com.mojang.renderpearl.api.device.HintsAndWorkarounds(false,false,true,false),com.mojang.renderpearl.api.device.DeviceType.INTEGRATED);
    /** A compiled stage as the game hands it to the backend (GpuDevice.createSpvModule), without a device. */
    record Module(String name,java.nio.ByteBuffer spv,ShaderType type,String entryPoint) implements SpvModule {
        public SpvModule.Reflection reflect() { throw new UnsupportedOperationException(); }
        public SpvModule.Reflection getReflectionInfoIfAvailable() { return null; }
        public void close() {}
    }
    static Module spv(GlslCompiler compiler,String name,String text,ShaderType type,ShaderDefines defines,ShaderSource source) throws Exception {
        return new Module(name,compiler.compileToSpv(name,text,type,defines,source,DEVICE_INFO),type,"main");
    }
    /** 26.4 vanilla terrain vertex pulling strides (RenderPipelines.terrain): 32 and 128 byte faces over the 16 byte RGBA32_UINT texel. */
    static ShaderDefines.Builder strides(ShaderDefines.Builder defines) {
        return defines.define("PER_FACE_INCREMENT",2).define("PER_BAKED_FACE_INCREMENT",8).define("PER_BAKED_FACE_VERTEX_INCREMENT",2);
    }
    static String resource(String path) {
        try (var in = TestLodTextureShaders.class.getResourceAsStream(path)) {
            return in == null ? null : new String(in.readAllBytes(), StandardCharsets.UTF_8);
        } catch (Exception e) { throw new RuntimeException(e); }
    }
    static class Source implements ShaderSource {
        Map<Identifier,CachedIncludeSource> includes = new HashMap<>();
        boolean custom;
        String customInclude;
        public String getShader(Identifier id, ShaderType type) {
            String text = resource("/assets/"+id.getNamespace()+"/shaders/"+id.getPath()+"."+(type == ShaderType.VERTEX ? "vsh" : "fsh"));
            if (text == null || !custom) return text;
            // A real math edit at the end of main (a comment alone is cosmetic and the canonical proof rightly accepts it).
            int end = text.lastIndexOf('}');
            return text.substring(0, end) + (type == ShaderType.VERTEX ? "    gl_Position.x += 0.0000001;\n" : "    if (gl_FragCoord.x < -1.0) discard;\n") + text.substring(end);
        }
        public CachedIncludeSource getInclude(Identifier id) {
            return includes.computeIfAbsent(id, key -> {
                String text = resource("/assets/"+key.getNamespace()+"/shaders/include/"+key.getPath()+(key.getPath().endsWith(".glsl")?"":".glsl"));
                if(text!=null && key.toString().equals(customInclude)) text += "\n// changed include";
                return text == null ? CachedIncludeSource.createError("Missing "+key) : CachedIncludeSource.create(key,text);
            });
        }
        public void close() { includes.values().forEach(CachedIncludeSource::close); }
    }
    static void rectangles() {
        for (Direction d : Direction.values()) for (int rotation=0;rotation<4;rotation++) for (int mirror=0;mirror<2;mirror++) {
            Vector3f[] p = new Vector3f[4]; long[] uv = new long[4];
            int[][] corners={{0,0},{0,1},{1,1},{1,0}};
            for(int i=0;i<4;i++) {
                float a=corners[i][0],b=corners[i][1], plane=d.getAxisDirection()==Direction.AxisDirection.POSITIVE?1:0;
                p[i]=switch(d.getAxis()) {case X->new Vector3f(plane,a,b);case Y->new Vector3f(a,plane,b);case Z->new Vector3f(a,b,plane);};
                if(mirror!=0) a=1-a;
                for(int r=0;r<rotation;r++) {float old=a;a=1-b;b=old;}
                float u=.25f+a*.25f,v=.5f+b*.25f;
                uv[i]=net.minecraft.client.model.geom.builders.UVPair.pack(u,v);
                long marked=LodTextureRepeat.mark(uv[i]);
                check(net.minecraft.client.model.geom.builders.UVPair.unpackU(marked)-2==u,"Marker must preserve UV");
                check(Float.floatToRawIntBits(net.minecraft.client.model.geom.builders.UVPair.unpackV(marked))==Float.floatToRawIntBits(v),"Marker must preserve V");
            }
            var q=new BakedQuad(p[0],p[1],p[2],p[3],uv[0],uv[1],uv[2],uv[3],d,null);
            check(LodTextureRepeat.rectangle(q,.25f,.5f,.5f,.75f),"Rotated/mirrored full sprite rejected");
            check(!LodTextureRepeat.rectangle(q,0,0,1,1),"Sub-sprite UV must not repeat");
        }
        System.out.println("PASS: all face axes, UV rotations/mirrors, marker preservation and sub-sprite rejection");
    }
    /** One compile input as the game builds it: the SPIR-V of both stages of the (patched) source with the pipeline's own defines. */
    static CreateInfo createInfo(RenderPipeline pipeline,ShaderSource source,GlslCompiler compiler) throws Exception {
        var id=pipeline.getShaders().get(ShaderType.VERTEX);
        var shaders=new ArrayList<SpvModule>();
        for(ShaderType type:List.of(ShaderType.VERTEX,ShaderType.FRAGMENT)) {
            String name=id.toString();
            shaders.add(spv(compiler,name,source.getShader(id,type),type,pipeline.getShaderDefines(),source));
        }
        return new CreateInfo(String.valueOf(pipeline.getLocation()),shaders,List.of(),List.of(),List.of(),0,DepthStencilState.DEFAULT,PolygonMode.FILL,true,List.of(),PrimitiveTopology.TRIANGLES,null);
    }
    /**
     * Fast Terrain proof acceptance of the patched programs (LOD patch + light packing patch, applied by LodTextureRepeat.wrap), end to end: the real
     * TerrainShaderProof.enter on the real compile input (SPIR-V compiled from the patched text) must accept every stock pipeline define set as relaxed
     * (a relaxed family state), and must refuse a changed shader text. Run with and without -Dpuremetal.canonicalOnly=true (the canonical program path alone).
     */
    static void proof() throws Exception {
        check(io.github.imcinq.puremetal.backend.FastTerrainMath.wanted(),"Fast Terrain math must be wanted for this test (macOS 15 or newer, no -Dpuremetal.fastTerrainMath=false)");
        int accepted=0;
        try(var compiler=new GlslCompiler()) {
            for(String name:List.of("minecraft:core/terrain","sodium:blocks/block_layer_opaque","minecraft:core/block")) {
                boolean sodium=name.startsWith("sodium:"), block=name.endsWith("block");
                for(String variant:List.of("solid","cutout","oit-alpha","multidraw","improved-fog")) {
                    if(block && variant.equals("multidraw")) continue;
                    var builder=RenderPipeline.builder().withLocation(Identifier.parse("puremetal:proof-"+name.replace(':','-').replace('/','-')+"-"+variant)).withVertexShader(Identifier.parse(name)).withFragmentShader(Identifier.parse(name))
                        .withBindGroupLayout(new BindGroupLayout(List.of())).withPrimitiveTopology(PrimitiveTopology.TRIANGLES);
                    if(!sodium && !block) builder.withShaderDefine("PER_FACE_INCREMENT",2).withShaderDefine("PER_BAKED_FACE_INCREMENT",8).withShaderDefine("PER_BAKED_FACE_VERTEX_INCREMENT",2);
                    if(variant.equals("multidraw") || (!sodium && !block)) builder.withShaderDefine("MULTIDRAW_TERRAIN");
                    if(variant.equals("improved-fog") && !block) builder.withShaderDefine("IMPROVED_FOG").withShaderDefine("CLOUDS_IN_FOG").withShaderDefine("CHECK_WATER_MASK");
                    if(variant.equals("cutout")) builder.withShaderDefine("ALPHA_CUTOUT",sodium?0.01f:0.5f);
                    if(variant.equals("oit-alpha")) builder.withShaderDefine("OIT_ALPHA_ONLY");
                    var pipeline=builder.build();
                    // Patched: the wrapper of the stock source (LOD, RGSS early-out and light packing patches).
                    try(var source=new Source()) {
                        ShaderSource wrapped=LodTextureRepeat.wrap(source);
                        String text=wrapped.getShader(Identifier.parse(name),ShaderType.FRAGMENT);
                        check(text.contains("pmPackLightAlpha")==!"false".equals(System.getProperty("puremetal.shadersLight")),"Light packing patch presence in "+name);
                        var info=createInfo(pipeline,wrapped,compiler);
                        try(var proof=TerrainShaderProof.enter(pipeline,wrapped,info)) {
                            check(TerrainShaderProof.relaxedFamily(info)!=null,"Fast Terrain proof must accept the patched "+name+" "+variant);
                        }
                        accepted++;
                    }
                    // Changed text (a custom shader): the proof must refuse it.
                    try(var source=new Source()) {
                        source.custom=true;
                        var info=createInfo(pipeline,source,compiler);
                        try(var proof=TerrainShaderProof.enter(pipeline,source,info)) {
                            check(TerrainShaderProof.relaxedFamily(info)==null,"Fast Terrain proof must refuse a changed "+name+" "+variant);
                        }
                    }
                }
            }
        }
        System.out.println("PASS Fast Terrain proof: "+accepted+" patched stock programs (vanilla terrain, vanilla block, Sodium; solid, cutout, OIT alpha, multidraw, improved fog) accepted as relaxed, changed text refused");
    }
    public static void main(String[] args) throws Exception {
        rectangles();
        check(io.github.imcinq.puremetal.perf.TerrainShaderProof.eligibleShape(DepthStencilState.DEFAULT,PrimitiveTopology.QUADS,PolygonMode.FILL),"Actual stock reverse-depth quad pipeline must be eligible");
        check(!io.github.imcinq.puremetal.perf.TerrainShaderProof.eligibleShape(DepthStencilState.DEFAULT,PrimitiveTopology.QUADS,PolygonMode.WIREFRAME),"Wireframe must fall back");
        check(!io.github.imcinq.puremetal.perf.TerrainShaderProof.eligibleShape(new DepthStencilState(CompareOp.GREATER_THAN_OR_EQUAL,true,1,0),PrimitiveTopology.QUADS,PolygonMode.FILL),"Depth bias must fall back");
        // GlslCompiler asks for backend workarounds; a stub avoids initializing a window/device.
        var deviceField=com.mojang.blaze3d.systems.RenderSystem.class.getDeclaredField("DEVICE");
        deviceField.setAccessible(true);
        var info=DEVICE_INFO;
        var stub=java.lang.reflect.Proxy.newProxyInstance(TestLodTextureShaders.class.getClassLoader(),
            new Class<?>[]{com.mojang.renderpearl.api.device.GpuDevice.class},(proxy,method,arguments)-> {
                if(method.getName().equals("getDeviceInfo")) return info;
                throw new AssertionError("Unexpected headless device call "+method);
            });
        deviceField.set(null,stub);
        proof();
        Path out=Path.of(args[0]); Files.createDirectories(out);
        var emptyBindings=new MetalPipeline.Bindings(new UniformType[0],new int[0],new int[0],new int[0],new int[0],new boolean[0]);
        try(var original=new Source(); var compiler=new GlslCompiler()) {
            ShaderSource source=LodTextureRepeat.wrap(original);
            check(LodTextureRepeat.ready(false)&&LodTextureRepeat.ready(true),"Stock sources must enable both prototypes");
            int variants=0;
            int waveFails=0;
            for(String name:List.of("minecraft:core/terrain","sodium:blocks/block_layer_opaque")) {
                boolean sodium=name.startsWith("sodium:"); Identifier id=Identifier.parse(name);
                for(String variant:List.of("solid","cutout","oit","bounds","transmit","improved")) for(ShaderType type:ShaderType.values()) {
                    if(sodium && variant.equals("improved")) continue; // Sodium 26.4 always sets its fog flags; vanilla adds them with Improved Fog on
                    var defines=ShaderDefines.builder();
                    if(!sodium) strides(defines).define("MULTIDRAW_TERRAIN");
                    if(variant.equals("cutout")) defines.define("ALPHA_CUTOUT",0.1f);
                    if(variant.equals("oit")) defines.define("OIT").define("OIT_ACCUMULATE").define("OIT_NUMBER_OF_DEPTH_BINS",8).define("OIT_TRANSMITTANCE_TARGET_COUNT",2);
                    // the two alpha-only OIT stages exactly as RenderPipelines defines them
                    if(variant.equals("bounds")||variant.equals("transmit")) defines.define("OIT").define("OIT_ALPHA_ONLY").define("OIT_NUMBER_OF_DEPTH_BINS",8).define("OIT_TRANSMITTANCE_TARGET_COUNT",2).define("ALPHA_CUTOUT",0.1f)
                        .define(variant.equals("bounds")?"OIT_DEPTH_BOUNDS":"OIT_TRANSMITTANCE");
                    if(variant.equals("improved")) defines.define("IMPROVED_FOG").define("CLOUDS_IN_FOG").define("CHECK_WATER_MASK").define("ALPHA_CUTOUT",0.5f);
                    String text=source.getShader(id,type);
                    check(text.contains("pmRepeatFace"),"Actual shader source was not patched");
                    try(var module=spv(compiler,name,text,type,defines.build(),source)) {
                        var msl=MetalShaderTranslator.translate(module,emptyBindings,false);
                        Files.writeString(out.resolve((sodium?"sodium":"vanilla")+"-"+variant+"-"+type.getName()+".metal"),msl.source());
                        boolean water=type==ShaderType.VERTEX ? io.github.imcinq.puremetal.visual.WaterMarkPatch.vertex(msl.source())!=null
                            : io.github.imcinq.puremetal.visual.WaterMarkPatch.fragment(msl.source(),false)!=null;
                        System.out.println((water?"PASS":"FAIL")+" water mark patch fits "+name+" "+variant+" "+type.getName());
                        waveFails+=water?0:1;
                        if(type==ShaderType.VERTEX && !variant.equals("oit") && !variant.equals("bounds") && !variant.equals("transmit")) {
                            boolean waves=io.github.imcinq.puremetal.visual.WavePatch.vertex(msl.source())!=null;
                            System.out.println((waves?"PASS":"FAIL")+" wave patch fits "+name+" "+variant);
                            waveFails+=waves?0:1;
                        }
                    }
                    variants++;
                }
            }
            System.out.println("PASS: "+variants+" actual vanilla/Sodium GLSL -> SPIR-V -> MSL variants");
            check(waveFails==0,"Waving Leaves and water mark patches must fit every packed terrain stage");
            // Export the exact helper in a small offscreen shader, not a separate reimplementation.
            String vertex="""
                #version 460
                layout(location=0) out vec3 localPos;
                layout(location=1) out vec2 uv;
                void main() {
                    vec2 corners[6]=vec2[](vec2(0,0),vec2(1,0),vec2(1,1),vec2(0,0),vec2(1,1),vec2(0,1));
                    vec2 p=corners[gl_VertexIndex]; localPos=vec3(p*2.0,0.0); uv=vec2(.25,.25)+p*.25;
                    gl_Position=vec4(p*2.0-1.0,0.0,1.0);
                }
                """;
            // Reference uses explicit unwrapped one-block UV gradients, wrapping only the sample coordinates.
            String functions="""
                vec4 sampleNearest(sampler2D t, vec2 uv, vec2 size) { return texture(t,uv); }
                vec4 sampleRGSS(sampler2D t, vec2 uv, vec2 size) { return texture(t,uv); }
                const bool PM_RGSS_EARLY_OUT = true;
                vec4 pmSampleRGSS(sampler2D t, vec2 uv, vec2 size) { return sampleRGSS(t,uv,size); }
                """;
            for(String mode:List.of("repeat","stretch","reference","rgss")) {
                String call=mode.equals("reference") ? "textureGrad(Atlas,vec2(.25)+fract(localPos.xy)*.25,dFdx(uv)*2.0,dFdy(uv)*2.0)"
                    : "pmSampleLod(Atlas,uv,vec2(1.0/64.0),"+mode.equals("rgss")+",localPos,"+(mode.equals("stretch")?"0u":"1u")+")";
                String fragment="#version 460\nlayout(binding=0) uniform sampler2D Atlas;\nlayout(location=0) in vec3 localPos;\nlayout(location=1) in vec2 uv;\nlayout(location=0) out vec4 color;\n"+functions+LodTextureRepeat.helper()+"\nvoid main(){color="+call+";}";
                for(ShaderType type:ShaderType.values()) try(var module=spv(compiler,"fixture",type==ShaderType.VERTEX?vertex:fragment,type,ShaderDefines.EMPTY,original)) {
                    var msl=MetalShaderTranslator.translate(module,emptyBindings,false);
                    Files.writeString(out.resolve("fixture-"+mode+"-"+type.getName()+".metal"),msl.source());
                }
            }
            // Optional before/after experiment uses the actual Sodium sampling functions, including RGSS.
            String referencePath=System.getProperty("puremetal.lodShaderReference");
            if(referencePath!=null) {
                String stock=original.getShader(Identifier.parse("sodium:blocks/block_layer_opaque"),ShaderType.FRAGMENT);
                String sampling=stock.substring(stock.indexOf("vec4 sampleNearest("),stock.indexOf("void main()"));
                String before=Files.readString(Path.of(referencePath));
                for(String scene:List.of("ordinary","repeat","mixed","degenerate")) {
                    String vs=vertex.replace("layout(location=1) out vec2 uv;", "layout(location=1) out vec2 uv;\nlayout(location=2) flat out uint repeatFace;");
                    String marker=scene.equals("ordinary")?"0u":scene.equals("mixed")?"uint(gl_VertexIndex/3)":"1u";
                    vs=vs.replace("gl_Position=", "repeatFace="+marker+"; gl_Position=");
                    if(scene.equals("degenerate")) vs=vs.replace("localPos=vec3(p*2.0,0.0)", "localPos=vec3(0.0)");
                    for(boolean rgss:List.of(false,true)) for(boolean old:List.of(true,false)) {
                        String name="perf-"+(old?"before":"after")+"-"+scene+"-"+(rgss?"rgss":"nearest");
                        String fs="#version 460\nlayout(binding=0) uniform sampler2D Atlas;\nlayout(location=0) in vec3 localPos;\nlayout(location=1) in vec2 uv;\nlayout(location=2) flat in uint repeatFace;\nlayout(location=0) out vec4 color;\n"
                            +sampling+(old?before:LodTextureRepeat.helper())+"\nvoid main(){color=pmSampleLod(Atlas,uv,vec2(1.0/64.0),"+rgss+",localPos,repeatFace);}";
                        for(ShaderType type:ShaderType.values()) try(var module=spv(compiler,name,type==ShaderType.VERTEX?vs:fs,type,ShaderDefines.EMPTY,original)) {
                            var msl=MetalShaderTranslator.translate(module,emptyBindings,false);
                            Files.writeString(out.resolve(name+"-"+type.getName()+".metal"),msl.source());
                        }
                    }
                }
                System.out.println("PASS: before/after GPU fixtures exported with actual Sodium nearest/RGSS functions");
            }
            // Issue #9 + full Sodium Extra support: Sodium Extra adds fog varyings at locations 4 and 5.
            // Both LOD/RGSS (relocated to free locations 6 and 8) and light packing (location 7) must apply and compile cleanly.
            try(var sodiumExtra=new Source() {
                @Override public String getShader(Identifier sid, ShaderType type) {
                    String text=super.getShader(sid,type);
                    if(text==null || !sid.equals(Identifier.parse("sodium:blocks/block_layer_opaque"))) return text;
                    String q=type==ShaderType.VERTEX?"out":"in";
                    return text.replace("void main() {","layout(location = 4) "+q+" float v_PlanarDistance;\nlayout(location = 5) "+q+" vec2 v_SodiumExtraCylindricalDistance;\nvoid main() {");
                }
            }) {
                var wrappedExtra=LodTextureRepeat.wrap(sodiumExtra);
                var sid=Identifier.parse("sodium:blocks/block_layer_opaque");
                String ev=wrappedExtra.getShader(sid,ShaderType.VERTEX), ef=wrappedExtra.getShader(sid,ShaderType.FRAGMENT);
                check(LodTextureRepeat.ready(true),"Sodium Extra (loc 4/5) must enable Sodium LOD markers via free varying locations");
                check(ev.contains("layout(location = 6) out vec3 pmLocalPos")&&ev.contains("layout(location = 8) flat out uint pmRepeatFace"),"Sodium Extra LOD varyings must relocate to 6 and 8");
                check(ev.contains("PM_LIGHT_PACK")&&ef.contains("pmPackLightAlpha"),"Sodium Extra (loc 4/5) must apply light packing patch");
                var defines=ShaderDefines.builder().build();
                for(ShaderType type:ShaderType.values()) {
                    try(var module=spv(compiler,"sodium:blocks/block_layer_opaque",type==ShaderType.VERTEX?ev:ef,type,defines,wrappedExtra)) {
                        var msl=MetalShaderTranslator.translate(module,emptyBindings,false);
                        check(msl.source().contains("function_constant(78)"),"Sodium Extra light-packed MSL must expose function_constant(78)");
                    }
                }
                System.out.println("PASS: Sodium Extra (loc 4/5) relocates LOD/RGSS to 6/8, keeps light packing at 7, and compiles to MSL with function_constant(78)");
            }
            // When LOD/RGSS is refused (e.g. a mod adding #define), light packing must still apply independently.
            try(var sodiumMacro=new Source() {
                @Override public String getShader(Identifier sid, ShaderType type) {
                    String text=super.getShader(sid,type);
                    if(text==null || !sid.equals(Identifier.parse("sodium:blocks/block_layer_opaque"))) return text;
                    return text.replace("void main() {","#define MOD_EXTRA 1\nvoid main() {");
                }
            }) {
                var wrappedMacro=LodTextureRepeat.wrap(sodiumMacro);
                var sid=Identifier.parse("sodium:blocks/block_layer_opaque");
                String mv=wrappedMacro.getShader(sid,ShaderType.VERTEX), mf=wrappedMacro.getShader(sid,ShaderType.FRAGMENT);
                check(!LodTextureRepeat.ready(true),"Mod #define must disable Sodium LOD markers");
                check(!mv.contains("pmRepeatFace")&&!mf.contains("pmRepeatFace"),"Mod #define must skip LOD patch");
                check(mv.contains("PM_LIGHT_PACK")&&mf.contains("pmPackLightAlpha"),"Mod #define must still apply light packing patch");
                System.out.println("PASS: Sodium shader with LOD refused still keeps light packing independently");
            }
            original.custom=true;
            var custom=new Source(); custom.custom=true;
            var fallback=LodTextureRepeat.wrap(custom);
            // Sodium: a comment-only edit is accepted by SodiumLodShape by design (v0.4.3), so only the vanilla program must fall back for a changed text.
            check(!LodTextureRepeat.ready(false),"Custom shader override must disable markers");
            var id=Identifier.parse("minecraft:core/terrain");
            check(fallback.getShader(id,ShaderType.VERTEX).equals(custom.getShader(id,ShaderType.VERTEX)),"Custom source changed");
            custom.close();
            System.out.println("PASS: custom shader override falls back unchanged");
        }
    }
}
