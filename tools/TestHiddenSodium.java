// Headless: hidden terrain with the real mixins applied by Fabric; with "sodium" also Sodium's section lists. Starts no game and no window.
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
        Class.forName("TestHiddenSodium$Ground", true, loader).getMethod("run").invoke(null);
        if (args[1].equals("sodium")) Class.forName("TestHiddenSodium$Body", true, loader).getMethod("run").invoke(null);
        else Class.forName("TestHiddenSodium$Ground", true, loader).getMethod("vanilla").invoke(null);
    }

    /** Which ground is known, whatever draws it: old meshes, sections turned to air, chunks and worlds that are left. */
    public static final class Ground {
        private static final int SECTION = 5;

        private static Object call(Object on, String name, Object... args) throws Exception {
            for (var m : HiddenTerrain.class.getDeclaredMethods()) {
                if (!m.getName().equals(name) || m.getParameterCount() != args.length) continue;
                m.setAccessible(true);
                return m.invoke(on, args);
            }
            throw new AssertionError(name);
        }

        private static boolean solid(Object world, int cx, int cz) throws Exception {
            Object column = null;
            for (Field f : world.getClass().getDeclaredFields()) {
                f.setAccessible(true);
                if (f.getName().equals("columns")) column = ((AtomicReferenceArray<?>) f.get(world)).get(Math.floorMod(cz, 128) * 128 + Math.floorMod(cx, 128));
            }
            if (column == null) return false;
            long[] cells = (long[]) Body.field(column.getClass(), "solid").get(column);
            return cells[SECTION >> 3] != 0L;
        }

        /** Without Sodium: Minecraft's own block copy, given to the mesher's hook, has to arrive as ground. */
        public static void vanilla() throws Exception {
            sun.misc.Unsafe unsafe = (sun.misc.Unsafe) Body.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
            Class<?> type = net.minecraft.client.renderer.chunk.RenderSectionRegion.class;
            Body.check(io.github.imcinq.puremetal.perf.Stamped.class.isAssignableFrom(type), "Block copy hook missing");
            Class<?> compiler = Class.forName("net.minecraft.client.renderer.chunk.SectionCompiler", false, type.getClassLoader());
            var hook = java.util.Arrays.stream(compiler.getDeclaredMethods()).filter(m -> m.getName().contains("puremetal$solidGround")).findFirst().orElseThrow();
            hook.setAccessible(true);
            Object mesher = unsafe.allocateInstance(compiler);
            Object region = unsafe.allocateInstance(type), copy = unsafe.allocateInstance(net.minecraft.client.renderer.chunk.SectionCopy.class);
            var copies = new net.minecraft.client.renderer.chunk.SectionCopy[27];
            java.util.Arrays.fill(copies, copy);
            Body.field(type, "sections").set(region, copies);
            Object world = Body.make("World", null, -4, new AtomicReferenceArray<>(128 * 128), new AtomicInteger(), new AtomicInteger());
            Body.field(HiddenTerrain.class, "world").set(null, world);
            AtomicInteger added = (AtomicInteger) Body.field(world.getClass(), "added").get(world);
            var pos = net.minecraft.core.SectionPos.of(1, 1, 1);
            hook.invoke(mesher, null, pos, region);
            Body.check(added.get() == 0, "An unstamped section was recorded");
            Body.field(type, "puremetal$stamp").setLong(region, HiddenTerrain.stamp());
            hook.invoke(mesher, null, pos, region);
            Body.check(added.get() == 1, "A meshed section was not recorded");
            Body.field(HiddenTerrain.class, "world").set(null, null);
            System.out.println("PASS: Minecraft's mesher records the ground");
        }

        public static void run() throws Exception {
            ClassLoader loader = Ground.class.getClassLoader();
            Class.forName("net.minecraft.client.multiplayer.ClientChunkCache", false, loader);
            Body.check(io.github.imcinq.puremetal.MixinHooks.hiddenChunksReady(), "Hooks for ground going away not confirmed");
            Class<?> extractor = Class.forName("net.minecraft.client.renderer.extract.LevelExtractor", false, loader);
            Body.check(java.util.Arrays.stream(extractor.getDeclaredMethods()).anyMatch(m -> m.getName().contains("puremetal$enter")), "World hook missing");

            AtomicInteger removed = new AtomicInteger();
            Object world = Body.make("World", null, -4, new AtomicReferenceArray<>(128 * 128), new AtomicInteger(), removed);
            Body.field(HiddenTerrain.class, "world").set(null, world);
            long[] rock = new long[8], air = new long[8];
            java.util.Arrays.fill(rock, -1L);

            long old = HiddenTerrain.stamp(), now = HiddenTerrain.stamp();
            call(null, "store", world, 3, SECTION, -7, rock, old);
            Body.check(!solid(world, 3, -7), "The first ground of a chunk counts before its mesh can be on the screen");
            call(null, "settle", world, System.nanoTime() + 2_000_000_000L);
            Body.check(solid(world, 3, -7), "Ground not recorded");
            call(null, "store", world, 3, SECTION, -7, air, now);
            Body.check(!solid(world, 3, -7) && removed.get() == 1, "Ground still there after a new mesh");
            call(null, "store", world, 3, SECTION, -7, rock, old);
            Body.check(!solid(world, 3, -7), "A mesh of older blocks brought ground back");

            // New ground waits for its mesh, and does not come when the section changed again meanwhile.
            call(null, "store", world, 3, SECTION, -7, rock, HiddenTerrain.stamp());
            Body.check(!solid(world, 3, -7), "New ground counts before its mesh can be on the screen");
            call(null, "store", world, 3, SECTION, -7, air, HiddenTerrain.stamp());
            call(null, "settle", world, System.nanoTime() + 2_000_000_000L);
            Body.check(!solid(world, 3, -7) && removed.get() == 1, "Ground that was waiting came although it is gone again");

            long made = HiddenTerrain.stamp();
            call(null, "store", world, 3, SECTION, -7, rock, made);
            call(null, "settle", world, System.nanoTime() + 2_000_000_000L);
            Body.check(solid(world, 3, -7), "New ground never counts");
            // Without a frame that asks, the next mesh empties the queue.
            call(null, "store", world, 7, SECTION, -7, rock, HiddenTerrain.stamp());
            Thread.sleep(1100L);
            HiddenTerrain.stamp();
            Body.check(solid(world, 7, -7) && ((java.util.Collection<?>) Body.field(HiddenTerrain.class, "PENDING").get(null)).isEmpty(), "New ground piles up while no frame asks");
            HiddenTerrain.emptied(null, 3, SECTION - 4, -7);
            Body.check(!solid(world, 3, -7) && removed.get() == 2, "Ground still there after the section turned to air");
            call(null, "store", world, 3, SECTION, -7, rock, made);
            Body.check(!solid(world, 3, -7), "A mesh of older blocks brought ground back into air");

            for (boolean arrived : new boolean[]{false, true}) {
                made = HiddenTerrain.stamp();
                call(null, "store", world, 3, SECTION, -7, rock, made);
                call(null, "settle", world, System.nanoTime() + 2_000_000_000L);
                Body.check(solid(world, 3, -7), "Ground not recorded again");
                HiddenTerrain.chunk(null, 4, -7, arrived);
                Body.check(solid(world, 3, -7), "Another chunk took this one's ground");
                HiddenTerrain.chunk(null, 3, -7, arrived);
                Body.check(!solid(world, 3, -7), "Ground of a chunk that left or was replaced is still there");
                call(null, "store", world, 3, SECTION, -7, rock, made);
                Body.check(!solid(world, 3, -7), "A mesh of the old chunk brought its ground back");
            }
            Body.check(removed.get() == 3, "A replaced chunk has to void the answers, one that left not: " + removed.get());

            // Sent away and back at once, before anything of it was meshed again.
            call(null, "store", world, 5, SECTION, -7, rock, HiddenTerrain.stamp());
            HiddenTerrain.chunk(null, 5, -7, false);
            Body.check(removed.get() == 3, "A chunk that left voided the answers");
            HiddenTerrain.chunk(null, 5, -7, true);
            Body.check(removed.get() == 4, "A chunk that came back at once has to void the answers");

            // The same while nothing is known about the chunk yet: its first mesh is still being made.
            for (int way = 0; way < 3; way++) {
                int x = 20 + way;
                made = HiddenTerrain.stamp();
                if (way == 0) HiddenTerrain.emptied(null, x, SECTION - 4, 9);
                else HiddenTerrain.chunk(null, x, 9, way == 1);
                call(null, "store", world, x, SECTION, 9, rock, made);
                Body.check(!solid(world, x, 9), "The first mesh brought back ground that was gone, case " + way);
                call(null, "store", world, x, SECTION, 9, rock, HiddenTerrain.stamp());
                call(null, "settle", world, System.nanoTime() + 2_000_000_000L);
                Body.check(solid(world, x, 9), "Newer ground not recorded, case " + way);
            }
            HiddenTerrain.chunk(null, 20 + 128, 9, false);
            Body.check(solid(world, 20, 9), "A far chunk that left took the place of a near one");
            Body.check(removed.get() == 4, "Chunks without known ground must not void the answers: " + removed.get());

            // Nothing may keep a world that was left, also when an answer for it is still being searched.
            Object answer = Body.make("Answer", world, 0.0, 0.0, 0.0, 1.0, 0, 0, new int[67 * 67], 0);
            for (String kept : new String[]{"answer", "before", "current"}) Body.field(HiddenTerrain.class, kept).set(null, answer);
            net.minecraft.SharedConstants.tryDetectVersion();
            net.minecraft.server.Bootstrap.bootStrap();
            sun.misc.Unsafe unsafe = (sun.misc.Unsafe) Body.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
            Field level = Body.field(HiddenTerrain.class, "level");
            level.set(null, unsafe.allocateInstance(level.getType()));
            HiddenTerrain.enter(null);
            for (String kept : new String[]{"answer", "before", "current", "world", "level", "request"}) {
                Body.check(Body.field(HiddenTerrain.class, kept).get(null) == null, "Kept after leaving the world: " + kept);
            }
            System.out.println("PASS: ground that went away stays away, and a world that was left is let go");
        }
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
            // The mixins are in.
            Class<?> manager = Class.forName("net.caffeinemc.mods.sodium.client.render.chunk.RenderSectionManager", false, Body.class.getClassLoader());
            for (String hook : new String[]{"puremetal$made", "puremetal$hideTerrain"}) {
                check(java.util.Arrays.stream(manager.getDeclaredMethods()).anyMatch(m -> m.getName().contains(hook)), "Missing " + hook);
            }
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
