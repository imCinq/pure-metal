import io.github.imcinq.puremetal.lod.sodium.SodiumLodSupport;
import io.github.imcinq.puremetal.perf.sodium.SodiumHiddenSupport;
import java.util.function.Predicate;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.MethodNode;

/** Headless: checks Terrain LOD's Sodium shape guards against the pinned Sodium classes. */
public final class TestSodiumLodGuard {
    private static ClassNode read(String name) throws Exception {
        ClassNode node = new ClassNode();
        try (var input = TestSodiumLodGuard.class.getClassLoader().getResourceAsStream(name.replace('.', '/') + ".class")) {
            if (input == null) throw new AssertionError("Missing test class " + name);
            new ClassReader(input).accept(node, 0);
        }
        return node;
    }

    private static void check(boolean value, String message) {
        if (!value) throw new AssertionError(message);
    }

    private static void accepted(String name, Predicate<ClassNode> shape) throws Exception {
        check(shape.test(read(name)), "Actual Sodium shape rejected: " + name);
    }

    private static void rejected(String name, Predicate<ClassNode> shape, java.util.function.Consumer<ClassNode> change) throws Exception {
        ClassNode node = read(name);
        change.accept(node);
        check(!shape.test(node), "Changed shape accepted: " + name);
    }

    private static java.util.function.Consumer<ClassNode> rename() {
        return node -> node.name += "$changed";
    }

    private static java.util.function.Consumer<ClassNode> removeMethod(String name) {
        return node -> node.methods.removeIf(method -> method.name.equals(name));
    }

    /** Checks our classes against Sodium with one method or field of {@code target} taken away. */
    private static void links(java.util.List<String> ours, String target, String method, String field, boolean expected) {
        String refusal = io.github.imcinq.puremetal.scale.SodiumUiShape.linkRefusal(name -> {
            ClassNode node = new ClassNode();
            try (var input = ClassLoader.getSystemResourceAsStream(name + ".class")) {
                if (input == null) return null;
                new ClassReader(input).accept(node, 0);
            } catch (java.io.IOException e) {
                throw new java.io.UncheckedIOException(e);
            }
            if (name.equals(target)) {
                boolean removed = method != null ? node.methods.removeIf(m -> m.name.equals(method)) : node.fields.removeIf(f -> f.name.equals(field));
                check(removed, "Nothing to take away: " + target + " " + method + " " + field);
            }
            return node;
        }, ours);
        check((refusal == null) == expected, "Sodium link check of " + ours.getFirst() + " without " + target + "." + method + field + ": " + refusal);
        check(target == null || expected || refusal.contains(target.substring(target.lastIndexOf('/') + 1)), "Refused for another reason: " + refusal);
    }

    /** The hidden terrain check with one of its four classes changed; the other three come in order. */
    private static boolean hiddenFits(ClassNode changed, String other1, String other2, String other3, int place) {
        try {
            java.util.List<ClassNode> all = new java.util.ArrayList<>(java.util.List.of(read(other1), read(other2), read(other3)));
            all.add(place, changed);
            return SodiumHiddenSupport.fits(all.get(0), all.get(1), all.get(2), all.get(3));
        } catch (Exception e) {
            throw new AssertionError(e);
        }
    }

    public static void main(String[] args) throws Exception {
        String meshing = "net.caffeinemc.mods.sodium.client.render.chunk.compile.tasks.ChunkBuilderMeshingTask";
        String manager = "net.caffeinemc.mods.sodium.client.render.chunk.RenderSectionManager";
        String section = "net.caffeinemc.mods.sodium.client.render.chunk.RenderSection";
        String output = "net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildOutput";
        String context = "net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildContext";
        String renderContext = "net.caffeinemc.mods.sodium.client.world.cloned.ChunkRenderContext";
        String cache = "net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.BlockRenderCache";

        accepted(meshing, SodiumLodSupport::meshingTask);
        accepted(manager, SodiumLodSupport::renderManager);
        accepted(section, SodiumLodSupport::renderSection);
        accepted(output, SodiumLodSupport::buildOutput);
        accepted(context, SodiumLodSupport::buildContext);
        accepted(renderContext, SodiumLodSupport::renderContext);
        accepted(cache, SodiumLodSupport::renderCache);

        rejected(meshing, SodiumLodSupport::meshingTask, rename());
        rejected(manager, SodiumLodSupport::renderManager, rename());
        rejected(section, SodiumLodSupport::renderSection, rename());
        rejected(output, SodiumLodSupport::buildOutput, rename());
        rejected(context, SodiumLodSupport::buildContext, rename());
        rejected(renderContext, SodiumLodSupport::renderContext, rename());
        rejected(cache, SodiumLodSupport::renderCache, rename());

        rejected(meshing, SodiumLodSupport::meshingTask, node -> {
            for (MethodNode method : node.methods) method.instructions.clear();
        });
        String renderer = "net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.BlockRenderer";
        accepted(renderer, SodiumLodSupport::blockRenderer);
        rejected(renderer, SodiumLodSupport::blockRenderer, rename());
        rejected(renderer, SodiumLodSupport::blockRenderer, removeMethod("bufferQuad"));
        rejected(renderer, SodiumLodSupport::blockRenderer, node -> {
            for (MethodNode method : node.methods) method.instructions.clear();
        });
        rejected(manager, SodiumLodSupport::renderManager, removeMethod("prepareFrame"));
        rejected(section, SodiumLodSupport::renderSection, removeMethod("getChunkX"));
        rejected(context, SodiumLodSupport::buildContext, node -> node.fields.removeIf(field -> field.name.equals("buffers")));
        rejected(renderContext, SodiumLodSupport::renderContext, removeMethod("getOrigin"));
        rejected(cache, SodiumLodSupport::renderCache, removeMethod("getWorldSlice"));

        // Every Sodium member our own classes use: the pinned release has them all, and losing any one of them switches off only what needs it.
        links(SodiumLodSupport.CORE_CLASSES, null, null, null, true);
        links(SodiumLodSupport.FACE_CLASSES, null, null, null, true);
        String base = "net/caffeinemc/mods/sodium/client/render/chunk/";
        String vertex = base + "vertex/format/ChunkVertexEncoder$Vertex";
        links(SodiumLodSupport.FACE_CLASSES, vertex, null, "ao", false);
        links(SodiumLodSupport.FACE_CLASSES, base + "compile/ChunkBuildBuffers", "get", null, false);
        links(SodiumLodSupport.FACE_CLASSES, base + "terrain/material/DefaultMaterials", "forChunkLayer", null, false);
        links(SodiumLodSupport.CORE_CLASSES, base + "terrain/material/DefaultMaterials", "forChunkLayer", null, false);
        links(SodiumLodSupport.CORE_CLASSES, vertex, null, "light", false);
        String cached = base + "compile/pipeline/BlockRenderCache";
        links(SodiumLodSupport.FACE_CLASSES, cached, "getBlockRenderer", null, false);
        links(SodiumLodSupport.CORE_CLASSES, cached, "getBlockRenderer", null, true);

        // Hidden terrain: the pinned release fits, and losing any hook or member switches it off as a whole.
        String list = "net.caffeinemc.mods.sodium.client.render.chunk.lists.ChunkRenderList";
        String draws = "net.caffeinemc.mods.sodium.client.render.chunk.DefaultChunkRenderer";
        check(SodiumHiddenSupport.fits(read(meshing), read(list), read(manager), read(draws)), "Actual Sodium shape rejected: hidden terrain");
        rejected(meshing, n -> hiddenFits(n, list, manager, draws, 0), node -> {
            for (MethodNode method : node.methods) method.instructions.clear();
        });
        rejected(list, n -> hiddenFits(n, meshing, manager, draws, 1), removeMethod("sectionsWithGeometryIterator"));
        rejected(list, n -> hiddenFits(n, meshing, manager, draws, 1), node -> node.fields.removeIf(field -> field.name.equals("sectionsWithGeometryMap")));
        for (String hook : new String[]{"createRebuildTask", "onSectionAdded", "getRenderLists", "prepareChunkRendering"}) {
            rejected(manager, n -> hiddenFits(n, meshing, list, draws, 2), removeMethod(hook));
        }
        rejected(draws, n -> hiddenFits(n, meshing, list, manager, 3), removeMethod("fillCommandBuffer"));
        links(SodiumHiddenSupport.CLASSES, null, null, null, true);
        links(SodiumHiddenSupport.CLASSES, base + "region/RenderRegion", "clearAllCachedBatches", null, false);
        links(SodiumHiddenSupport.CLASSES, base + "LocalSectionIndex", "unpackY", null, false);
        links(SodiumHiddenSupport.CLASSES, cached, "getWorldSlice", null, false);

        System.out.println("PASS: Sodium Terrain LOD shape guards accept the pinned release and reject changed shapes");
    }
}
