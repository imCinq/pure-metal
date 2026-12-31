// Headless: hidden terrain in Sodium's section lists, with the real mixins applied by Fabric. Starts no game and no window.
import io.github.imcinq.puremetal.perf.HiddenTerrain;
import io.github.imcinq.puremetal.perf.sodium.HiddenSections;
import io.github.imcinq.puremetal.perf.sodium.OfWorld;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.util.ArrayList;
import java.util.BitSet;
import java.util.List;
import java.util.Random;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReferenceArray;
import net.caffeinemc.mods.sodium.client.render.chunk.LocalSectionIndex;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.tasks.ChunkBuilderMeshingTask;
import net.caffeinemc.mods.sodium.client.render.chunk.lists.ChunkRenderList;
import net.caffeinemc.mods.sodium.client.render.chunk.region.RenderRegion;
import net.caffeinemc.mods.sodium.client.util.iterator.ByteIterator;
import net.fabricmc.api.EnvType;
import net.fabricmc.loader.impl.launch.knot.Knot;

public final class TestHiddenSodium {
    public static void main(String[] args) throws Exception {
        ClassLoader loader = new Knot(EnvType.CLIENT).init(new String[]{"--gameDir", args[0]});
        Class.forName("TestHiddenSodium$Body", true, loader).getMethod("run").invoke(null);
    }

    public static final class Body {
        private static final int GRID = 67;

        private static void check(boolean value, String message) {
            if (!value) throw new AssertionError(message);
        }

        private static Field field(Class<?> type, String name) throws Exception {
            Field f = type.getDeclaredField(name);
            f.setAccessible(true);
            return f;
        }

        private static Object make(String type, Object... args) throws Exception {
            for (Class<?> c : HiddenTerrain.class.getDeclaredClasses()) {
                if (!c.getSimpleName().equals(type)) continue;
                Constructor<?> k = c.getDeclaredConstructors()[0];
                k.setAccessible(true);
                return k.newInstance(args);
            }
            throw new AssertionError(type);
        }

        private static BitSet read(ByteIterator it, List<Integer> order) {
            BitSet set = new BitSet();
            while (it != null && it.hasNext()) {
                int i = it.nextByteAsInt();
                check(!set.get(i), "Section twice: " + i);
                set.set(i);
                order.add(i);
            }
            return set;
        }

        public static void run() throws Exception {
            // The three mixins are in, and the hooks that notice ground going away are confirmed.
            Class<?> manager = Class.forName("net.caffeinemc.mods.sodium.client.render.chunk.RenderSectionManager", false, Body.class.getClassLoader());
            for (String hook : new String[]{"puremetal$made", "puremetal$added", "puremetal$hideTerrain"}) {
                check(java.util.Arrays.stream(manager.getDeclaredMethods()).anyMatch(m -> m.getName().contains(hook)), "Missing " + hook);
            }
            check(io.github.imcinq.puremetal.MixinHooks.hiddenSodiumReady(), "Hooks not confirmed");
            check(OfWorld.class.isAssignableFrom(ChunkBuilderMeshingTask.class), "Meshing task hook missing");
            check(HiddenSections.class.isAssignableFrom(ChunkRenderList.class), "Section list hook missing");

            Field current = field(HiddenTerrain.class, "current");
            Object world = make("World", null, -4, new AtomicReferenceArray<>(1), new AtomicInteger(), new AtomicInteger());
            RenderRegion region = null;
            for (Constructor<?> k : RenderRegion.class.getDeclaredConstructors()) {
                k.setAccessible(true);
                region = (RenderRegion) k.newInstance(-2, -1, 1, null);
            }
            byte[] flags = (byte[]) field(RenderRegion.class, "sectionFlags").get(region);
            Field cached = field(RenderRegion.class, "cachedBatches");
            int[] clears = new int[1];
            cached.set(region, new java.util.HashMap<Object, Object>() {
                @Override
                public java.util.Collection<Object> values() {
                    clears[0]++;
                    return super.values();
                }
            });
            ChunkRenderList list = region.getRenderList();
            HiddenSections hooks = (HiddenSections) (Object) list;
            Random random = new Random(7);
            int left = 0, kept = 0;
            for (int round = 0; round < 400; round++) {
                BitSet meshes = new BitSet();
                list.reset(round);
                for (int n = 0, density = 1 + random.nextInt(4); n < 256; n++) {
                    if (random.nextInt(4) >= density) continue;
                    boolean mesh = random.nextInt(8) != 0;
                    flags[n] = (byte) (mesh ? 9 : 8);
                    if (mesh) meshes.set(n);
                    list.add(n);
                }
                // The same list under several answers, and none at all.
                for (int turn = 0; turn < 4; turn++) {
                    int[] shown = new int[GRID * GRID];
                    int solid = random.nextInt(4);
                    for (int i = 0; i < shown.length; i++) {
                        shown[i] = solid == 0 ? -1 : solid == 1 ? random.nextInt() : solid == 2 ? random.nextInt() & random.nextInt() : 0;
                    }
                    boolean none = turn == 3;
                    int chunkX = random.nextInt(24) - 40, chunkZ = random.nextInt(24) - 20;
                    current.set(null, none ? null : make("Answer", world, 0.0, 0.0, 0.0, 1.0, chunkX, chunkZ, shown, 0));
                    BitSet before = read(list.sectionsWithGeometryIterator(false), new ArrayList<>());
                    BitSet expected = new BitSet();
                    for (int i = meshes.nextSetBit(0); i >= 0; i = meshes.nextSetBit(i + 1)) {
                        int x = region.getChunkX() + LocalSectionIndex.unpackX(i) - chunkX, z = region.getChunkZ() + LocalSectionIndex.unpackZ(i) - chunkZ;
                        int y = region.getChunkY() + LocalSectionIndex.unpackY(i) + 4;
                        boolean inside = x >= 0 && z >= 0 && x < GRID && z < GRID && y >= 0 && y < 24;
                        if (none || !inside || (shown[z * GRID + x] >>> y & 1) != 0) expected.set(i);
                    }
                    clears[0] = 0;
                    hooks.puremetal$refreshHidden();
                    int first = clears[0];
                    hooks.puremetal$refreshHidden();
                    check(clears[0] == first, "The same answer cleared the batches again");
                    List<Integer> forward = new ArrayList<>(), backward = new ArrayList<>();
                    BitSet got = read(list.sectionsWithGeometryIterator(false), forward);
                    check(got.equals(expected), "Wrong sections: " + got + " instead of " + expected);
                    // A batch that is not cleared was filled from the sections of before.
                    check(first == (before.equals(expected) ? 0 : 1), "Batches cleared " + first + " times, sections changed: " + !before.equals(expected));
                    check(read(list.sectionsWithGeometryIterator(true), backward).equals(expected), "Wrong sections backwards");
                    java.util.Collections.reverse(backward);
                    check(forward.equals(backward), "Order changed");
                    check(list.getSectionsWithGeometryCount() == meshes.cardinality(), "The list itself changed");
                    left += meshes.cardinality() - expected.cardinality();
                    kept += expected.cardinality();
                }
            }
            check(left > 10_000 && kept > 10_000, "Too little tested: " + left + " " + kept);
            System.out.println("PASS: Sodium leaves out exactly the hidden sections (" + left + " left out, " + kept + " kept) and refills batches only when they change");
        }
    }
}
