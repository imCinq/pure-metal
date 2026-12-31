package io.github.imcinq.puremetal.perf;

import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import com.mojang.renderpearl.api.pipeline.IndexType;
import java.nio.ByteBuffer;
import java.util.AbstractList;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.EnumMap;
import java.util.List;
import net.minecraft.client.renderer.BindGroupLayouts;
import net.minecraft.client.renderer.DynamicGpuData;
import net.minecraft.client.renderer.DynamicGpuDataStorage;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.renderer.chunk.ChunkSectionsToRender;
import net.minecraft.client.renderer.chunk.CompiledSectionMesh;
import net.minecraft.client.renderer.chunk.SectionMesh;
import net.minecraft.client.renderer.chunk.SectionRenderDispatcher;
import net.minecraft.client.renderer.culling.Frustum;
import net.minecraft.core.BlockPos;
import net.minecraft.world.phys.Vec3;
import org.jspecify.annotations.Nullable;

/**
 * Builds the frame's list of chunk draws. Minecraft looks every section and layer up in hash maps and makes two objects per draw, every frame; at 32 chunks
 * that takes longer than anything else on the render thread. Here each mesh remembers where its vertices are (dropped when the terrain buffers move or
 * free it) and the draws go straight into int arrays. The list is the same as Minecraft's with {@link TerrainFaceCulling}, in the same order.
 *
 * <p>Render thread only, under the dispatcher's lock. Opt-out: {@code -Dpuremetal.terrainList=false}. {@code -Dpuremetal.terrainListCheck=true} builds
 * Minecraft's list too and compares them.
 */
public final class TerrainDrawList {
    public static final boolean CHECK = Boolean.getBoolean("puremetal.terrainListCheck");
    public static volatile boolean active = true;

    private static final int COMMAND_WORDS = 5;
    private static final int INFO_WORDS = DynamicGpuData.CHUNK_SECTION_UBO_SIZE / 4;
    private static final int TEXEL_BYTES = BindGroupLayouts.TERRAIN_VERTEX_TEXEL_FORMAT.blockSize();
    private static final ChunkSectionLayer[] LAYERS = ChunkSectionLayer.values();
    private static final Slot[] NO_SLOTS = new Slot[0];

    /** Raised when a terrain buffer closes: every remembered position is void. */
    private static volatile int epoch;
    /** Set by the first allocation change that reaches {@link #allocationChanged}. Without that hook nothing may be remembered. */
    private static volatile boolean tracked;

    /** Implemented by CompiledSectionMesh. */
    public interface Holder {
        @Nullable Slots puremetal$slots();

        void puremetal$setSlots(@Nullable Slots slots);
    }

    public record Slots(int epoch, Slot[] layers) {
    }

    /** One uploaded layer of one mesh. */
    public static final class Slot {
        private final int layer;
        private final TerrainFaceCulling.@Nullable Buckets buckets;
        private final GpuBuffer vertexBuffer;
        private final @Nullable GpuBuffer indexBuffer;
        private final @Nullable IndexType indexType;
        private final int indexCount, firstIndex, vertexStart, faceStart;

        private Slot(ChunkSectionLayer layer, SectionMesh.SectionDraw draw, SectionRenderDispatcher.RenderSectionBufferSlice slice,
                     TerrainFaceCulling.@Nullable Buckets buckets) {
            this.layer = layer.ordinal();
            this.buckets = buckets;
            this.vertexBuffer = slice.vertexBuffer();
            boolean sorted = draw.hasCustomIndexBuffer();
            this.indexBuffer = sorted ? slice.indexBuffer() : null;
            this.indexType = sorted ? draw.indexType() : null;
            this.indexCount = draw.indexCount();
            this.firstIndex = sorted ? (int) (slice.indexBufferOffset() / draw.indexType().bytes) : 0;
            long faces = Long.divideUnsigned(draw.indexCount(), 6L);
            this.vertexStart = (int) Long.divideUnsigned(slice.vertexBufferOffset(), TEXEL_BYTES);
            this.faceStart = (int) Long.divideUnsigned(slice.vertexBufferOffset() + faces * layer.vertexBufferFaceSize(), TEXEL_BYTES);
        }
    }

    /**
     * Fixed-size records that Minecraft's own buffer code takes as a list. It places the buffer at each record and asks it to write itself, in order and
     * without gaps, so the first one writes them all.
     */
    private static class Words extends AbstractList<DynamicGpuDataStorage.DynamicGpuData> {
        private static final DynamicGpuDataStorage.DynamicGpuData WRITTEN = buffer -> { };
        private final int stride;
        private final DynamicGpuDataStorage.DynamicGpuData all = this::writeAll;
        int[] words = new int[256];
        int count;

        private Words(int stride) {
            this.stride = stride;
        }

        final int grow() {
            int at = this.count++ * this.stride;
            if (at + this.stride > this.words.length) {
                this.words = Arrays.copyOf(this.words, Math.max(this.words.length * 2, at + this.stride));
            }
            return at;
        }

        private void writeAll(ByteBuffer buffer) {
            buffer.asIntBuffer().put(this.words, 0, this.count * this.stride);
        }

        @Override
        public DynamicGpuDataStorage.DynamicGpuData get(int index) {
            return index == 0 ? this.all : WRITTEN;
        }

        @Override
        public int size() {
            return this.count;
        }

        // Lists compare by content; these are reused and only ever meant as themselves.
        @Override
        public boolean equals(Object other) {
            return this == other;
        }

        @Override
        public int hashCode() {
            return System.identityHashCode(this);
        }
    }

    /** Draws that share their buffers: one indirect draw call. */
    private static final class Group extends Words {
        private @Nullable GpuBuffer vertexBuffer, indexBuffer;
        private @Nullable IndexType indexType;

        private Group() {
            super(COMMAND_WORDS);
        }

        private boolean matches(Slot slot) {
            return this.vertexBuffer == slot.vertexBuffer && this.indexBuffer == slot.indexBuffer && this.indexType == slot.indexType;
        }

        private void add(int indexCount, int firstIndex, int baseVertex, int instance) {
            int at = this.grow();
            int[] w = this.words;
            w[at] = indexCount;
            w[at + 1] = 1;
            w[at + 2] = firstIndex;
            w[at + 3] = baseVertex;
            w[at + 4] = instance;
        }

        private void reverse() {
            int[] w = this.words;
            for (int a = 0, b = (this.count - 1) * COMMAND_WORDS; a < b; a += COMMAND_WORDS, b -= COMMAND_WORDS) {
                for (int i = 0; i < COMMAND_WORDS; i++) {
                    int swap = w[a + i];
                    w[a + i] = w[b + i];
                    w[b + i] = swap;
                }
            }
        }
    }

    private final Words infos = new Words(INFO_WORDS);
    private final List<Group> pool = new ArrayList<>();
    private int pooled;
    private final List<List<Group>> groups = new ArrayList<>();
    private final int[] ranges = new int[TerrainFaceCulling.RANGE_WORDS];
    private int largestIndexCount;

    public TerrainDrawList() {
        for (ChunkSectionLayer ignored : LAYERS) {
            this.groups.add(new ArrayList<>());
        }
    }

    /** The terrain buffers are about to move or free this mesh. */
    public static void allocationChanged(Object mesh) {
        tracked = true;
        if (mesh instanceof Holder holder) {
            holder.puremetal$setSlots(null);
        }
    }

    public static synchronized void buffersClosed() {
        epoch++;
    }

    public static boolean ready() {
        return active && tracked && !TerrainRangeBounds.active();
    }

    /**
     * Collects the draws of the visible sections. False: a mesh of an unknown kind, Minecraft has to build this list.
     *
     * @param frustum null: do not cull by the frustum
     * @param sway see {@link CullSway}
     */
    public boolean collect(List<SectionRenderDispatcher.RenderSection> sections, SectionRenderDispatcher dispatcher, boolean ordered,
                           long now, long fade, Vec3 cam, @Nullable Frustum frustum, double sway) {
        this.clear();
        if (HiddenTerrain.ENABLED) {
            HiddenTerrain.frame(net.minecraft.client.Minecraft.getInstance().level, cam);
        }
        int currentEpoch = epoch;
        for (int s = 0, end = sections.size(); s < end; s++) {
            SectionRenderDispatcher.RenderSection section = sections.get(s);
            SectionMesh mesh = section.getSectionMesh();
            if (mesh == CompiledSectionMesh.EMPTY || mesh == CompiledSectionMesh.UNCOMPILED) {
                if (HiddenTerrain.ENABLED && mesh == CompiledSectionMesh.EMPTY && HiddenTerrain.empty(section.getRenderOrigin())) {
                    this.clear();
                    s = -1;
                }
                continue;
            }
            if (!(mesh instanceof Holder holder)) {
                return false;
            }
            Slots slots = holder.puremetal$slots();
            if (slots == null || slots.epoch != currentEpoch) {
                slots = find(mesh, dispatcher, currentEpoch);
                holder.puremetal$setSlots(slots);
            }
            if (slots.layers.length == 0) {
                continue;
            }
            BlockPos origin = section.getRenderOrigin();
            if (HiddenTerrain.ENABLED) {
                boolean hidden = HiddenTerrain.hidden(origin);
                if (HiddenTerrain.active) {
                    int faces = 0;
                    for (Slot slot : slots.layers) faces += slot.indexCount / 6;
                    HiddenTerrain.count(faces, hidden);
                }
                if (hidden) {
                    continue;
                }
            }
            float relX = (float) (cam.x - origin.getX());
            float relY = (float) (cam.y - origin.getY());
            float relZ = (float) (cam.z - origin.getZ());
            for (Slot slot : slots.layers) {
                TerrainFaceCulling.Buckets buckets = slot.buckets;
                int mask = 0;
                if (buckets != null) {
                    mask = buckets.visibleMask(relX, relY, relZ);
                    if (mask == 0 || frustum != null && !buckets.layerVisible(frustum, origin, cam, sway)) {
                        continue;
                    }
                }
                if (slot.indexBuffer == null && slot.indexCount > this.largestIndexCount) {
                    this.largestIndexCount = slot.indexCount;
                }
                int instance = this.infos.count;
                int at = this.infos.grow();
                int[] w = this.infos.words;
                w[at] = origin.getX();
                w[at + 1] = origin.getY();
                w[at + 2] = origin.getZ();
                w[at + 3] = Float.floatToRawIntBits(section.getVisibility(now, fade));
                w[at + 4] = slot.vertexStart;
                w[at + 5] = slot.faceStart;
                Group group = this.group(slot, ordered);
                if (buckets == null) {
                    group.add(slot.indexCount, slot.firstIndex, 0, instance);
                } else {
                    int[] r = this.ranges;
                    int n = buckets.ranges(mask, r);
                    for (int i = 0; i < n; i += TerrainFaceCulling.RANGE_STRIDE) {
                        group.add(r[i + 1] * 6, 0, r[i] * 4, instance);
                    }
                }
            }
        }
        return true;
    }

    private static Slots find(SectionMesh mesh, SectionRenderDispatcher dispatcher, int currentEpoch) {
        Slot[] found = NO_SLOTS;
        for (ChunkSectionLayer layer : LAYERS) {
            SectionMesh.SectionDraw draw = mesh.getSectionDraw(layer);
            if (draw == null) {
                continue;
            }
            SectionRenderDispatcher.RenderSectionBufferSlice slice = dispatcher.getRenderSectionSlice(mesh, layer);
            if (slice == null || draw.hasCustomIndexBuffer() && slice.indexBuffer() == null) {
                continue;
            }
            TerrainFaceCulling.Buckets buckets = layer != ChunkSectionLayer.TRANSLUCENT && !draw.hasCustomIndexBuffer()
                && mesh instanceof TerrainFaceCulling.CompiledMeshBucketsHolder holder ? holder.puremetal$faceBuckets(layer) : null;
            found = Arrays.copyOf(found, found.length + 1);
            found[found.length - 1] = new Slot(layer, draw, slice, buckets);
        }
        return new Slots(currentEpoch, found);
    }

    private Group group(Slot slot, boolean ordered) {
        List<Group> list = this.groups.get(slot.layer);
        // Back to front: a draw may only join the group right before it.
        int stop = ordered && LAYERS[slot.layer].translucent() ? Math.max(0, list.size() - 1) : 0;
        for (int i = list.size() - 1; i >= stop; i--) {
            Group group = list.get(i);
            if (group.matches(slot)) {
                return group;
            }
        }
        if (this.pooled == this.pool.size()) {
            this.pool.add(new Group());
        }
        Group group = this.pool.get(this.pooled++);
        group.vertexBuffer = slot.vertexBuffer;
        group.indexBuffer = slot.indexBuffer;
        group.indexType = slot.indexType;
        list.add(group);
        return group;
    }

    private void clear() {
        for (int i = 0; i < this.pooled; i++) {
            Group group = this.pool.get(i);
            group.count = 0;
            group.vertexBuffer = null;
            group.indexBuffer = null;
        }
        this.pooled = 0;
        for (List<Group> list : this.groups) {
            list.clear();
        }
        this.infos.count = 0;
        this.largestIndexCount = 0;
    }

    public int largestIndexCount() {
        return this.largestIndexCount;
    }

    /** Writes the draw commands into the frame's command buffer. */
    @SuppressWarnings({"unchecked", "rawtypes"})
    public EnumMap<ChunkSectionLayer, List<ChunkSectionsToRender.GpuMultiDrawIndexedIndirect>> writeCommands(boolean ordered) {
        List<Group> batches = new ArrayList<>(this.pooled);
        for (ChunkSectionLayer layer : LAYERS) {
            List<Group> list = this.groups.get(layer.ordinal());
            if (ordered && layer.translucent()) {
                for (int i = list.size() - 1; i >= 0; i--) {
                    Group group = list.get(i);
                    group.reverse();
                    batches.add(group);
                }
            } else {
                batches.addAll(list);
            }
        }
        GpuBufferSlice[] slices = RenderSystem.getDynamicUniforms().writeChunkSectionCommands((List) batches);
        EnumMap<ChunkSectionLayer, List<ChunkSectionsToRender.GpuMultiDrawIndexedIndirect>> draws = new EnumMap<>(ChunkSectionLayer.class);
        int index = 0;
        for (ChunkSectionLayer layer : LAYERS) {
            int size = this.groups.get(layer.ordinal()).size();
            List<ChunkSectionsToRender.GpuMultiDrawIndexedIndirect> out = new ArrayList<>(size);
            for (int i = 0; i < size; i++, index++) {
                Group group = batches.get(index);
                out.add(new ChunkSectionsToRender.GpuMultiDrawIndexedIndirect(group.vertexBuffer.slice(),
                    group.indexBuffer != null ? group.indexBuffer.slice() : null, group.indexType, slices[index], group.count));
            }
            draws.put(layer, out);
        }
        if (CHECK) {
            Check.begin(batches, this.infos);
        }
        return draws;
    }

    @SuppressWarnings({"unchecked", "rawtypes"})
    public GpuBufferSlice writeInfos() {
        return RenderSystem.getDynamicUniforms().writeChunkSectionsInstanced((List) this.infos);
    }

    /** Time spent building the list, both ways, for {@code -Dpuremetal.benchAB=terrainList}. */
    public static final class Timing {
        public static final boolean ENABLED = "terrainList".equals(System.getProperty("puremetal.benchAB"));
        private static final long[] nanos = new long[2];
        private static final int[] frames = new int[2];

        private Timing() {
        }

        public static void add(boolean fast, long time) {
            int i = fast ? 1 : 0;
            nanos[i] += time;
            if (++frames[i] == 500) {
                org.slf4j.LoggerFactory.getLogger("puremetal").info("TERRAIN-LIST {} {} us per frame", fast ? "new" : "old", nanos[i] / 500 / 1000);
                nanos[i] = 0;
                frames[i] = 0;
            }
        }
    }

    /** {@code -Dpuremetal.terrainListCheck=true}: Minecraft builds its list right after this one and must come to the same draws. */
    public static final class Check {
        public static boolean running;
        private static List<Group> expected = List.of();
        private static Words infos;
        private static int group, frames, bad;
        private static long draws;
        private static @Nullable String problem;

        private Check() {
        }

        private static void begin(List<Group> batches, Words infoWords) {
            expected = batches;
            infos = infoWords;
            group = 0;
            problem = null;
        }

        private static void expect(boolean same, String what) {
            if (!same && problem == null) {
                problem = what;
            }
        }

        public static void commands(List<List<DynamicGpuData.IndexedDraw>> vanilla) {
            expect(vanilla.size() == expected.size(), "groups " + vanilla.size() + " vs " + expected.size());
            for (int g = 0; g < Math.min(vanilla.size(), expected.size()); g++) {
                List<DynamicGpuData.IndexedDraw> theirs = vanilla.get(g);
                Group ours = expected.get(g);
                expect(theirs.size() == ours.count, "group " + g + " draws " + theirs.size() + " vs " + ours.count);
                for (int i = 0; i < Math.min(theirs.size(), ours.count); i++) {
                    DynamicGpuData.IndexedDraw d = theirs.get(i);
                    int at = i * COMMAND_WORDS;
                    int[] w = ours.words;
                    if (d.indexCount() != w[at] || d.instanceCount() != w[at + 1] || d.firstIndex() != w[at + 2] || d.baseVertex() != w[at + 3]
                        || d.baseInstance() != w[at + 4]) {
                        expect(false, "group " + g + " draw " + i + " " + d + " vs " + Arrays.toString(Arrays.copyOfRange(w, at, at + COMMAND_WORDS)));
                    }
                    draws++;
                }
            }
        }

        public static void buffers(ChunkSectionsToRender.GpuMultiDrawIndexedIndirect theirs) {
            if (group < expected.size()) {
                Group ours = expected.get(group++);
                expect(theirs.vertexBuffer().buffer() == ours.vertexBuffer
                    && (theirs.indexBuffer() == null ? null : theirs.indexBuffer().buffer()) == ours.indexBuffer
                    && theirs.indexType() == ours.indexType && theirs.drawCount() == ours.count, "buffers of group " + (group - 1));
            }
        }

        public static void infos(List<DynamicGpuData.ChunkSectionInfo> vanilla) {
            expect(vanilla.size() == infos.count, "sections " + vanilla.size() + " vs " + infos.count);
            for (int i = 0; i < Math.min(vanilla.size(), infos.count); i++) {
                DynamicGpuData.ChunkSectionInfo v = vanilla.get(i);
                int at = i * INFO_WORDS;
                int[] w = infos.words;
                // The clock moved on between the two lists, so a section that is fading in may differ a little.
                if (v.x() != w[at] || v.y() != w[at + 1] || v.z() != w[at + 2] || Math.abs(v.visibility() - Float.intBitsToFloat(w[at + 3])) > 0.2F
                    || v.bufferStartOffset() != w[at + 4] || v.bakedBufferOffset() != w[at + 5]) {
                    expect(false, "section " + i + " " + v);
                }
            }
        }

        public static void largest(int theirs, int ours) {
            expect(theirs == ours, "largest " + theirs + " vs " + ours);
        }

        public static void end() {
            expect(group == expected.size(), "compared " + group + " of " + expected.size() + " groups");
            frames++;
            if (problem != null && bad++ < 20) {
                org.slf4j.LoggerFactory.getLogger("puremetal").warn("TERRAIN-LIST-CHECK mismatch: {}", problem);
            }
            if (frames % 500 == 0) {
                org.slf4j.LoggerFactory.getLogger("puremetal").info("TERRAIN-LIST-CHECK {} frames, {} draws, {} mismatched frames", frames, draws, bad);
            }
        }
    }
}
