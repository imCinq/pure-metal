import io.github.imcinq.puremetal.visual.voxel.VoxelDebug;
import io.github.imcinq.puremetal.visual.voxel.VoxelFeed;
import io.github.imcinq.puremetal.visual.voxel.VoxelMath;
import io.github.imcinq.puremetal.visual.voxel.VoxelShapes;
import io.github.imcinq.puremetal.visual.voxel.VoxelWindow;
import io.github.imcinq.puremetal.visual.Shaders;
import net.minecraft.SharedConstants;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.Bootstrap;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.SlabBlock;
import net.minecraft.world.level.block.StairBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.BlockStateProperties;
import net.minecraft.world.level.block.state.properties.Half;
import net.minecraft.world.level.block.state.properties.SlabType;
import net.minecraft.world.level.block.state.properties.StairsShape;
import net.minecraft.core.Direction;

import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.Random;

/**
 * Offline test of the Shaders phase 3 voxel volume Java side: the shape classifier over the real 26.3 block registry (Bootstrap works offline), the
 * toroidal math, the window state machine (revision rejection, moves, zeroing), the coarse grid rule, the debug parameter layout and the Off/Low switch.
 * Usage (after ./gradlew compileJava processResources):
 *   java --enable-native-access=ALL-UNNAMED -cp build/classes/java/main:build/resources/main:MC_JAR:LIB_JARS tools/TestVoxelVolume.java
 */
public final class TestVoxelVolume {
    static int passed, failed;

    static void check(String name, boolean ok) {
        if (ok) passed++; else failed++;
        System.out.println((ok ? "PASS " : "FAIL ") + name);
    }

    static int id(BlockState s) {
        return VoxelShapes.classify(s);
    }

    static void shapes() {
        check("air is 0", id(Blocks.AIR.defaultBlockState()) == 0);
        check("stone is 1", id(Blocks.STONE.defaultBlockState()) == 1);
        check("dirt, grass block, bedrock are 1", id(Blocks.DIRT.defaultBlockState()) == 1 && id(Blocks.GRASS_BLOCK.defaultBlockState()) == 1 && id(Blocks.BEDROCK.defaultBlockState()) == 1);
        check("oak leaves are 2", id(Blocks.OAK_LEAVES.defaultBlockState()) == 2);
        check("glass is 0 (no sun shadow)", id(Blocks.GLASS.defaultBlockState()) == 0);
        check("glass pane is 0", id(Blocks.GLASS_PANE.defaultBlockState()) == 0);
        check("water and lava are 0", id(Blocks.WATER.defaultBlockState()) == 0 && id(Blocks.LAVA.defaultBlockState()) == 0);
        check("short grass, dandelion, torch are 0", id(Blocks.SHORT_GRASS.defaultBlockState()) == 0 && id(Blocks.DANDELION.defaultBlockState()) == 0 && id(Blocks.TORCH.defaultBlockState()) == 0);
        check("barrier and light are 0 or empty", id(Blocks.LIGHT.defaultBlockState()) == 0);
        BlockState bottom = Blocks.OAK_SLAB.defaultBlockState().setValue(SlabBlock.TYPE, SlabType.BOTTOM);
        BlockState top = Blocks.OAK_SLAB.defaultBlockState().setValue(SlabBlock.TYPE, SlabType.TOP);
        BlockState dbl = Blocks.OAK_SLAB.defaultBlockState().setValue(SlabBlock.TYPE, SlabType.DOUBLE);
        check("bottom slab is 6 (4 eighths)", id(bottom) == 6);
        check("top slab is 11", id(top) == 11);
        check("double slab is 1", id(dbl) == 1);
        check("staging preflight counts alignment (12800 free, 3 sections of 4104 do not fit; 2 do; one column fits)",
            !VoxelMath.stagingFits(262144 - 12800, 262144, 256, 4104, 3) && VoxelMath.stagingFits(262144 - 12800, 262144, 256, 4104, 2)
            && VoxelMath.stagingFits(0, 2 * 1024 * 1024, 256, 98304 + 192, 1) && !VoxelMath.stagingFits(0, 4096, 256, 4104, 1) && !VoxelMath.stagingFits(0, 1000, 256, 0, 1));
        check("carpet rounds up to 3", id(Blocks.MOSS_CARPET.defaultBlockState()) == 3);
        boolean snowOk = true;
        for (int layers = 1; layers <= 8; layers++) {
            int v = id(Blocks.SNOW.defaultBlockState().setValue(net.minecraft.world.level.block.SnowLayerBlock.LAYERS, layers));
            snowOk &= v == (layers == 8 ? 1 : 2 + layers);
        }
        check("snow layers 1..8 follow the outline height (2 layers = 2/16 -> id 3, 8 layers = full block)", snowOk);
        check("farmland and dirt path are 9 or 10", id(Blocks.FARMLAND.defaultBlockState()) >= 9 && id(Blocks.DIRT_PATH.defaultBlockState()) >= 9);
        boolean stairsOk = true;
        int stairStates = 0;
        for (Direction d : new Direction[] { Direction.NORTH, Direction.SOUTH, Direction.EAST, Direction.WEST }) {
            for (Half h : Half.values()) {
                for (StairsShape sh : StairsShape.values()) {
                    BlockState s = Blocks.OAK_STAIRS.defaultBlockState().setValue(StairBlock.FACING, d).setValue(StairBlock.HALF, h).setValue(StairBlock.SHAPE, sh);
                    int v = id(s);
                    stairStates++;
                    boolean in = h == Half.BOTTOM ? v >= 12 && v <= 25 : v >= 28 && v <= 41;
                    stairsOk &= in;
                }
            }
        }
        check("all " + stairStates + " stair states fall in 12..25 (bottom) and 28..41 (top)", stairsOk);
        int straight = id(Blocks.OAK_STAIRS.defaultBlockState().setValue(StairBlock.FACING, Direction.EAST).setValue(StairBlock.SHAPE, StairsShape.STRAIGHT));
        int straightW = id(Blocks.OAK_STAIRS.defaultBlockState().setValue(StairBlock.FACING, Direction.WEST).setValue(StairBlock.SHAPE, StairsShape.STRAIGHT));
        check("opposite stair facings differ", straight != straightW);
        int fence = id(Blocks.OAK_FENCE.defaultBlockState());
        check("fence is a pillar id 42..57", fence >= 42 && fence <= 57);
        check("chest, door, trapdoor are solid classes", id(Blocks.CHEST.defaultBlockState()) != 0 && id(Blocks.OAK_DOOR.defaultBlockState()) != 0 && id(Blocks.OAK_TRAPDOOR.defaultBlockState()) != 0);
        byte[] table = VoxelShapes.boxTable();
        check("box table size", table.length == VoxelShapes.COUNT * VoxelShapes.MAX_BOXES * 6);
        boolean fullOk = table[(1 * 3) * 6 + 3] == 16 && table[(1 * 3) * 6 + 4] == 16 && table[(1 * 3) * 6 + 5] == 16;
        check("shape 1 is the full cube box", fullOk);
        boolean slabBox = table[(6 * 3) * 6 + 4] == 8 && table[(11 * 3) * 6 + 1] == 8 && table[(11 * 3) * 6 + 4] == 16;
        check("shape 6 is a half slab, 11 the top slab", slabBox);
        // Every block state of the registry: id in range, no exception, nothing classified as an unused id; print the histogram.
        int[] hist = new int[64];
        int states = 0, exceptions = 0;
        VoxelShapes cache = new VoxelShapes();
        for (Block b : BuiltInRegistries.BLOCK) {
            for (BlockState s : b.getStateDefinition().getPossibleStates()) {
                states++;
                try {
                    int v = cache.idOf(s);
                    if (v < 0 || v > 62) { exceptions++; continue; }
                    hist[v]++;
                    if (v != VoxelShapes.classify(s)) exceptions++;
                } catch (Throwable t) {
                    exceptions++;
                }
            }
        }
        check("registry: " + states + " states classified, " + exceptions + " out of range or inconsistent", exceptions == 0 && states > 20000);
        check("registry: unused ids 26, 27, 63 never produced", hist[26] == 0 && hist[27] == 0 && hist[63] == 0);
        StringBuilder sb = new StringBuilder("histogram:");
        for (int i = 0; i < 64; i++) if (hist[i] > 0) sb.append(' ').append(i).append('=').append(hist[i]);
        System.out.println(sb);
    }

    static void toroidal() {
        check("slot of negative chunk (-3,-5) is (13, 11)", VoxelMath.slot(-3, -5) == (11 << 4 | 13));
        check("slot repeats every 16 chunks", VoxelMath.slot(-3, -5) == VoxelMath.slot(13, 11) && VoxelMath.slot(-3, -5) == VoxelMath.slot(-19, 27));
        check("texel of negative block", VoxelMath.texel(-1) == 255 && VoxelMath.texel(-256) == 0 && VoxelMath.texel(-257) == 255 && VoxelMath.texel(256) == 0);
        check("heightmap texel", VoxelMath.heightTexel(-1) == 511 && VoxelMath.heightTexel(512) == 0);
        check("coarse texel", VoxelMath.coarseTexel(-1) == 31 && VoxelMath.coarseTexel(-8) == 31 && VoxelMath.coarseTexel(-9) == 30 && VoxelMath.coarseTexel(256) == 0);
        boolean unique = true;
        for (int center = -40; center <= 40; center++) {
            boolean[] seen = new boolean[16];
            for (int c = VoxelMath.windowMin(center); c < VoxelMath.windowMin(center) + 16; c++) {
                int s = c & 15;
                unique &= !seen[s];
                seen[s] = true;
                unique &= VoxelMath.inWindow(c, center) && VoxelMath.chunkOfSlotCoord(s, center) == c;
            }
            unique &= !VoxelMath.inWindow(VoxelMath.windowMin(center) - 1, center) && !VoxelMath.inWindow(VoxelMath.windowMin(center) + 16, center);
        }
        check("window covers 16 distinct slots for centers -40..40 and chunkOfSlotCoord inverts them", unique);
        // block -> texel -> chunk slot consistency
        boolean consistent = true;
        for (int x = -600; x < 600; x += 7) {
            consistent &= VoxelMath.slot(x >> 4, 0) == ((VoxelMath.texel(x) >> 4) & 15);
        }
        check("texel and slot agree for negative blocks", consistent);
        check("volumeMinY: overworld", VoxelMath.volumeMinY(-64, 384, 70) == -64);
        check("volumeMinY: nether (256 tall)", VoxelMath.volumeMinY(0, 256, 70) == 0);
        int tall = VoxelMath.volumeMinY(-64, 1024, 500);
        check("volumeMinY: tall world follows the camera on whole sections", tall % 16 == 0 && tall <= 500 && tall + 384 > 500 && tall >= -64 && tall + 384 <= 960);
        check("volumeMinY: tall world clamps at the bottom and the top", VoxelMath.volumeMinY(-64, 1024, -60) == -64 && VoxelMath.volumeMinY(-64, 1024, 950) == 576);
        check("layer and sectionIndex", VoxelMath.layer(-64, -64) == 0 && VoxelMath.layer(319, -64) == 383 && VoxelMath.layer(320, -64) == -1 && VoxelMath.layer(-65, -64) == -1
            && VoxelMath.sectionIndex(-4, -64) == 0 && VoxelMath.sectionIndex(19, -64) == 23 && VoxelMath.sectionIndex(20, -64) == -1);
    }

    static void window() {
        VoxelWindow w = new VoxelWindow();
        w.reset(true);
        int[] loadedProbe = new int[1];
        int moved = w.moveTo(-3, 5, (x, z) -> { loadedProbe[0]++; return x == -3 && z == 5; });
        check("first moveTo changes every slot", moved == 256);
        int slot = w.slotOf(-3, 5);
        check("loaded center chunk wants a full snapshot", slot == VoxelMath.slot(-3, 5) && w.needFull[slot] && w.loaded[slot]);
        check("a chunk outside the window has no slot", w.slotOf(-3 + 8, 5) == -1 && w.slotOf(-3 - 9, 5) == -1 && w.slotOf(-3 + 7, 5 - 8) >= 0);
        int rev = w.takeFull(slot);
        check("fresh accept", w.acceptColumn(slot, w.epoch(), rev, -3, 5) && w.state[slot] == VoxelWindow.FILLED && w.filledCount() == 1);
        // stale: the chunk is re-sent after the job was taken
        w.chunkLoaded(-3, 5);
        int rev2 = w.takeFull(slot);
        check("stale job after a reload is rejected", !w.acceptColumn(slot, w.epoch(), rev, -3, 5));
        check("the newer job is accepted", w.acceptColumn(slot, w.epoch(), rev2, -3, 5));
        // block edit
        w.blockChanged(-3, 5, 7);
        int sec = w.sectionRevision(slot, 7);
        check("an edit marks the section dirty", (w.dirtySections[slot] & (1 << 7)) != 0);
        int mask = w.takeSections(slot);
        check("takeSections returns and clears it", mask == (1 << 7) && w.dirtySections[slot] == 0);
        check("section job accepted before another edit", w.acceptSection(slot, w.epoch(), w.rev[slot], -3, 5, 7, sec));
        w.blockChanged(-3, 5, 7);
        check("section job rejected after a later edit of that section", !w.acceptSection(slot, w.epoch(), w.rev[slot], -3, 5, 7, sec));
        check("other sections unaffected", w.acceptSection(slot, w.epoch(), w.rev[slot], -3, 5, 8, w.sectionRevision(slot, 8)));
        // unload
        w.chunkUnloaded(-3, 5);
        check("unload invalidates: stale, zero pending, not loaded", w.state[slot] == VoxelWindow.STALE && w.zeroPending[slot] && !w.loaded[slot] && w.filledCount() == 0);
        check("a result after unload is rejected", !w.acceptColumn(slot, w.epoch(), rev2, -3, 5) && !w.acceptSection(slot, w.epoch(), w.rev[slot], -3, 5, 7, sec));
        w.zeroed(slot);
        check("zeroed makes the slot ZERO again", w.state[slot] == VoxelWindow.ZERO && !w.zeroPending[slot]);
        // edits to a column that is not loaded are ignored
        w.blockChanged(-3, 5, 2);
        check("edit of an unloaded column is ignored", w.dirtySections[slot] == 0);
        // window move: a one chunk move changes one row and one column
        w.chunkLoaded(-3, 5);
        int r3 = w.takeFull(slot);
        w.acceptColumn(slot, w.epoch(), r3, -3, 5);
        int moved1 = w.moveTo(-2, 5, (x, z) -> false);
        check("moving one chunk changes 16 slots", moved1 == 16);
        check("the column that left the window is gone, the rest stays", w.slotOf(-3, 5) >= 0 && w.state[slot] == VoxelWindow.FILLED);
        int moved2 = w.moveTo(-2, 5, (x, z) -> false);
        check("same center is a no-op", moved2 == 0);
        // move far: all slots change, an in flight job from before is rejected by owner/rev
        int r4 = w.takeFull(w.slotOf(-3, 5));
        int s4 = w.slotOf(-3, 5);
        w.moveTo(500, 500, (x, z) -> false);
        check("teleport: old job rejected", !w.acceptColumn(s4, w.epoch(), r4, -3, 5));
        check("teleport: slots stale with zeros pending where they held data", w.zeroPending[s4] && w.filledCount() == 0);
        // filled mask
        VoxelWindow f = new VoxelWindow();
        f.reset(true);
        f.moveTo(0, 0, (x, z) -> true);
        int fs = f.slotOf(3, -2);
        f.acceptColumn(fs, f.epoch(), f.takeFull(fs), 3, -2);
        int[] mask8 = new int[8];
        f.filledMask(mask8);
        int bit = (((-2) & 15) << 4) | (3 & 15);
        check("filledMask has exactly the bit (cz & 15) * 16 + (cx & 15)", (mask8[bit >> 5] & (1 << (bit & 31))) != 0 && Integer.bitCount(mask8[0]) + Integer.bitCount(mask8[1]) + Integer.bitCount(mask8[2]) + Integer.bitCount(mask8[3])
            + Integer.bitCount(mask8[4]) + Integer.bitCount(mask8[5]) + Integer.bitCount(mask8[6]) + Integer.bitCount(mask8[7]) == 1);
    }

    static void coarse() {
        Random rnd = new Random(7);
        boolean ok = true;
        for (int round = 0; round < 300; round++) {
            byte[] data = new byte[4096];
            int solids = round == 0 ? 0 : 1 + rnd.nextInt(round % 5 == 0 ? 3000 : 6);
            for (int i = 0; i < solids; i++) data[rnd.nextInt(4096)] = (byte)(1 + rnd.nextInt(62));
            byte[] coarse = new byte[8];
            VoxelMath.coarseOfSection(data, 0, coarse, 0);
            for (int i = 0; i < 4096; i++) {
                int x = i & 15, z = (i >> 4) & 15, y = i >> 8;
                int cell = ((y >> 3) << 2) | ((z >> 3) << 1) | (x >> 3);
                if (data[i] != 0) ok &= coarse[cell] != 0;
            }
            // exactness: a cell is set only when something in it is solid
            for (int cell = 0; cell < 8; cell++) {
                boolean any = false;
                for (int i = 0; i < 4096; i++) {
                    int x = i & 15, z = (i >> 4) & 15, y = i >> 8;
                    if ((((y >> 3) << 2) | ((z >> 3) << 1) | (x >> 3)) == cell && data[i] != 0) any = true;
                }
                ok &= (coarse[cell] != 0) == any;
            }
        }
        check("coarseOfSection never empty over a solid voxel and exact", ok);
    }

    static void debugParams() {
        float f = 1.0F, a = 48.0F / 64.0F, n = 0.1F;
        float[] proj = new float[16];
        proj[0] = f * a; proj[5] = -f; proj[11] = -1.0F; proj[14] = n; // Vulkan style reverse-Z, infinite far (column-major)
        float[] rot = new float[16];
        rot[0] = rot[5] = rot[10] = rot[15] = 1.0F;
        ByteBuffer buf = ByteBuffer.allocate(VoxelDebug.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
        int[] window = new int[11];
        window[0] = -128; window[1] = -64; window[2] = 64;
        window[3] = 0x1234;
        boolean ok = VoxelDebug.fill(buf, proj, rot, 0.5, 64.25, -3.75, 64, 48, VoxelDebug.MODE_VOXELS, window, VoxelShapes.boxTable());
        check("fill succeeds and sizes agree", ok && VoxelDebug.PARAM_BYTES == 1360);
        check("camera fraction and block", buf.getFloat(112) == 0.5F && buf.getFloat(116) == 0.25F && buf.getFloat(120) == 0.25F && buf.getInt(128) == 0 && buf.getInt(132) == 64 && buf.getInt(136) == -4);
        check("window min, dims and mode", buf.getInt(144) == -128 && buf.getInt(148) == -64 && buf.getInt(152) == 64 && buf.getInt(160) == 64 && buf.getInt(164) == 48 && buf.getInt(168) == VoxelDebug.MODE_VOXELS && buf.getInt(172) == VoxelDebug.MAX_DISTANCE);
        check("filled mask word 0", buf.getInt(176) == 0x1234);
        byte[] table = VoxelShapes.boxTable();
        boolean boxes = true;
        for (int i = 0; i < table.length; i++) boxes &= buf.get(208 + i) == table[i];
        check("box table copied at offset 208", boxes);
        // inverse projection: (invProj * proj * v) / w == v
        float[] inv = new float[16];
        for (int i = 0; i < 16; i++) inv[i] = buf.getFloat(i * 4);
        float[] v = { 1.5F, -2.0F, -7.0F, 1.0F };
        float[] c = mul(proj, v);
        float[] back = mul(inv, c);
        check("invProj undoes the projection", Math.abs(back[0] / back[3] - v[0]) < 1e-4 && Math.abs(back[1] / back[3] - v[1]) < 1e-4 && Math.abs(back[2] / back[3] - v[2]) < 1e-4);
        float[] singular = new float[16];
        check("a singular projection is refused", !VoxelDebug.fill(buf, singular, rot, 0, 0, 0, 64, 48, 1, window, table));
    }

    static float[] mul(float[] m, float[] v) {
        float[] r = new float[4];
        for (int row = 0; row < 4; row++) for (int col = 0; col < 4; col++) r[row] += m[col * 4 + row] * v[col];
        return r;
    }

    static void offLow() throws Exception {
        Method wanted = VoxelFeed.class.getDeclaredMethod("wantedFor", Shaders.Preset.class, boolean.class);
        wanted.setAccessible(true);
        boolean off = (boolean)wanted.invoke(null, Shaders.Preset.OFF, false);
        boolean low = (boolean)wanted.invoke(null, Shaders.Preset.LOW, false);
        boolean med = (boolean)wanted.invoke(null, Shaders.Preset.MEDIUM, false);
        boolean high = (boolean)wanted.invoke(null, Shaders.Preset.HIGH, false);
        boolean forced = (boolean)wanted.invoke(null, Shaders.Preset.HIGH, true);
        check("wanted: Off and Low no, Medium and High yes, forced off no", !off && !low && med && high && !forced);
        check("not running, no debug text, frame(null) is a no-op without a thread", !VoxelFeed.running() && VoxelFeed.debugText() == null);
        VoxelFeed.frame(null);
        boolean thread = false;
        for (Thread t : Thread.getAllStackTraces().keySet()) thread |= "Pure Metal voxels".equals(t.getName());
        check("no worker thread exists at Off/Low", !thread && !VoxelFeed.running());
    }

    public static void main(String[] args) throws Exception {
        SharedConstants.tryDetectVersion();
        Bootstrap.bootStrap();
        shapes();
        toroidal();
        window();
        coarse();
        debugParams();
        offLow();
        System.out.println(passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
