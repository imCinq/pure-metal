package io.github.imcinq.puremetal.perf.sodium;

import java.util.List;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.MethodInsnNode;
import org.objectweb.asm.tree.MethodNode;

/** Does the installed Sodium have the hooks that leaving out hidden terrain needs? If not, everything is drawn. */
public final class SodiumHiddenSupport {
    private static final String SODIUM = "net/caffeinemc/mods/sodium/client/";
    private static final String CHUNK = SODIUM + "render/chunk/";
    private static final String LIST = CHUNK + "lists/ChunkRenderList";

    /** Our classes that use Sodium's; every member they use has to exist. */
    public static final List<String> CLASSES = List.of(
        "io/github/imcinq/puremetal/perf/sodium/ShownSections",
        "io/github/imcinq/puremetal/mixin/hidden/sodium/ChunkBuilderMeshingTaskMixin",
        "io/github/imcinq/puremetal/mixin/hidden/sodium/ChunkRenderListMixin",
        "io/github/imcinq/puremetal/mixin/hidden/sodium/RenderSectionManagerMixin");

    private SodiumHiddenSupport() {
    }

    public static boolean fits(ClassNode task, ClassNode list, ClassNode manager, ClassNode renderer) {
        MethodNode execute = method(task, "execute", "(L" + CHUNK + "compile/ChunkBuildContext;L" + SODIUM + "util/task/CancellationToken;)L"
            + CHUNK + "compile/ChunkBuildOutput;");
        return execute != null && calls(execute, CHUNK + "compile/pipeline/BlockRenderer", "prepare") == 1
            && field(task, "renderContext", "L" + SODIUM + "world/cloned/ChunkRenderContext;")
            && field(list, "region", "L" + CHUNK + "region/RenderRegion;")
            && field(list, "sectionsWithGeometryMap", "[J")
            && method(list, "sectionsWithGeometryIterator", "(Z)L" + SODIUM + "util/iterator/ByteIterator;") != null
            && field(manager, "level", "Lnet/minecraft/client/multiplayer/ClientLevel;")
            && method(manager, "createRebuildTask", "(L" + CHUNK + "RenderSection;IZJ)L" + CHUNK + "compile/tasks/ChunkBuilderMeshingTask;") != null
            && method(manager, "onSectionAdded", "(III)V") != null
            && method(manager, "getRenderLists", "()L" + CHUNK + "lists/SortedRenderLists;") != null
            && method(manager, "prepareChunkRendering", "(L" + CHUNK + "ChunkRenderMatrices;DDDZ)V") != null
            && fillsFromList(renderer);
    }

    /** The draw batches are still filled from the iterator that leaves sections out. */
    private static boolean fillsFromList(ClassNode renderer) {
        int fills = 0;
        for (MethodNode m : renderer.methods) {
            if ("fillCommandBuffer".equals(m.name)) fills += calls(m, LIST, "sectionsWithGeometryIterator");
        }
        return fills == 1;
    }

    private static int calls(MethodNode in, String owner, String name) {
        int n = 0;
        for (AbstractInsnNode insn : in.instructions) {
            if (insn instanceof MethodInsnNode call && owner.equals(call.owner) && name.equals(call.name)) n++;
        }
        return n;
    }

    private static boolean field(ClassNode node, String name, String desc) {
        return node.fields.stream().anyMatch(f -> name.equals(f.name) && desc.equals(f.desc));
    }

    private static MethodNode method(ClassNode node, String name, String desc) {
        return node.methods.stream().filter(m -> name.equals(m.name) && desc.equals(m.desc)).findFirst().orElse(null);
    }
}
