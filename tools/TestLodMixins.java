// Headless Fabric transformation check. Calls Knot.init, never GameProvider.launch or Minecraft.main.
// Run separately with and without Sodium on the development runtime classpath; use a temporary game directory.
import net.fabricmc.api.EnvType;
import net.fabricmc.loader.impl.launch.knot.Knot;

public final class TestLodMixins {
    /** A hook whose place was not found is still added to the class: look for the call in what Mixin exported. */
    private static void checkCalled(String type, String method, String hook) throws Exception {
        var node = new org.objectweb.asm.tree.ClassNode();
        new org.objectweb.asm.ClassReader(java.nio.file.Files.readAllBytes(java.nio.file.Path.of(".mixin.out/class", type.replace('.', '/') + ".class"))).accept(node, 0);
        for (var m : node.methods) {
            if (!m.name.equals(method)) continue;
            for (var i : m.instructions) {
                if (i instanceof org.objectweb.asm.tree.MethodInsnNode call && call.name.contains(hook)) return;
            }
        }
        throw new AssertionError(hook + " is not called in " + type);
    }

    public static void main(String[] args) throws Exception {
        ClassLoader loader = new Knot(EnvType.CLIENT).init(new String[]{"--gameDir", args[0]});
        String[] paletteArgs = Boolean.getBoolean("puremetal.disablePaletteScratch") ? new String[]{"baseline"} : new String[0];
        Class.forName("TestPaletteScratch", true, loader).getMethod("main", String[].class).invoke(null, (Object) paletteArgs);
        Class<?> state = Class.forName("io.github.imcinq.puremetal.lod.LodState", false, loader);
        Class<?> config = Class.forName("io.github.imcinq.puremetal.lod.TerrainLodConfig", true, loader);
        boolean expectedEnabled = args.length < 3 || !args[2].equals("off");
        if ((boolean) config.getMethod("enabled").invoke(null) != expectedEnabled) {
            throw new AssertionError("LOD default or saved override was not respected");
        }
        System.out.println("PASS: LOD " + (expectedEnabled ? "defaults on" : "respects saved off"));
        boolean sodium = args.length > 1 && args[1].equals("sodium");
        String[] targets = sodium ? new String[]{
            "net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.BlockRenderer",
            "net.caffeinemc.mods.sodium.client.render.chunk.compile.tasks.ChunkBuilderMeshingTask",
            "net.caffeinemc.mods.sodium.client.render.chunk.RenderSectionManager",
            "net.caffeinemc.mods.sodium.client.render.chunk.RenderSection",
            "net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildOutput"
        } : new String[]{
            "net.minecraft.client.renderer.chunk.SectionCompiler",
            "net.minecraft.client.renderer.chunk.SectionCompiler$Results",
            "net.minecraft.client.renderer.chunk.CompiledSectionMesh",
            "net.minecraft.client.renderer.chunk.SectionRenderDispatcher$RenderSection$CompileTask",
            "net.minecraft.client.renderer.extract.LevelExtractor"
        };
        if (sodium) {
            // The water top skip only applies to a Sodium whose fluid renderer was checked; then the merge is on too.
            // Loading the fluid renderer runs the plugin check that decides the hook, so load it before asking.
            Class.forName("net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.DefaultFluidRenderer", false, loader);
            boolean waterHook = (boolean) Class.forName("io.github.imcinq.puremetal.lod.sodium.WaterTopHook", true, loader)
                .getMethod("supported").invoke(null);
            Object fabric = Class.forName("net.fabricmc.loader.api.FabricLoader", true, loader).getMethod("getInstance").invoke(null);
            Object mod = ((java.util.Optional<?>) Class.forName("net.fabricmc.loader.api.FabricLoader", true, loader).getMethod("getModContainer", String.class).invoke(fabric, "sodium")).orElseThrow();
            Object meta = Class.forName("net.fabricmc.loader.api.ModContainer", true, loader).getMethod("getMetadata").invoke(mod);
            String version = String.valueOf(Class.forName("net.fabricmc.loader.api.metadata.ModMetadata", true, loader)
                .getMethod("getVersion").invoke(meta));
            // 0.9.2 and 0.9.3 fluid renderers are checked; other versions may fall back, which the hook must then report.
            if ((version.startsWith("0.9.2") || version.startsWith("0.9.3")) && !waterHook) {
                throw new AssertionError("Sodium " + version + " should support the water top hook");
            }
            System.out.println("Sodium " + version + " water top hook " + (waterHook ? "supported" : "not supported"));
            if (waterHook) {
                targets = java.util.Arrays.copyOf(targets, targets.length + 1);
                targets[targets.length - 1] = "net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.DefaultFluidRenderer";
            }
        } else {
            targets = java.util.Arrays.copyOf(targets, targets.length + 1);
            targets[targets.length - 1] = "net.minecraft.client.renderer.block.FluidRenderer";
        }
        for (String name : targets) {
            Class<?> target = Class.forName(name, false, loader);
            if (name.equals("net.minecraft.client.renderer.chunk.SectionCompiler") && !args[1].equals("sodium")) {
                boolean on = !"false".equals(System.getProperty("puremetal.hiddenTerrain"));
                if (java.util.Arrays.stream(target.getDeclaredMethods()).anyMatch(m -> m.getName().contains("puremetal$solidGround")) != on) {
                    throw new AssertionError("Hidden terrain hook present: " + !on + ", switched on: " + on);
                }
            }
            // Force verification/resolution of transformed methods without running class initializers.
            target.getDeclaredMethods();
            boolean hook = java.util.Arrays.stream(target.getDeclaredMethods()).anyMatch(m -> m.getName().contains("puremetal$"));
            if (!hook) throw new AssertionError("LOD hook missing: " + name);
            if (name.endsWith("Results") || name.endsWith("CompiledSectionMesh") || name.endsWith("RenderSection") || name.endsWith("ChunkBuildOutput")) {
                if (!state.isAssignableFrom(target)) throw new AssertionError("LOD state missing: " + name);
            }
            if (name.endsWith("$CompileTask")) checkCalled(name, "doTask", "puremetal$keepCoarse");
            System.out.println("PASS transformed " + name);
        }
        if (sodium) checkSodiumCondition(loader, args[0]);
        // The dev-only terrain diagnostics are not ported to 26.4 (off there); their test runs only when it is compiled in.
        Class<?> diagnostics;
        try {
            diagnostics = Class.forName("TestTerrainDiagnostics", true, loader);
        } catch (ClassNotFoundException missing) {
            diagnostics = null;
            System.out.println("SKIP terrain diagnostics (not ported to 26.4)");
        }
        if (diagnostics != null) {
            diagnostics.getMethod("main", String[].class).invoke(null, (Object) new String[]{sodium ? "sodium" : "vanilla"});
        }
        Class<?> minecraft = Class.forName("net.minecraft.client.Minecraft", false, loader);
        boolean frameHook = java.util.Arrays.stream(minecraft.getDeclaredMethods())
            .anyMatch(m -> m.getName().contains("puremetal$benchFrame"));
        if (frameHook != Boolean.getBoolean("puremetal.profile")) {
            throw new AssertionError("Gameplay frame profiling hook enablement incorrect");
        }
        System.out.println("PASS: gameplay frame profiling hook " + (frameHook ? "enabled" : "disabled") + " without launching the game");
        Class<?> frontend = Class.forName("com.mojang.blaze3d.pipeline.PipelineBuilder", false, loader); // 26.4: GLSL compiles here
        boolean textureHook = java.util.Arrays.stream(frontend.getDeclaredMethods())
            .anyMatch(m -> m.getName().contains("puremetal$repeatSource"));
        boolean textureExpected = Boolean.parseBoolean(System.getProperty("puremetal.experimentalLodTextures", "true"))
            || Boolean.parseBoolean(System.getProperty("puremetal.rgssEarlyOut", "true"))
            || Boolean.parseBoolean(System.getProperty("puremetal.skyClip", "true"));
        if (textureHook != textureExpected) {
            throw new AssertionError("LOD/RGSS shader hook enablement incorrect");
        }
        System.out.println("PASS: LOD/RGSS source hook " + (textureHook ? "enabled" : "disabled"));
        checkPerfMixins(loader, sodium);
        System.out.println("PASS: " + (sodium ? "Sodium" : "vanilla") + " LOD hooks transformed without launching the game");
    }

    static void checkPerfMixins(ClassLoader loader, boolean sodium) throws Exception {
        Class<?> sound = Class.forName("net.minecraft.client.sounds.SoundEngineExecutor", false, loader);
        sound.getDeclaredMethods();
        boolean soundHook = java.util.Arrays.stream(sound.getDeclaredMethods())
            .anyMatch(m -> m.getName().contains("puremetal$promoteSoundThread"));
        if (soundHook == Boolean.getBoolean("puremetal.disableThreadQos")) {
            throw new AssertionError("SoundEngineExecutorMixin enablement incorrect");
        }
        Class<?> dispatcher = Class.forName("net.minecraft.client.renderer.chunk.SectionRenderDispatcher", false, loader);
        dispatcher.getDeclaredMethods();
        boolean pacerHook = java.util.Arrays.stream(dispatcher.getDeclaredMethods())
            .anyMatch(m -> m.getName().contains("puremetal$pacedSchedule"))
            && java.util.Arrays.stream(dispatcher.getDeclaredMethods())
                .anyMatch(m -> m.getName().contains("puremetal$trackAcquire"))
            && java.util.Arrays.stream(dispatcher.getDeclaredMethods())
                .anyMatch(m -> m.getName().contains("puremetal$onFrameUpload"));
        boolean expectedPacer = !sodium && !Boolean.getBoolean("puremetal.disableChunkBuildPacer");
        if (pacerHook != expectedPacer) {
            throw new AssertionError("SectionRenderDispatcherPacerMixin enablement incorrect (got " + pacerHook + ", expected " + expectedPacer + ")");
        }
        Class<?> levelRenderer = Class.forName("net.minecraft.client.renderer.LevelRenderer", false, loader);
        levelRenderer.getDeclaredMethods();
        boolean earlyUploadHook = java.util.Arrays.stream(levelRenderer.getDeclaredMethods())
            .anyMatch(m -> m.getName().contains("puremetal$flushPendingBeforeRender"))
            && java.util.Arrays.stream(levelRenderer.getDeclaredMethods())
                .anyMatch(m -> m.getName().contains("puremetal$deferTerrainUpload"))
            && java.util.Arrays.stream(levelRenderer.getDeclaredMethods())
                .anyMatch(m -> m.getName().contains("puremetal$deferOcclusionUpdate"))
            && java.util.Arrays.stream(levelRenderer.getDeclaredMethods())
                .anyMatch(m -> m.getName().contains("puremetal$flushDeferredTerrainUpload"));
        Class<?> levelExtractor = Class.forName("net.minecraft.client.renderer.extract.LevelExtractor", false, loader);
        levelExtractor.getDeclaredMethods();
        boolean extractFlushHook = java.util.Arrays.stream(levelExtractor.getDeclaredMethods())
            .anyMatch(m -> m.getName().contains("puremetal$flushDeferredBeforeExtract"));
        boolean expectedEarlyUpload = !sodium && !Boolean.getBoolean("puremetal.disableEarlyTerrainUpload");
        if (earlyUploadHook != expectedEarlyUpload || extractFlushHook != expectedEarlyUpload) {
            throw new AssertionError("Early terrain upload mixin enablement incorrect (renderer=" + earlyUploadHook
                + ", extractor=" + extractFlushHook + ", expected=" + expectedEarlyUpload + ")");
        }
        System.out.println("PASS: perf mixins transformed cleanly (sodium=" + sodium + ", pacer=" + pacerHook + ", earlyUpload=" + earlyUploadHook + ", soundQos=" + soundHook + ")");
        Class<?> hooks = Class.forName("io.github.imcinq.puremetal.MixinHooks", true, loader);
        int mask = (int) hooks.getMethod("bits").invoke(null);
        if (sodium) {
            if (!(boolean) hooks.getMethod("sodiumLodReady").invoke(null)) throw new AssertionError("MixinHooks.sodiumLodReady() false, bits=0x" + Integer.toHexString(mask));
            if (!(boolean) hooks.getMethod("sodiumFacesReady").invoke(null)) throw new AssertionError("MixinHooks.sodiumFacesReady() false, bits=0x" + Integer.toHexString(mask));
            if (!(boolean) hooks.getMethod("sodiumWaterReady").invoke(null)) throw new AssertionError("MixinHooks.sodiumWaterReady() false, bits=0x" + Integer.toHexString(mask));
        } else {
            if (!(boolean) hooks.getMethod("vanillaLodReady").invoke(null)) throw new AssertionError("MixinHooks.vanillaLodReady() false, bits=0x" + Integer.toHexString(mask));
            if (!(boolean) hooks.getMethod("vanillaWaterReady").invoke(null)) throw new AssertionError("MixinHooks.vanillaWaterReady() false, bits=0x" + Integer.toHexString(mask));
            if ((boolean) hooks.getMethod("pacerReady").invoke(null) != expectedPacer) throw new AssertionError("MixinHooks.pacerReady() mismatch, bits=0x" + Integer.toHexString(mask));
            if ((boolean) hooks.getMethod("earlyUploadReady").invoke(null) != expectedEarlyUpload) throw new AssertionError("MixinHooks.earlyUploadReady() mismatch, bits=0x" + Integer.toHexString(mask));
        }
        System.out.println("PASS: MixinHooks post-apply verification confirmed for all active coupled groups");
    }

    static void checkSodiumCondition(ClassLoader loader, String gameDir) throws Exception {
        String name="net.caffeinemc.mods.sodium.client.render.chunk.compile.tasks.ChunkBuilderMeshingTask";
        var node=new org.objectweb.asm.tree.ClassNode();
        new org.objectweb.asm.ClassReader(java.nio.file.Files.readAllBytes(java.nio.file.Path.of(gameDir,
            ".mixin.out/class/"+name.replace('.','/')+".class"))).accept(node,0);
        var hook=node.methods.stream().filter(m->m.name.contains("puremetal$coarseBlock")).findFirst().orElseThrow();
        if(!hook.desc.endsWith(")Z") || hook.desc.contains("wrapoperation/Operation")) throw new AssertionError("Allocating operation hook retained");
        for(var method:node.methods) for(var instruction:method.instructions) {
            if(instruction instanceof org.objectweb.asm.tree.TypeInsnNode t && t.getOpcode()==org.objectweb.asm.Opcodes.ANEWARRAY
                && t.desc.equals("java/lang/Object") && method.name.contains("coarseBlock")) throw new AssertionError("LOD hook allocates Object[]");
        }
        // Execute the actual transformed condition for inactive, uncovered and covered non-origin blocks.
        Class<?> target=Class.forName(name,false,loader);
        var unsafeField=sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); unsafeField.setAccessible(true);
        var unsafe=(sun.misc.Unsafe)unsafeField.get(null);
        Object task=unsafe.allocateInstance(target);
        var method=java.util.Arrays.stream(target.getDeclaredMethods()).filter(m->m.getName().contains("puremetal$coarseBlock")).findFirst().orElseThrow();
        method.setAccessible(true);
        Class<?> posClass=Class.forName("net.minecraft.core.BlockPos",true,loader);
        Object pos=posClass.getConstructor(int.class,int.class,int.class).newInstance(1,0,0);
        Class<?> mesherClass=Class.forName("io.github.imcinq.puremetal.lod.CoarseMesher",true,loader);
        mesherClass.getMethod("end").invoke(null);
        if(!(boolean)method.invoke(task,null,null,null,pos,null,null)) throw new AssertionError("Inactive mesher skipped detailed block");
        var localField=mesherClass.getDeclaredField("LOCAL"); localField.setAccessible(true);
        Object mesher=((ThreadLocal<?>)localField.get(null)).get();
        var active=mesherClass.getDeclaredField("active"); active.setAccessible(true);
        var skip=mesherClass.getDeclaredField("skip"); skip.setAccessible(true);
        long[] covered=(long[])skip.get(mesher); java.util.Arrays.fill(covered,0);
        Class<?> contextClass=Class.forName("net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildContext",true,loader);
        Object context=unsafe.allocateInstance(contextClass);
        try {
            active.setBoolean(mesher,true);
            if(!(boolean)method.invoke(task,null,null,null,pos,null,context)) throw new AssertionError("Uncovered block skipped");
            covered[0]=2L;
            if((boolean)method.invoke(task,null,null,null,pos,null,context)) throw new AssertionError("Covered block duplicated");
        } finally { java.util.Arrays.fill(covered,0); mesherClass.getMethod("end").invoke(null); }
        var handle=java.lang.invoke.MethodHandles.lookup().unreflect(method).asType(java.lang.invoke.MethodType.methodType(
            boolean.class,Object.class,Object.class,Object.class,Object.class,Object.class,Object.class,Object.class));
        for(int i=0;i<30000;i++) invokeCondition(handle,task,pos);
        var bean=(com.sun.management.ThreadMXBean)java.lang.management.ManagementFactory.getThreadMXBean();
        bean.setThreadAllocatedMemoryEnabled(true);
        long thread=Thread.currentThread().threadId(),before=bean.getThreadAllocatedBytes(thread);
        for(int i=0;i<100000;i++) if(!invokeCondition(handle,task,pos)) throw new AssertionError("Detailed call skipped during allocation fixture");
        double bytes=(bean.getThreadAllocatedBytes(thread)-before)/100000.0;
        if(bytes>1.0) throw new AssertionError("Conditional hook allocation: "+bytes+" bytes/call");
        System.out.println("SODIUM-CONDITION-ALLOCATION actual transformed inactive hook bytes/call="+bytes);
        System.out.println("PASS: actual Sodium conditional hook retains detailed calls, skips covered blocks, no Object[] operation allocation");
    }
    static boolean invokeCondition(java.lang.invoke.MethodHandle handle,Object task,Object pos) {
        try { return (boolean)handle.invokeExact(task,(Object)null,(Object)null,(Object)null,pos,(Object)null,(Object)null); }
        catch(Throwable error) { throw new AssertionError(error); }
    }
}
