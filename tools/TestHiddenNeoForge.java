// Headless: let FML transform the patched classes, without starting Minecraft.
import java.io.File;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import net.neoforged.api.distmarker.Dist;
import net.neoforged.fml.loading.FMLLoader;
import net.neoforged.fml.startup.StartupArgs;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.MethodInsnNode;

public final class TestHiddenNeoForge {
    private static final String CHUNK = "net/minecraft/client/renderer/chunk/";
    private static final String HIDDEN = "io/github/imcinq/puremetal/perf/HiddenTerrain";

    public static void main(String[] args) throws Exception {
        var entries = Arrays.stream(System.getProperty("java.class.path").split(File.pathSeparator)).map(File::new).toList();
        var startup = new StartupArgs(Path.of("").toAbsolutePath(), true, Dist.CLIENT, true, args,
            new HashSet<>(), new ArrayList<>(entries), TestHiddenNeoForge.class.getClassLoader());
        try (var fml = FMLLoader.create(null, startup)) {
            var loader = fml.getCurrentClassLoader();
            Class.forName("net.minecraft.client.multiplayer.ClientChunkCache", false, loader);
            var hooks = Class.forName("io.github.imcinq.puremetal.MixinHooks", true, loader);
            boolean chunks = (boolean) hooks.getMethod("hiddenChunksReady").invoke(null);
            boolean stamped = hooked(loader, "RenderRegionCache", "RenderSectionRegion", "<init>", "stamp");
            boolean records = hooked(loader, "SectionRenderDispatcher$RenderSection$CompileTask", "SectionCompiler", "compile", "meshing");
            if (!chunks || !stamped || !records) {
                throw new AssertionError("NeoForge hidden terrain: chunk hooks=" + chunks + ", stamp=" + stamped + ", meshing=" + records);
            }
            for (String name : new String[]{"CompiledSectionMesh", "SectionCompiler$Results"}) Class.forName((CHUNK + name).replace('/', '.'), false, loader);
            for (String name : new String[]{"net.minecraft.client.renderer.extract.LevelExtractor", "net.minecraft.client.renderer.block.FluidRenderer",
                "com.mojang.blaze3d.vertex.SectionBufferBuilder"}) Class.forName(name, false, loader);
            for (String ready : new String[]{"vanillaLodReady", "vanillaFacesReady", "vanillaWaterReady"}) {
                if (!(boolean) hooks.getMethod(ready).invoke(null)) throw new AssertionError("NeoForge Terrain LOD is off: " + ready);
            }
            System.out.println("PASS: NeoForge Terrain LOD, face merging and water hooks reach the method that meshes sections");
            System.out.println("PASS: NeoForge stamps and records on the overloads used by section meshing");
        }
    }

    // Follow the actual caller's descriptor. A handler can exist without ever being called.
    private static boolean hooked(ClassLoader loader, String caller, String target, String method, String hook) throws Exception {
        ClassNode source = new ClassNode();
        new ClassReader(CHUNK + caller).accept(source, 0);
        Class.forName((CHUNK + target).replace('/', '.'), false, loader);
        ClassNode woven = new ClassNode();
        new ClassReader(Files.readAllBytes(Path.of(".mixin.out/class/" + CHUNK + target + ".class"))).accept(woven, 0);
        var handlers = new HashSet<String>();
        for (var m : woven.methods) for (var insn : m.instructions) {
            if (insn instanceof MethodInsnNode call && call.owner.equals(HIDDEN) && call.name.equals(hook)) handlers.add(m.name);
        }
        for (var m : source.methods) for (var insn : m.instructions) {
            if (!(insn instanceof MethodInsnNode call) || !call.owner.equals(woven.name) || !call.name.equals(method)) continue;
            var body = woven.methods.stream().filter(b -> b.name.equals(method) && b.desc.equals(call.desc)).findFirst().orElseThrow();
            for (var op : body.instructions) {
                if (op instanceof MethodInsnNode invoke && invoke.owner.equals(woven.name) && handlers.contains(invoke.name)) return true;
            }
        }
        return false;
    }
}
