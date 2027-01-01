package io.github.imcinq.puremetal.perf;

import com.mojang.blaze3d.pipeline.RenderPipeline;
import com.mojang.blaze3d.pipeline.ShaderSource;
import com.mojang.renderpearl.api.pipeline.ShaderType;
import com.mojang.renderpearl.api.pipeline.DepthStencilState;
import com.mojang.renderpearl.api.pipeline.CompareOp;
import com.mojang.renderpearl.api.pipeline.PrimitiveTopology;
import com.mojang.renderpearl.api.pipeline.PolygonMode;
import com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline.CreateInfo;
import io.github.imcinq.puremetal.backend.FastTerrainMath;
import io.github.imcinq.puremetal.lod.LodTextureRepeat;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.HexFormat;
import java.util.Map;
import net.minecraft.resources.Identifier;
import org.lwjgl.util.shaderc.ShadercIncludeResult;

/** Per-compilation proof of the pinned stock vertex transform, including all its transitive includes. */
public final class TerrainShaderProof implements AutoCloseable {
    private static final ThreadLocal<Integer> CURRENT=ThreadLocal.withInitial(()->0);
    private final int previous;
    private final Accepted previousRelaxed;
    /**
     * The exact compile input (CreateInfo) the proof was made for, with its family state; the backend only trusts it for that same object.
     * relaxed: the pipeline may compile relaxed. Otherwise it was refused (it compiles strict and waits for the family switch).
     */
    private record Accepted(CreateInfo info,FamilyState family,boolean relaxed) {}
    private static final ThreadLocal<Accepted> RELAXED=new ThreadLocal<>();
    /** Why a family is (turning) strict, in the words the settings page and F3 use. */
    public enum Why {PACK,SODIUM_VERSION,OTHER}
    /** A relaxed terrain pipeline of a family, which has to build a strict variant before the family can switch. */
    public interface Member {
        /** Start building the strict variant in the background (idempotent, quick). */
        void prepareStrict();
        /** The strict variant is built or its build failed (a failed member stays undrawn after the switch). */
        boolean strictDone();
    }
    /**
     * Math mode of one shader family for one resource generation, shared by every terrain pipeline of it. Relaxed pipelines draw relaxed until a member is refused.
     * Then the family only requests a switch: every relaxed member builds its strict variant in the background while it keeps drawing relaxed, and once all are
     * done the switch is published at the next frame boundary ({@link TerrainShaderProof#frameBoundary}) for all of them at once, so no frame mixes modes and
     * nothing blinks. Refused pipelines (compiled strict) wait for that same switch. A new resource generation (new ShaderSource) starts a fresh state.
     */
    public static final class FamilyState {
        private final String shader;
        private final boolean sodium;
        private volatile boolean requested;
        private volatile boolean published;
        private volatile boolean retired;
        private volatile Why why=Why.OTHER;
        private volatile String because;
        private volatile int generation;
        private final java.util.concurrent.CopyOnWriteArrayList<Member> members=new java.util.concurrent.CopyOnWriteArrayList<>();
        FamilyState(String shader,boolean sodium) {this.shader=shader;this.sodium=sodium;}
        /** The mode every draw of this family uses right now: true once the switch to strict math was published. Changes only at frame boundaries. */
        public boolean strict() {return published;}
        public boolean requested() {return requested;}
        public Why why() {return why;}
        public int relaxedMembers() {return members.size();}
        /** Registers a relaxed pipeline; if a switch is already requested it starts building its strict variant at once. */
        public void register(Member member) {
            members.add(member);
            if(requested) member.prepareStrict();
        }
        public void removeOnStrict(Member member) {
            members.remove(member);
            dispose();
        }
        /** Compilations that took this state in generation() and have not finished yet (they may still register a member or request the switch). */
        private final java.util.concurrent.atomic.AtomicInteger inFlight=new java.util.concurrent.atomic.AtomicInteger();
        /** A compilation takes this state; a retired state that was already dropped from ACTIVE (a late compile of an old generation) is polled again. */
        synchronized void takeCompile() {
            inFlight.incrementAndGet();
            ACTIVE.addIfAbsent(this);
        }
        void releaseCompile() {
            inFlight.decrementAndGet();
            dispose();
        }
        /**
         * Stops polling a retired state only when nothing can need it any more: no compilation in flight, no member, and no switch left to publish
         * (a refused pipeline of the old generation may still wait for it, so a requested switch is published first).
         */
        private synchronized void dispose() {
            if(retired && inFlight.get()==0 && members.isEmpty() && (!requested || published)) ACTIVE.remove(this);
        }
        synchronized void request(String reason,Why kind) {
            if(requested) return;
            because=reason;
            why=kind;
            requested=true;
            LOGGER.warn("Pure Metal: terrain shader family {} will switch to strict math ({}); relaxed pipelines build their strict variants first, then all switch at one frame boundary",shader,reason);
            for(Member member:members) {
                try {member.prepareStrict();} catch(RuntimeException failed) {LOGGER.error("Pure Metal: strict family member failed",failed);}
            }
        }
        /**
         * Render thread, once per frame: publish the switch when every relaxed member has its strict variant. A compilation still in flight may yet
         * register a relaxed member (it was accepted before the request), so nothing is published until none is left.
         */
        void poll() {
            if(published || !requested || inFlight.get()!=0) return;
            for(Member member:members) if(!member.strictDone()) return;
            generation++;
            published=true;
            LOGGER.info("Pure Metal: terrain shader family {} is strict now (generation {}, {} relaxed pipeline(s) switched together)",shader,generation,members.size());
            dispose();
        }
        void retire() {retired=true;dispose();}
    }
    /** Every family state that may still have to publish a switch (the current generations and retired ones that still have pipelines). */
    private static final java.util.concurrent.CopyOnWriteArrayList<FamilyState> ACTIVE=new java.util.concurrent.CopyOnWriteArrayList<>();
    /** One resource generation of a family: its source identity, family state and stock proof. */
    private static final class Generation {
        final java.lang.ref.WeakReference<ShaderSource> source;
        final FamilyState state;
        private Boolean stock;
        /** Canonical program verdicts of this resource generation, per define set (both stages): computed once, not per pipeline or frame. */
        private final Map<String,Boolean> canonical=new java.util.HashMap<>();
        Generation(ShaderSource source,FamilyState state) {this.source=new java.lang.ref.WeakReference<>(source);this.state=state;}
        synchronized boolean stock(Family family,ShaderSource original) throws Exception {
            if(stock==null) {
                stock=sourceStock(family,original);
                if(stock) LOGGER.info("Pure Metal: terrain shader family {} accepted as stock by text hashes",family.shader());
            }
            return stock;
        }
        /** The canonical program verdict for one define set; computed by {@code proof} the first time only. A failure is a refusal. */
        synchronized boolean canonical(String key,java.util.concurrent.Callable<Boolean> proof) {
            Boolean known=canonical.get(key);
            if(known==null) {
                try {known=proof.call();} catch(Throwable failed) {
                    LOGGER.info("Pure Metal: canonical program proof failed, strict math kept: {}",failed.toString());
                    known=false;
                }
                canonical.put(key,known);
            }
            return known;
        }
    }
    /**
     * The resource generations of each family whose ShaderSource is still alive, newest last. Every live source keeps its own state: lazy compiles of the
     * old pipeline cache (Sodium's terrain pipelines, for one) can still run while a reload compiles with the new source, and must not split either generation.
     */
    private static final java.util.concurrent.ConcurrentHashMap<Identifier,java.util.List<Generation>> GENERATIONS=new java.util.concurrent.ConcurrentHashMap<>();
    private static Generation generation(Family family,ShaderSource original) {
        synchronized(family) {
            java.util.List<Generation> known=GENERATIONS.computeIfAbsent(family.shader(),id->new java.util.concurrent.CopyOnWriteArrayList<>());
            // A collected source can never be compiled again: retire its state first (it stays in ACTIVE only as long as it is needed), then forget it.
            known.removeIf(old->{
                if(old.source.get()!=null) return false;
                old.state.retire();
                return true;
            });
            Generation current=null;
            for(Generation candidate:known) if(candidate.source.get()==original) current=candidate;
            if(current==null) {
                // A resource reload (new ShaderSource): fresh state, so removing a shader changing pack restores relaxed math without a restart.
                for(Generation old:known) old.state.retire();
                current=new Generation(original,new FamilyState(family.shader().toString(),family.shader().getNamespace().equals("sodium")));
                known.add(current);
            }
            // Taken under the state lock that dispose() holds: a state with a compilation in flight is never dropped from ACTIVE until that compilation ends.
            current.state.takeCompile();
            return current;
        }
    }

    private static volatile boolean stockTerrain;

    /** Only use tight CPU bounds while the current vanilla terrain family has a verified transform. */
    public static boolean stockTerrain() {
        return stockTerrain;
    }

    /** Called once per frame on the render thread, before any pass: publishes pending family switches (see {@link FamilyState}). */
    public static void frameBoundary() {
        boolean verified = false;
        boolean ambiguous = false;
        for (FamilyState state : ACTIVE) {
            state.poll();
            if (!state.retired && "minecraft:core/terrain".equals(state.shader)) {
                // Multiple generations can coexist during a resource reload. Fail open until all agree.
                if (state.requested() || state.relaxedMembers() == 0) ambiguous = true;
                else verified = true;
            }
        }
        stockTerrain = verified && !ambiguous;
    }
    /** The family states of the current resource generation, for the status line. */
    public static java.util.List<FamilyState> currentStates() {
        java.util.ArrayList<FamilyState> states=new java.util.ArrayList<>();
        for(java.util.List<Generation> known:GENERATIONS.values()) {
            Generation newest=null;
            for(Generation generation:known) newest=generation;
            if(newest!=null) states.add(newest.state);
        }
        return states;
    }
    /** The extra includes the OIT variants pull in (Minecraft 26.4); with VANILLA they cover everything minecraft:core/terrain can reach. */
    private static final Map<String,String> OIT=Map.of(
        "minecraft:oit_common.glsl","185013044cdafed496acb7ba64866ea062238e451b92e3f522978165452d1a10",
        "minecraft:oit_depth_sample.glsl","e4ea8a95c944c429980a7ec5febe91afba79cb1ca93fc4507d8fc9e59f7d3778",
        "minecraft:oit_depth_bounds.glsl","892f076e405e784f44da5f1a59c4aedeffe45b6a1b56ef733ff515c3218c4a04",
        "minecraft:oit_add_transmittance.glsl","a8e12643acee288d1c627bfd5a4e2ed17b29ca2d35e16e949c9f380573816979",
        "minecraft:oit_sample.glsl","b76ae2e9c00532720fe2d32a7dc0543ef6a1ebb75ac7d7c558576c7aa6677bfd");
    /** Minecraft 26.4 core/terrain (vertex pulling from TerrainVertexBuffer): the includes it reaches besides the OIT ones. */
    private static final Map<String,String> VANILLA=Map.of(
        "minecraft:chunksection.glsl","88374e98f1554e574697efb938acb3b841e4ea9a936f451c24b6cf102874d6ac",
        "minecraft:terrainglobals.glsl","92fce71e096e2bab975c192b0b52c433a1fe2694c13259e2d4654bde3814aac9",
        "minecraft:sample_lightmap.glsl","f0e64544b55cbfb634bc3b38980c115529b4c2a38643c58888a45d81f9fb93dc",
        "minecraft:projection.glsl","54ad58fcd6b3811992a9432628dba49900b2d9d33e075424224b0e7f0603818e",
        "minecraft:globals.glsl","85784f154ace14501ff33310a69b48e6d01f3af30b52444ce6192b9049be1060",
        "minecraft:fog.glsl","c96edf62b3dca66b2dc314516b0cd74f2e12fbe7514342e28a5440ad8dfc49be",
        "minecraft:texture_sampling.glsl","ffd52a2ed71dc43f83295c71ba7648e20b5b81d3ae43b8d64b027b1881c55c7b",
        "minecraft:oit.glsl","605438be7e9c26256af745dd61e1a59f18c1c1bb66969b1a42cafea794af774e");
    /** Vanilla core/block (the solid_block, cutout_block and translucent_block pipelines): the includes it reaches besides the OIT ones. */
    private static final Map<String,String> BLOCK=Map.of(
        "minecraft:fog.glsl","c96edf62b3dca66b2dc314516b0cd74f2e12fbe7514342e28a5440ad8dfc49be",
        "minecraft:dynamictransforms.glsl","13db01aebd7ceeabf7769b1d60d0d5691f88072f302350ca2499f5d962237c7a",
        "minecraft:projection.glsl","54ad58fcd6b3811992a9432628dba49900b2d9d33e075424224b0e7f0603818e",
        "minecraft:sample_lightmap.glsl","f0e64544b55cbfb634bc3b38980c115529b4c2a38643c58888a45d81f9fb93dc",
        "minecraft:oit.glsl","605438be7e9c26256af745dd61e1a59f18c1c1bb66969b1a42cafea794af774e");
    /** TerrainRenderPipelineVariant cutout threshold of Minecraft 26.4 (CUTOUT 0.5, TRANSLUCENT 0.1). Re-check on a version bump. */
    private static final float VANILLA_CUTOUT_ALPHA=0.5F;
    /** Pinned stock text of one shader family version: both stages and every include they reach. */
    private record Variant(String vertexHash,String fragmentHash,Map<String,String> includes) {}
    /** A terrain shader family: one shader id (vertex and fragment share it), the ALPHA_CUTOUT values its pipelines use, and the stock versions known. */
    private record Family(Identifier shader,float[] alphaCutouts,Variant[] variants) {}
    /** ALPHA_CUTOUT: RenderPipelines threshold for cutout terrain / cutout_block (0.5) and its default for translucent and OIT terrain (0.1). */
    private static final float[] VANILLA_ALPHAS={VANILLA_CUTOUT_ALPHA,0.1F};
    /** Sodium 0.9.x pipelines (SodiumTerrainPipelines): cutout 0.5, translucent 0.01. */
    private static final float[] SODIUM_ALPHAS={VANILLA_CUTOUT_ALPHA,0.01F};
    /**
     * Sodium mc26.4-0.9.4: block_layer_opaque.vsh and the sodium includes are the 26.3 0.9.4-beta.2 text; the fragment shader adds the 26.4 IMPROVED_FOG,
     * CLOUDS_IN_FOG and CHECK_WATER_MASK paths and now reaches minecraft:projection.glsl. Sodium builds for older Minecraft versions cannot load on 26.4.
     */
    private static final Map<String,String> SODIUM_094=Map.of(
        "sodium:chunk_vertex.glsl","f81998545f37971d167e079b0ea78dee9ae99b660bbf7053053dcfd11e06a793",
        "sodium:fog.glsl","227b3af21c134de0285c2b77a1e444a1c78c3f69de021c8dd0d7170e2c2bc0a6",
        "sodium:globals.glsl","bd44a4ef22ba629caf0c8f887807c340112635d464dc08bc04cfa88d88cfc518",
        "sodium:chunk_material.glsl","456e00dc7904a2e003fe4e1f06b2023bc3189cb7259fec77ba3e854fc4f7a452",
        "minecraft:projection.glsl","54ad58fcd6b3811992a9432628dba49900b2d9d33e075424224b0e7f0603818e",
        "minecraft:oit.glsl","605438be7e9c26256af745dd61e1a59f18c1c1bb66969b1a42cafea794af774e");
    private static final Family[] FAMILIES={
        new Family(Identifier.fromNamespaceAndPath("minecraft","core/terrain"),VANILLA_ALPHAS,new Variant[] {
            new Variant("ed7a8fc19bf72cb672eac4a1c0c8ab54a15261045e385e73758fc14ab69f6ed4","30f40044910a77cbe364db9c46dd8660ecfbc1a7cbbceddb7308fbec014bf82e",VANILLA),
            // NeoForge 26.4.0.2-beta overrides terrain.vsh: tint alpha kept and the color multiplied by the per-vertex baked color (unpackUnorm of
            // bakedPackedData2.y). Only a color multiply, no relaxed math hazard; everything else, main() included, is identical.
            new Variant("4dff85f9c8a41a6446a9e121badccb0303ceb7fc43970ae758c462ff41a85fe1","30f40044910a77cbe364db9c46dd8660ecfbc1a7cbbceddb7308fbec014bf82e",VANILLA),
            // Fabric API (fabric-renderer-api-v1 18.0.1 to 18.0.5, Minecraft 26.4 and 26.4.1, in use without Sodium) overrides terrain.vsh with the same change:
            // a second texel fetch and a color multiply under C_EXTENDED_TERRAIN_VERTEX_COLORS. The position math is untouched.
            new Variant("7970377a00b9c4f702117a2345f24c208765301dd970f7d4b4e58e9249e87940","30f40044910a77cbe364db9c46dd8660ecfbc1a7cbbceddb7308fbec014bf82e",VANILLA)}),
        new Family(Identifier.fromNamespaceAndPath("sodium","blocks/block_layer_opaque"),SODIUM_ALPHAS,new Variant[] {
            // Sodium mc26.4-0.9.4
            new Variant("0696311d904626cb44034bebf7be67b480abe03df995ca33e8f91c4c533f573f","f8de07834701d936d0d0878923a79b8d7153127190256eb5fea8c14f0d9c4c5a",SODIUM_094)}),
        new Family(Identifier.fromNamespaceAndPath("minecraft","core/block"),VANILLA_ALPHAS,new Variant[] {
            new Variant("3c2508a469916fa10c37d1e368b7de8e7505e289bb87c2134aaaf5fed992a9ea","56f546f1f37ba25e8b8eed97e751c139e400b28db9d1800bb6ded8f17d2283ea",BLOCK)})};
    private final FamilyState held;
    private TerrainShaderProof(int value,Accepted relaxed) {
        previous=CURRENT.get();CURRENT.set(value);previousRelaxed=RELAXED.get();RELAXED.set(relaxed);
        held=relaxed==null ? null : relaxed.family();
    }
    /** True while compiling exactly this CreateInfo, whose shader sources proved to be stock terrain (vanilla, Sodium or block), up to Pure Metal's own patch. */
    public static boolean relaxedMath(CreateInfo info) {return relaxedFamily(info)!=null;}
    /** The family state of the pipeline being compiled for this exact CreateInfo when its sources proved stock terrain (it may compile relaxed), else null. */
    public static FamilyState relaxedFamily(CreateInfo info) {
        Accepted accepted=RELAXED.get();
        return info!=null && accepted!=null && accepted.relaxed() && accepted.info()==info ? accepted.family() : null;
    }
    /** The family state of a terrain pipeline that was refused (it compiles strict and must not draw before the family switch), else null. */
    public static FamilyState refusedFamily(CreateInfo info) {
        Accepted accepted=RELAXED.get();
        return info!=null && accepted!=null && !accepted.relaxed() && accepted.info()==info ? accepted.family() : null;
    }
    public static int current() {return CURRENT.get();}
    public static boolean eligibleShape(DepthStencilState depth,PrimitiveTopology topology,PolygonMode polygon) {
        return depth!=null && depth.writeDepth() && (depth.depthTest()==CompareOp.LESS_THAN || depth.depthTest()==CompareOp.LESS_THAN_OR_EQUAL
            || depth.depthTest()==CompareOp.GREATER_THAN || depth.depthTest()==CompareOp.GREATER_THAN_OR_EQUAL)
            && depth.depthBiasConstant()==0 && depth.depthBiasScaleFactor()==0 && polygon==PolygonMode.FILL
            && (topology==PrimitiveTopology.TRIANGLES || topology==PrimitiveTopology.QUADS);
    }
    public static TerrainShaderProof enter(RenderPipeline pipeline,ShaderSource source,CreateInfo info) {
        int proof=validate(pipeline,source);
        if(Boolean.getBoolean("puremetal.terrainOcclusionProbe")) {
            var vertex=pipeline.getShaders().get(ShaderType.VERTEX);
            if(vertex!=null && (vertex.getNamespace().equals("sodium") || vertex.getPath().contains("terrain"))) {
                com.mojang.logging.LogUtils.getLogger().info("Pure Metal: terrain probe shader {} sources={} proof={} defines={}",
                    pipeline.getLocation(),pipeline.getShaders(),proof,pipeline.getShaderDefines());
            }
        }
        return new TerrainShaderProof(proof,FastTerrainMath.wanted() ? relaxedTerrain(pipeline,source,info) : null);
    }
    private static boolean isFloat(Object value,float expected) {
        try {return Float.parseFloat(String.valueOf(value))==expected;} catch(NumberFormatException bad) {return false;}
    }
    private static boolean hash(String value,String expected) throws Exception {
        return value!=null && HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(value.getBytes(StandardCharsets.UTF_8))).equals(expected);
    }
    /**
     * The terrain occlusion probe proof (dev diagnostics only, TerrainProbeScope). Its hashes are the 26.3 shaders and its CPU side reads the 26.3 vertex
     * attribute layout, so on 26.4 (vertex pulling from TerrainVertexBuffer) it never proves anything and the probe stays off. Relaxed terrain math does not
     * use it (see relaxedTerrain).
     */
    private static int validate(RenderPipeline pipeline,ShaderSource borrowed) {
        if(!PROBE_LAYOUT_SUPPORTED) return 0;
        try {
            ShaderSource source=LodTextureRepeat.originalSource(borrowed);
            Identifier vertex=pipeline.getShaders().get(ShaderType.VERTEX);
            boolean sodium=Identifier.fromNamespaceAndPath("sodium","blocks/block_layer_opaque").equals(vertex);
            if(!sodium && !Identifier.fromNamespaceAndPath("minecraft","core/terrain").equals(vertex)) return 0;
            if(!pipeline.getShaderDefines().values().isEmpty() || !KNOWN_FLAGS.containsAll(pipeline.getShaderDefines().flags())) return 0;
            if(sodium && !pipeline.getShaderDefines().flags().contains("USE_VERTEX_COMPRESSION")) return 0;
            if(!hash(source.getShader(vertex,ShaderType.VERTEX),sodium?
                "eb663f22c1be14a3a1e391601e466a77b420f8e087f2edf2b06c0c9e64342ce8":
                "001120e03dd7b9d690d3c98a1563334497c465f79ce14dc557d3d4caa02299a0")) return 0;
            if(!vertex.equals(pipeline.getShaders().get(ShaderType.FRAGMENT))
                || !hash(source.getShader(vertex,ShaderType.FRAGMENT),sodium?
                    "380c49c7463bed6382cb993e39a55e4a07e4c00462f8980fc020b66e29bd27a1":
                    "e440d13f0c3c3aa0ae584a7e006410e4318922c5bc3c94a7a1be28b89b221bf9")) return 0;
            for(var entry:(sodium?SODIUM_094:VANILLA).entrySet()) {
                var include=source.getInclude(Identifier.parse(entry.getKey()));
                if(include==null || include.includeResultPtr()==0) return 0;
                var result=ShadercIncludeResult.create(include.includeResultPtr());
                long length=result.content_length();
                long address=org.lwjgl.system.MemoryUtil.memGetAddress(result.address()+ShadercIncludeResult.CONTENT);
                if(address==0 || length<=0 || length>1048576) return 0;
                var content=org.lwjgl.system.MemoryUtil.memByteBuffer(address,(int)length);
                // shaderc includes have an explicit byte length; they need not be NUL terminated.
                if(content==null || !hash(StandardCharsets.UTF_8.decode(content).toString(),entry.getValue())) return 0;
            }
            return sodium?2:1;
        } catch(Exception unsupported) {return 0;}
    }
    private static final boolean PROBE_LAYOUT_SUPPORTED=false;
    private static final java.util.Set<String> KNOWN_FLAGS=java.util.Set.of("MULTIDRAW_TERRAIN","USE_FOG","USE_VERTEX_COMPRESSION","VULKAN");
    /**
     * Flags the stock terrain pipelines set: the four above, Sodium's USE_SPHERICAL_FOG (an #ifdef inside the hash-proven sodium:fog.glsl), the stock OIT ones
     * (RenderPipelines OIT snippets) and the 26.4 fragment paths IMPROVED_FOG, CLOUDS_IN_FOG (sky and cloud background blend of the fog, plain mixes) and
     * CHECK_WATER_MASK (discard against the boat water mask, a separate pipeline's depth). All are #ifdefs inside hash-proven files and keep the shader stock.
     */
    private static final java.util.Set<String> RELAXED_FLAGS=java.util.Set.of("MULTIDRAW_TERRAIN","USE_FOG","USE_VERTEX_COMPRESSION","VULKAN","USE_SPHERICAL_FOG",
        "OIT","OIT_ACCUMULATE","OIT_ALPHA_ONLY","OIT_DEPTH_BOUNDS","OIT_TRANSMITTANCE","IMPROVED_FOG","CLOUDS_IN_FOG","CHECK_WATER_MASK",
        // NeoForge 26.4 and Fabric API set this on every terrain pipeline; only Fabric API's pinned terrain.vsh reads it (a color multiply)
        "C_EXTENDED_TERRAIN_VERTEX_COLORS");
    /** Integer defines of the stock terrain pipelines: the OIT constants and the 26.4 vertex pulling strides, each only with the value vanilla computes. */
    static boolean stockValue(String key,Object value) {
        String text=String.valueOf(value);
        switch(key) {
            case "OIT_NUMBER_OF_DEPTH_BINS" -> {return text.equals(Integer.toString(net.minecraft.client.renderer.LevelRenderer.OIT_NUMBER_OF_DEPTH_BINS));}
            case "OIT_TRANSMITTANCE_TARGET_COUNT" -> {return text.equals(Integer.toString(net.minecraft.client.renderer.LevelRenderer.OIT_TRANSMITTANCE_TARGET_COUNT));}
            case "PER_FACE_INCREMENT","PER_BAKED_FACE_INCREMENT","PER_BAKED_FACE_VERTEX_INCREMENT" -> {
                // RenderPipelines.terrain: the variant's face sizes divided by the texel block size of TerrainVertexBuffer.
                int texel=net.minecraft.client.renderer.BindGroupLayouts.TERRAIN_VERTEX_TEXEL_FORMAT.blockSize();
                for(var variant:net.minecraft.client.renderer.pipeline.variant.TerrainRenderPipelineVariant.values()) {
                    int expected=switch(key) {
                        case "PER_FACE_INCREMENT" -> variant.vertexFaceSize()/texel;
                        case "PER_BAKED_FACE_INCREMENT" -> variant.vertexBakedFaceSize()/texel;
                        default -> variant.vertexBakedFaceSize()/4/texel;
                    };
                    if(text.equals(Integer.toString(expected))) return true;
                }
                return false;
            }
            default -> {return false;}
        }
    }
    private static final org.slf4j.Logger LOGGER=com.mojang.logging.LogUtils.getLogger();
    private static boolean includeMatches(ShaderSource source,Map.Entry<String,String> entry) throws Exception {
        var include=source.getInclude(Identifier.parse(entry.getKey()));
        if(include==null || include.includeResultPtr()==0) return false;
        var result=ShadercIncludeResult.create(include.includeResultPtr());
        long length=result.content_length();
        long address=org.lwjgl.system.MemoryUtil.memGetAddress(result.address()+ShadercIncludeResult.CONTENT);
        if(address==0 || length<=0 || length>1048576) return false;
        var content=org.lwjgl.system.MemoryUtil.memByteBuffer(address,(int)length);
        // shaderc includes have an explicit byte length; they need not be NUL terminated.
        return content!=null && hash(StandardCharsets.UTF_8.decode(content).toString(),entry.getValue());
    }
    /** Sodium versions whose shaders are pinned in the Sodium variants of FAMILIES (the build metadata after "+" is ignored). Add a version here when pinning it. */
    private static final java.util.Set<String> PINNED_SODIUM_VERSIONS=java.util.Set.of("0.9.2","0.9.3-beta.1","0.9.3-beta.5","0.9.3","0.9.4-beta.1","0.9.4-beta.2","0.9.4");
    private static boolean pinnedSodiumVersion() {
        try {
            return io.github.imcinq.puremetal.ModPlatform.get().mod("sodium")
                .map(io.github.imcinq.puremetal.ModPlatform.ModMeta::version)
                .map(version->PINNED_SODIUM_VERSIONS.contains(version.split("\\+",2)[0]))
                .orElse(true);
        } catch(RuntimeException unavailable) {return true;}
    }
    private static boolean sourceStock(Family family,ShaderSource source) throws Exception {
        Identifier id=family.shader();
        for(Variant variant:family.variants()) {
            if(!hash(source.getShader(id,ShaderType.VERTEX),variant.vertexHash())
                || !hash(source.getShader(id,ShaderType.FRAGMENT),variant.fragmentHash())) continue;
            boolean all=true;
            for(var group:java.util.List.of(variant.includes(),OIT)) {
                for(var entry:group.entrySet()) all&=includeMatches(source,entry);
            }
            if(all) return true;
        }
        return sodiumExtraStock(family,source);
    }
    /**
     * Sodium Extra rewrites Sodium's terrain shader text by id (FogShaderTransformer.injectRenderDistanceShape: two fog distance varyings and a fog shape
     * decode). That text is accepted as stock only when both stages hash as a pinned Sodium Extra variant (the output of a reviewed transformer on a pinned Sodium
     * text) and every include is the proven one; a Sodium Extra version that changes its patch stays strict until it is reviewed and pinned here. The reviewed
     * decode only compares and subtracts band offsets of 1048576 to 3145728 (float steps of 0.125 to 0.25), so relaxed math moves fog distances by at most
     * about a quarter block.
     */
    private static final Variant[] SODIUM_EXTRA_VARIANTS={
        // Sodium mc26.4-0.9.4 with Sodium Extra 0.9.9+mc26.4's fog shape patch
        new Variant("401d81aaac7d3f0b9eca68655b1b5036a1eb4aaf8dab35bc00f4a599980da866","1c4e87386350ea95a9c188fa93d8fe9cfb781bd0d341479617b9d078a67422f8",SODIUM_094)};
    private static boolean sodiumExtraStock(Family family,ShaderSource source) {
        Identifier id=family.shader();
        if(!"sodium".equals(id.getNamespace())) return false;
        try {
            String vertex=source.getShader(id,ShaderType.VERTEX),fragment=source.getShader(id,ShaderType.FRAGMENT);
            for(Variant variant:SODIUM_EXTRA_VARIANTS) {
                if(!hash(vertex,variant.vertexHash()) || !hash(fragment,variant.fragmentHash())) continue;
                boolean all=true;
                for(var group:java.util.List.of(variant.includes(),OIT)) {
                    for(var entry:group.entrySet()) all&=includeMatches(source,entry);
                }
                if(all) {
                    if(SODIUM_EXTRA_LOGGED.compareAndSet(false,true)) LOGGER.info("Pure Metal: terrain shader family {} accepted as stock with Sodium Extra's fog shape patch",id);
                    return true;
                }
            }
            return sodiumExtraAnyVersion(family,source,id,vertex,fragment);
        } catch(Exception failed) {
            if(SODIUM_EXTRA_LOGGED.compareAndSet(false,true)) LOGGER.info("Pure Metal: Sodium Extra shader check failed: {}",String.valueOf(failed));
        }
        return false;
    }
    private static final java.util.concurrent.atomic.AtomicBoolean SODIUM_EXTRA_LOGGED=new java.util.concurrent.atomic.AtomicBoolean();
    /** Constructs whose result relaxed math may change beyond rounding (NaN/infinity tests, bit casts) or that change coverage or depth. */
    private static final java.util.regex.Pattern RELAXED_UNSAFE=java.util.regex.Pattern.compile(
        "\\b(isnan|isinf|floatBitsToInt|floatBitsToUint|intBitsToFloat|uintBitsToFloat|discard|gl_FragDepth|precise|invariant|gl_Position|gl_FragCoord|dFdx|dFdy|fwidth)\\b");
    /**
     * Any other Sodium Extra version (not pinned above): accepted when (1) Sodium's own jar text hashes as a pinned Sodium variant with every include proven,
     * (2) Sodium Extra's own transformer, run on that proven text, gives exactly the loaded text for both stages (so nobody else changed it), and (3) every line
     * Sodium Extra added is free of the constructs relaxed math can break (RELAXED_UNSAFE): no NaN or infinity tests, bit casts, discards, depth, position or
     * derivative changes. Sodium's own gl_Position line may only be kept, not rewritten. A version that fails any of these keeps strict math, as before.
     */
    private static boolean sodiumExtraAnyVersion(Family family,ShaderSource source,Identifier id,String loadedVertex,String loadedFragment) throws Exception {
        if(loadedVertex==null || loadedFragment==null) return false;
        Class<?> transformer;
        try {
            transformer=Class.forName("me.flashyreese.mods.sodiumextra.client.fog.FogShaderTransformer",false,TerrainShaderProof.class.getClassLoader());
        } catch(ClassNotFoundException absent) {return false;}
        var inject=transformer.getMethod("injectRenderDistanceShape",String.class);
        String vertex=jarShader(id,"vsh"),fragment=jarShader(id,"fsh");
        if(vertex==null || fragment==null) return false;
        if(!loadedVertex.equals(inject.invoke(null,vertex)) || !loadedFragment.equals(inject.invoke(null,fragment))) return false;
        for(Variant variant:family.variants()) {
            if(!hash(vertex,variant.vertexHash()) || !hash(fragment,variant.fragmentHash())) continue;
            boolean all=true;
            for(var group:java.util.List.of(variant.includes(),OIT)) {
                for(var entry:group.entrySet()) all&=includeMatches(source,entry);
            }
            if(!all) return false;
            String unsafe=unsafeAddedLine(vertex,loadedVertex);
            if(unsafe==null) unsafe=unsafeAddedLine(fragment,loadedFragment);
            if(unsafe!=null) {
                if(SODIUM_EXTRA_LOGGED.compareAndSet(false,true)) LOGGER.info("Pure Metal: Sodium Extra's terrain shader change keeps strict math (it adds: {})",unsafe.strip());
                return false;
            }
            if(SODIUM_EXTRA_LOGGED.compareAndSet(false,true)) LOGGER.info("Pure Metal: terrain shader family {} accepted as stock with this Sodium Extra version's fog patch (not pinned; passed the relaxed math checks)",id);
            return true;
        }
        return false;
    }
    /** The first line of {@code changed} that is not a line of {@code stock} (as a multiset) and uses a construct relaxed math can break, or null. */
    private static String unsafeAddedLine(String stock,String changed) {
        Map<String,Integer> left=new java.util.HashMap<>();
        for(String line:stock.split("\n",-1)) left.merge(line.strip(),1,Integer::sum);
        for(String line:changed.split("\n",-1)) {
            String key=line.strip();
            Integer n=left.get(key);
            if(n!=null && n>0) {left.put(key,n-1); continue;}
            String code=key.contains("//") ? key.substring(0,key.indexOf("//")) : key;
            // An added include pulls in text no hash covers: never accept it on this path.
            if(code.startsWith("#include") || code.startsWith("#moj_import")) return line;
            if(RELAXED_UNSAFE.matcher(code).find()) return line;
        }
        return null;
    }
    /** The shader text inside the mod jars (resource packs cannot change it); proven by the caller's hashes. */
    private static String jarShader(Identifier id,String extension) throws java.io.IOException {
        try(var in=TerrainShaderProof.class.getClassLoader().getResourceAsStream("assets/"+id.getNamespace()+"/shaders/"+id.getPath()+"."+extension)) {
            return in==null ? null : new String(in.readAllBytes(),StandardCharsets.UTF_8);
        }
    }
    /** Macros GlslCompiler.createBaseShaderOptions adds for the live device (Minecraft 26.4); the same ones the canonical table was compiled with. */
    private static Map<String,String> deviceMacros() {
        var info=com.mojang.blaze3d.systems.RenderSystem.getDevice().getDeviceInfo();
        java.util.LinkedHashMap<String,String> macros=new java.util.LinkedHashMap<>();
        if(info.isZZeroToOne()) macros.put("RENDERPEARL_DEPTH_IS_ZERO_TO_ONE","");
        if(info.hintsAndWorkarounds().isExplicitDepthRequired()) macros.put("RENDERPEARL_EXPLICIT_DEPTH_INVARIANCE","");
        if(info.features().shaderDrawParameters()) macros.put("RENDERPEARL_INSTANCE_INDEX_INCLUDES_BASE_INSTANCE","");
        return macros;
    }
    /** The game's own include resolution (GlslCompiler.processInclude): the ShaderSource's cached result, or an error result for a malformed or missing id. */
    private static final class SourceIncludes implements CanonicalProgram.Includes,AutoCloseable {
        private final ShaderSource source;
        private final ShaderSource.CachedIncludeSource missing=ShaderSource.CachedIncludeSource.createError("not found");
        private final ShaderSource.CachedIncludeSource malformed=ShaderSource.CachedIncludeSource.createError("malformed id");
        SourceIncludes(ShaderSource source) {this.source=source;}
        @Override public long resolve(String requested) {
            Identifier id=Identifier.tryParse(requested);
            if(id==null) return malformed.includeResultPtr();
            var include=source.getInclude(id);
            return include==null ? missing.includeResultPtr() : include.includeResultPtr();
        }
        @Override public void release(long result) {}
        @Override public void close() {missing.close();malformed.close();}
    }
    /** Diagnostic only: sizes and the first differing 32-bit word. */
    private static String spirvDifference(java.nio.ByteBuffer actual,java.nio.ByteBuffer exact) {
        if(actual==null) return "no SPIR-V in the compile input";
        var a=actual.duplicate().rewind().order(java.nio.ByteOrder.LITTLE_ENDIAN);
        var b=exact.duplicate().rewind().order(java.nio.ByteOrder.LITTLE_ENDIAN);
        int words=Math.min(a.remaining(),b.remaining())/4;
        for(int i=0;i<words;i++) {
            int x=a.getInt(a.position()+i*4),y=b.getInt(b.position()+i*4);
            if(x!=y) return "bytes "+a.remaining()+" vs "+b.remaining()+", first difference at word "+i+": "+Integer.toHexString(x)+" vs "+Integer.toHexString(y);
        }
        return "bytes "+a.remaining()+" vs "+b.remaining()+", common prefix equal";
    }
    /** Development aid: -Dpuremetal.canonicalDump=<dir> writes both blobs for offline comparison. Off by default. */
    private static void dumpSpirv(String name,java.nio.ByteBuffer actual,java.nio.ByteBuffer exact) {
        String dir=System.getProperty("puremetal.canonicalDump");
        if(dir==null || actual==null) return;
        try {
            String base=name.replaceAll("[^A-Za-z0-9_.-]","_");
            java.nio.file.Path path=java.nio.file.Path.of(dir);
            java.nio.file.Files.createDirectories(path);
            try(var out=java.nio.channels.FileChannel.open(path.resolve(base+"-actual.spv"),java.nio.file.StandardOpenOption.CREATE,java.nio.file.StandardOpenOption.WRITE,java.nio.file.StandardOpenOption.TRUNCATE_EXISTING)) {out.write(actual.duplicate().rewind());}
            try(var out=java.nio.channels.FileChannel.open(path.resolve(base+"-exact.spv"),java.nio.file.StandardOpenOption.CREATE,java.nio.file.StandardOpenOption.WRITE,java.nio.file.StandardOpenOption.TRUNCATE_EXISTING)) {out.write(exact.duplicate().rewind());}
        } catch(Exception ignored) {}
    }
    /**
     * Second acceptance path, tried only when the text hashes do not match: the shader is stock when its compiled program is a pinned stock program, whatever its
     * comments, whitespace, names, dead code or unused locals. Both stages must be proven, with this pipeline's exact define set:
     * 1. The canonical program hash (game options at level 0 without debug info, then conservative dead code removal and canonical ids, see CanonicalSpirv) of the original (unpatched) text of each
     *    stage, compiled with the pipeline's defines, the device macros and the ShaderSource's includes, must be pinned for the family (CanonicalTerrainPins).
     *    Cached per generation and define set.
     * 2. The SPIR-V this pipeline is about to translate (CreateInfo) must be byte-identical to compiling the ShaderSource's text with the game's exact options (only resource binding numbers, which the game
     *    renumbers after compile, may differ; see sameExceptBindings), and
     *    that text must be the original text (a text Pure Metal's own LOD or early-out patch changed is left to the text hashes).
     * Any difference, missing piece or exception is a refusal.
     */
    private static boolean canonicalStock(RenderPipeline pipeline,ShaderSource borrowed,ShaderSource original,CreateInfo info,Family family,Generation generation) {
        try {
            Identifier id=family.shader();
            var defines=pipeline.getShaderDefines();
            Map<String,String> values=new java.util.TreeMap<>(defines.values());
            java.util.Set<String> flags=new java.util.TreeSet<>(defines.flags());
            Map<String,String> macros=deviceMacros();
            String key=values+"|"+flags+"|"+macros;
            if(!generation.canonical(key,()->{
                try(var includes=new SourceIncludes(original)) {
                    for(ShaderType type:new ShaderType[] {ShaderType.VERTEX,ShaderType.FRAGMENT}) {
                        String text=original.getShader(id,type);
                        if(text==null) return false;
                        boolean fragment=type==ShaderType.FRAGMENT;
                        String hash=CanonicalProgram.canonicalHash(text,id.toString(),fragment,values,flags,macros,includes);
                        if(!CanonicalTerrainPins.accepts(id.toString(),fragment,hash)) {
                            LOGGER.info("Pure Metal: canonical program of {} {} is not pinned (defines {} {}, hash {})",id,type,values,flags,hash);
                            return false;
                        }
                    }
                }
                LOGGER.info("Pure Metal: terrain shader family {} accepted as stock by canonical program (defines {} {})",id,values,flags);
                return true;
            })) return false;
            // The SPIR-V about to be translated is the compile of the ShaderSource's own text with the game's options, and that text is the proven original.
            try(var includes=new SourceIncludes(borrowed)) {
                for(var shader:info.shaders()) {
                    ShaderType type=shader.type();
                    if(!"main".equals(shader.entryPoint()) || (type!=ShaderType.VERTEX && type!=ShaderType.FRAGMENT)) return false;
                    String text=borrowed.getShader(id,type);
                    // The proven original text, or Pure Metal's own LOD/early-out patch of it (the same patch the text hash path accepts).
                    if(text==null || !(text.equals(original.getShader(id,type)) || LodTextureRepeat.ownPatch(borrowed,original))) {
                        LOGGER.info("Pure Metal: canonical program proof refused {} {}: the source is patched or differs from the proven text",info.name(),type);
                        return false;
                    }
                    java.nio.ByteBuffer actual=shader.spv();
                    java.nio.ByteBuffer exact=CanonicalProgram.compile(text,id.toString(),type==ShaderType.FRAGMENT,values,flags,macros,includes,true);
                    if(actual==null || !CanonicalSpirv.sameExceptBindings(actual,exact)) {
                        LOGGER.info("Pure Metal: canonical program proof refused {} {}: compiled SPIR-V differs from the re-derived one ({})",info.name(),type,spirvDifference(actual,exact));
                        dumpSpirv(info.name()+"-"+type,actual,exact);
                        return false;
                    }
                }
            }
            return true;
        } catch(Throwable failed) {
            LOGGER.info("Pure Metal: canonical program proof failed for {}, strict math kept: {}",info.name(),failed.toString());
            return false;
        }
    }
    /**
     * Stock terrain shader of any family (vanilla terrain, Sodium terrain, vanilla block): no resource pack, mod or Iris edit, both stages and every include
     * hashed, only the define sets the stock pipelines use, and the compile input ({@code info}) names exactly the proven shaders. Pure Metal's own texture-repeat
     * and RGSS early-out patch is accepted: it wraps the source and only patches text it has itself proven stock, so the hashes are checked on the unpatched original.
     * The text hashes cover the GLSL source, defines and shader names; the canonical program path additionally re-derives the SPIR-V (see canonicalStock).
     * Cheap for every other pipeline: the shader id is compared first.
     */
    private static Accepted relaxedTerrain(RenderPipeline pipeline,ShaderSource borrowed,CreateInfo info) {
        Identifier vertex=pipeline.getShaders().get(ShaderType.VERTEX);
        Family family=null;
        if(vertex!=null) for(Family candidate:FAMILIES) if(candidate.shader().equals(vertex)) family=candidate;
        if(family==null) return null;
        // Wireframe is a debug view, not a family member: decided before any other reason so it can never switch the family.
        if(pipeline.getPolygonMode()==PolygonMode.WIREFRAME || info.polygonMode()==PolygonMode.WIREFRAME) {
            LOGGER.info("Pure Metal: strict math kept for {} (wireframe debug pipeline)",info.name());
            return null;
        }
        ShaderSource original=LodTextureRepeat.originalSource(borrowed);
        Generation generation=generation(family,original);
        FamilyState state=generation.state;
        // generation() counted this compilation in flight; from here until the Accepted is returned, any failure must give the count back
        // (afterwards the proof object owns it and releases it on close).
        try {
            Why[] why={Why.OTHER};
            String reason=reject(pipeline,borrowed,original,info,family,vertex,generation,why);
            if(reason==null) return new Accepted(info,state,true);
            LOGGER.info("Pure Metal: strict math kept for terrain pipeline {}: {}",info.name(),reason);
            // A refused member switches the whole family: this pipeline compiles strict and waits, the relaxed ones switch together with it.
            state.request(info.name()+": "+reason,why[0]);
            return new Accepted(info,state,false);
        } catch(Throwable failed) {
            state.releaseCompile();
            throw failed;
        }
    }
    /** Testing aid: -Dpuremetal.canonicalOnly=true skips the text hashes so the canonical program path decides alone (never accepts more). */
    private static final boolean CANONICAL_ONLY=Boolean.getBoolean("puremetal.canonicalOnly");
    private static String reject(RenderPipeline pipeline,ShaderSource borrowed,ShaderSource source,CreateInfo info,Family family,Identifier vertex,Generation generation,Why[] why) {
        try {
            if(!vertex.equals(pipeline.getShaders().get(ShaderType.FRAGMENT))) return "vertex and fragment shaders differ";
            if(generation.state.requested()) return "its shader family is switching to strict ("+generation.state.because+")";
            // The compile input must be the proven pipeline: same name and exactly the proven vertex and fragment shader.
            if(!info.name().equals(String.valueOf(pipeline.getLocation())) || info.shaders().size()!=2) return "compile input does not match the pipeline";
            boolean hasVertex=false,hasFragment=false;
            for(var shader:info.shaders()) {
                if(!vertex.toString().equals(shader.name())) return "compiled shader "+shader.name()+" is not "+vertex;
                if(shader.type()==ShaderType.VERTEX) hasVertex=true; else if(shader.type()==ShaderType.FRAGMENT) hasFragment=true;
            }
            if(!hasVertex || !hasFragment) return "compile input lacks a vertex or fragment stage";
            for(String flag:pipeline.getShaderDefines().flags()) {
                if(!RELAXED_FLAGS.contains(flag)) return "unknown define "+flag;
            }
            for(var define:pipeline.getShaderDefines().values().entrySet()) {
                String key=define.getKey();
                if(key.equals("ALPHA_CUTOUT")) {
                    boolean known=false;
                    for(float alpha:family.alphaCutouts()) known|=isFloat(define.getValue(),alpha);
                    if(!known) return "unknown ALPHA_CUTOUT="+define.getValue();
                } else if(!stockValue(key,define.getValue())) return "unknown define "+key+"="+define.getValue();
            }
            if(!(!CANONICAL_ONLY && generation.stock(family,source)) && !canonicalStock(pipeline,borrowed,source,info,family,generation)) {
                // Sodium shaders that differ on a Sodium version we pin were changed by a pack or mod; "unknown Sodium version" only when the version itself is not pinned.
                why[0]=generation.state.sodium && !pinnedSodiumVersion() ? Why.SODIUM_VERSION : Why.PACK;
                return "shader sources are not the stock ones (resource pack, mod, Iris, or an unknown version of Minecraft, Sodium, Fabric API or NeoForge)";
            }
            return null;
        } catch(Exception unsupported) {return "proof failed: "+unsupported;}
    }
    @Override public void close() {
        CURRENT.set(previous);RELAXED.set(previousRelaxed);
        // The compilation is over: its pipeline is registered (relaxed) or holds the state (refused).
        if(held!=null) held.releaseCompile();
    }
}
