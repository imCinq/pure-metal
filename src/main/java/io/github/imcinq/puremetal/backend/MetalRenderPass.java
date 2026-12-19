package io.github.imcinq.puremetal.backend;

import com.mojang.logging.LogUtils;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import com.mojang.renderpearl.api.commands.GpuQueryPool;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.commands.RenderPass;
import com.mojang.renderpearl.api.pipeline.IndexType;
import com.mojang.renderpearl.api.pipeline.UniformType;
import com.mojang.renderpearl.backend.api.BackendRenderPipeline;
import com.mojang.renderpearl.backend.api.RenderPassBackend;
import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.util.TextureViewAndSampler;
import io.github.imcinq.puremetal.bench.Bench;
import java.nio.ByteBuffer;
import java.nio.FloatBuffer;
import java.nio.IntBuffer;
import java.nio.LongBuffer;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Supplier;
import org.jspecify.annotations.Nullable;
import org.lwjgl.PointerBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.slf4j.Logger;

/**
 * One Metal render command encoder. Uniform bindings are collected and flushed in a single native call right before
 * a draw, mirroring the Vulkan backend's push descriptors.
 */
final class MetalRenderPass implements RenderPassBackend {
    private static final Logger LOGGER = LogUtils.getLogger();
    private static final int MAX_BINDINGS = 64;
    private static boolean warnedIndexedFan;

    private final MetalCommandEncoder encoder;
    private final long device;
    private final RenderPass.RenderArea renderArea;
    /** 26.4: the descriptor (layout and every attachment), the open subpass and which attachments a subpass already started (cleared or loaded). */
    private final com.mojang.renderpearl.api.commands.RenderPassDescriptor descriptor;
    private final boolean[] startedAttachments;
    private int subpassIndex;
    // Per subpass (a subpass opens its own Metal encoder with its own attachments).
    private int width;
    private int height;
    private int depthFormat;
    /** The first color attachment is RGBA16F (the Shaders HDR world target): pipelines draw through their RGBA16F state variant. */
    private boolean colorHdr;
    /** The first color attachment's texture (null without color): only the world color texture takes the Shaders light packing variants, see {@link #applyPipeline}. */
    private @Nullable Object colorTexture;
    private @Nullable MetalPipeline pipeline;
    private final List<@Nullable Object> uniforms = new ArrayList<>();
    private boolean bindingsDirty;
    private boolean closed;
    private @Nullable MetalBuffer indexBuffer;
    private IndexType indexType = IndexType.SHORT;
    private int debugGroups;
    /**
     * What a pass needs to split itself and reopen (see {@link #segment}): the attachments (views, so a presented target that
     * rotated to a spare native texture is followed) and the label of the native pass. Null when the pass does not meet the contract.
     */
    record SegmentTargets(MetalTextureView color, MetalTextureView depth, @Nullable String label) {
    }

    private static final int MAX_VERTEX_SLOTS = 8;
    private final @Nullable SegmentTargets segmentTargets;
    // State recorded only when segmentTargets != null (the Shaders switch was on when the pass was created); with the switch off
    // every field below stays null/zero and no setter does anything beyond what it did before the segment existed.
    private boolean viewportSet;
    private int viewportX, viewportY, viewportWidth, viewportHeight;
    private boolean scissorSet;
    private int scissorX, scissorY, scissorWidth, scissorHeight;
    private final @Nullable MetalBuffer[] vertexBuffers; // always tracked: inPass water replays them, including on the 26.4 OIT pass (no segment targets)
    private final long[] vertexOffsets;
    private byte @Nullable [] pushBytes;
    private int pushLength = -1;
    private final @Nullable List<String> groupLabels;
    private boolean inSegment;
    private float probeRegionX,probeRegionY,probeRegionZ;
    private boolean probeRegionKnown;
    private static boolean probeStateLogged;
    /** Buffer identity matters: another allocation may later reuse a closed buffer's native address. */
    private record TexelViewKey(MetalBuffer buffer, long offset, long length, int format) {
    }

    /** Created on first use; views are released at pass end (the command buffer keeps them alive). */
    private @Nullable Map<TexelViewKey, Long> texelViews;
    // Native scratch for binding flushes, reused for the life of the pass.
    private final long scratch = MemoryUtil.nmemAlloc(MAX_BINDINGS * (4 + 4 + 8 + 8));
    private final long kinds = this.scratch;
    private final long indices = this.kinds + MAX_BINDINGS * 4L;
    private final long objects = this.indices + MAX_BINDINGS * 4L;
    private final long offsets = this.objects + MAX_BINDINGS * 8L;

    MetalRenderPass(
        final MetalCommandEncoder encoder, final com.mojang.renderpearl.api.commands.RenderPassDescriptor descriptor, final boolean[] startedAttachments,
        final MetalCommandEncoder.Subpass first, final @Nullable SegmentTargets segmentTargets
    ) {
        this.segmentTargets = segmentTargets;
        this.vertexBuffers = new MetalBuffer[MAX_VERTEX_SLOTS];
        this.vertexOffsets = new long[MAX_VERTEX_SLOTS];
        this.groupLabels = !encoder.device().debugLabels() ? null : new ArrayList<>();
        this.encoder = encoder;
        this.device = encoder.handle();
        this.descriptor = descriptor;
        this.startedAttachments = startedAttachments;
        this.renderArea = descriptor.renderArea();
        this.applySubpass(first);
    }

    private void applySubpass(final MetalCommandEncoder.Subpass subpass) {
        this.colorTexture = subpass.color0() != null ? subpass.color0().texture() : null;
        this.width = subpass.width();
        this.height = subpass.height();
        this.depthFormat = subpass.depthFormat();
        this.colorHdr = subpass.colorHdr();
    }

    /**
     * 26.4 subpasses (vanilla OIT): ends this subpass's Metal encoder and opens the next one with its own attachments. Input attachments
     * are then read as plain textures at the fragment's pixel (see {@link #prepareDraw}), which is valid because they are never color
     * targets of the subpass that reads them. The frontend sets the next subpass's pipeline; viewport, scissor and debug groups carry over.
     */
    @Override
    public void nextSubpass() {
        if (this.closed || this.inSegment) {
            throw new IllegalStateException("Cannot start the next subpass of a closed render pass");
        }
        int next = this.subpassIndex + 1;
        if (next >= this.descriptor.layout().subpasses().size()) {
            throw new IllegalStateException("Render pass " + this.descriptor.layout().name() + " has no subpass " + next);
        }
        boolean labels = this.encoder.device().debugLabels();
        if (labels) {
            for (int i = 0; i < this.debugGroups; i++) {
                MetalNative.popDebugGroup(this.device);
            }
        }
        MetalNative.passEnd(this.device);
        this.subpassIndex = next;
        this.applySubpass(this.encoder.beginSubpass(this.descriptor, next, this.startedAttachments));
        if (labels && this.groupLabels != null) {
            for (String text : this.groupLabels) {
                try (MemoryStack stack = MemoryStack.stackPush()) {
                    MetalNative.pushDebugGroup(this.device, MemoryUtil.memAddress(stack.UTF8Safe(text)));
                }
            }
        }
        this.pipeline = null;
        this.uniforms.clear();
        if (this.viewportSet) {
            MetalNative.passSetViewport(this.device, this.viewportX, this.viewportY, this.viewportWidth, this.viewportHeight);
        }
        if (this.scissorSet) {
            MetalNative.passSetScissor(this.device, this.scissorX, this.scissorY, this.scissorWidth, this.scissorHeight);
        }
        if (this.indexBuffer != null && !this.indexBuffer.isClosed()) {
            MetalNative.passSetIndexBuffer(this.device, this.indexBuffer.use().handle(), this.indexType == IndexType.INT ? 1 : 0);
        }
        // A new subpass is a new Metal encoder: vertex buffers bound in an earlier subpass stay bound for the caller, so bind them again.
        for (int slot = 0; slot < MAX_VERTEX_SLOTS; slot++) {
            MetalBuffer buffer = this.vertexBuffers[slot];
            if (buffer != null && !buffer.isClosed()) {
                MetalNative.passSetVertexBuffer(this.device, slot, buffer.use().handle(), this.vertexOffsets[slot]);
            }
        }
        this.bindingsDirty = true;
    }

    /** The texture an input attachment of the open subpass reads (its index in the subpass's input list), or null if unused. */
    private @Nullable MetalTextureView inputAttachment(final int inputIndex) {
        var inputs = this.descriptor.layout().subpass(this.subpassIndex).inputAttachments();
        if (inputIndex < 0 || inputIndex >= inputs.size()) {
            return null;
        }
        int index = inputs.getByte(inputIndex) & 0xFF;
        var attachments = this.descriptor.attachments();
        return index < attachments.size() && attachments.get(index) != null ? (MetalTextureView)attachments.get(index).textureView() : null;
    }

    int passWidth() {
        return this.width;
    }

    int passHeight() {
        return this.height;
    }

    void end() {
        this.closed = true;
        while (this.debugGroups > 0) {
            this.popDebugGroup();
        }
        if (this.texelViews != null) {
            for (long view : this.texelViews.values()) {
                MetalNative.release(view);
            }
            this.texelViews.clear();
        }
        MemoryUtil.nmemFree(this.scratch);
    }

    /**
     * What a pass must satisfy to be split by {@link #segment}: exactly one single-sample color attachment and a depth attachment
     * that shaders can read (all Pure Metal textures are private, single-sample and shader-readable, never memoryless; the depth
     * format and size are what can differ), both the size of the render area, which is the whole attachment. Null otherwise.
     */
    static @Nullable SegmentTargets segmentTargets(
        final int colorCount, final @Nullable MetalTextureView color, final @Nullable MetalTextureView depth,
        final RenderPass.RenderArea area, final int width, final int height, final @Nullable String label
    ) {
        if (colorCount != 1 || color == null || depth == null || width <= 0 || height <= 0) {
            return null;
        }
        if (area.x() != 0 || area.y() != 0 || area.width() != width || area.height() != height) {
            return null;
        }
        if (color.getWidth(0) != width || color.getHeight(0) != height || depth.getWidth(0) != width || depth.getHeight(0) != height) {
            return null;
        }
        GpuFormat depthFormat = depth.texture().getFormat();
        if (depthFormat != GpuFormat.D32_FLOAT && depthFormat != GpuFormat.D32_FLOAT_S8_UINT) {
            return null;
        }
        if ((depth.texture().usage() & GpuTexture.USAGE_TEXTURE_BINDING) == 0) {
            return null;
        }
        return new SegmentTargets(color, depth, label);
    }

    /**
     * Runs {@code work} between two halves of this one logical pass: the native pass ends through its normal close path (store
     * actions, deferred clears, traces, timestamps, Metal 4 publish), {@code work} records its own encoders, and the pass reopens
     * with Load on the color and the depth (no clear, so what the first half drew is the second half's starting point) and every
     * piece of state the frontend set is replayed. The frontend does not know about the split and will not send that state again.
     * Returns false, with nothing changed, if the pass does not qualify. Otherwise returns what {@code work} returned. If {@code work} throws, the pass is still reopened first.
     *
     * <p>Why each item is replayed (a new native encoder has none of it; {@code pm_pass_begin} resets the native binding cache
     * ({@code bindings}, {@code stateSet}, inline bytes, index buffer) on its normal and its merged path alike, so replaying sets
     * a fresh cache instead of colliding with a stale one):
     * <ul>
     * <li>debug groups: so later draws are still inside the groups the frontend opened, and its pops match;
     * <li>pipeline, through {@link #applyPipeline}: render pipeline, depth-stencil state, cull, fill mode, depth bias, stencil
     * reference (everything {@code pm_pass_set_pipeline} owns); uniform values stay in the Java list;
     * <li>viewport and scissor: a new encoder starts with the full attachment and the render area, so only a different
     * value the frontend set has to be sent again;
     * <li>vertex buffers per slot and the index buffer with its type: draws that follow assume them bound;
     * <li>push constants (inline bytes at their own slot): a draw after the split reads them without being sent again;
     * <li>{@code bindingsDirty}: every uniform buffer, texture, sampler and texel view is rebound at the next draw.
     * </ul>
     */
    private boolean canSegment(@Nullable final SegmentTargets targets) {
        return targets != null && !this.closed && !this.inSegment && !targets.color().isClosed() && !targets.depth().isClosed();
    }

    boolean segment(final SegmentWork work) {
        SegmentTargets targets = this.segmentTargets;
        if (!this.canSegment(targets)) {
            return false;
        }
        this.inSegment = true;
        try {
            if (this.encoder.device().debugLabels()) {
                for (int i = 0; i < this.debugGroups; i++) {
                    MetalNative.popDebugGroup(this.device);
                }
            }
            MetalNative.passEnd(this.device);
            Throwable failure = null;
            boolean ran = false;
            try {
                ran = work.run(this.device, targets.color().handle(), targets.depth().handle());
            } catch (RuntimeException | Error error) {
                failure = error;
            }
            try {
                this.reopen(targets);
            } catch (RuntimeException | Error error) {
                if (failure == null) {
                    failure = error;
                } else {
                    failure.addSuppressed(error);
                }
            }
            if (failure instanceof RuntimeException error) {
                throw error;
            }
            if (failure instanceof Error error) {
                throw error;
            }
            return ran;
        } finally {
            this.inSegment = false;
        }
    }

    /** Isolates an in-pass draw between two load/store boundaries for GPU timestamps. */
    boolean timedSegment(final String label, final java.util.function.LongPredicate work) {
        SegmentTargets targets = this.segmentTargets;
        if (!this.canSegment(targets)) return this.inPass(work);
        return this.segment((device, color, depth) -> {
            this.openSegment(targets, label);
            try {
                return work.test(device);
            } finally {
                MetalNative.passEnd(device);
            }
        });
    }

    private void reopen(final SegmentTargets targets) {
        this.openSegment(targets, targets.label());
        if (this.groupLabels != null) {
            for (String text : this.groupLabels) {
                try (MemoryStack stack = MemoryStack.stackPush()) {
                    MetalNative.pushDebugGroup(this.device, MemoryUtil.memAddress(stack.UTF8Safe(text)));
                }
            }
        }
        this.replayState();
    }

    private void openSegment(final SegmentTargets targets, final String name) {
        // Same as the first open of a non-clearing pass: a presented target may have to rotate to a spare texture first.
        targets.color().metalTexture().beforeWrite(false);
        long colorHandle = targets.color().handle();
        long depthHandle = targets.depth().handle();
        try (MemoryStack stack = MemoryStack.stackPush()) {
            LongBuffer textures = stack.longs(colorHandle);
            IntBuffer loads = stack.ints(0);
            FloatBuffer clears = stack.callocFloat(4);
            long label = name == null ? 0L : MemoryUtil.memAddress(stack.UTF8Safe(name));
            int ok = MetalNative.passBegin(
                this.device, 1, MemoryUtil.memAddress(textures), MemoryUtil.memAddress(loads), MemoryUtil.memAddress(clears),
                depthHandle, 0, 0.0, this.width, this.height,
                this.renderArea.x(), this.renderArea.y(), this.renderArea.width(), this.renderArea.height(), label
            );
            if (ok == 0) {
                throw new IllegalStateException("Metal could not reopen the render pass after the shaders segment");
            }
        }
    }

    /**
     * Runs native {@code work} that draws into this open pass with its own state (Shaders phase 8: the P1.5 water), then replays every piece of state the
     * frontend set, as after a segment (pipeline, viewport, scissor, vertex and index buffers, push constants, bindings at the next draw): the work leaves
     * the native binding cache reset. False, with nothing run, when the pass is closed or inside a segment.
     */
    boolean inPass(final java.util.function.LongPredicate work) {
        if (this.closed || this.inSegment) {
            return false;
        }
        try {
            return work.test(this.device);
        } finally {
            this.replayState();
        }
    }

    private void replayState() {
        MetalPipeline replayPipeline = this.pipeline;
        if (replayPipeline != null) {
            this.applyPipeline(replayPipeline, true);
        }
        if (this.viewportSet) {
            MetalNative.passSetViewport(this.device, this.viewportX, this.viewportY, this.viewportWidth, this.viewportHeight);
        }
        if (this.scissorSet) {
            MetalNative.passSetScissor(this.device, this.scissorX, this.scissorY, this.scissorWidth, this.scissorHeight);
        }
        for (int slot = 0; slot < MAX_VERTEX_SLOTS; slot++) {
            MetalBuffer buffer = this.vertexBuffers[slot];
            if (buffer != null && !buffer.isClosed()) {
                MetalNative.passSetVertexBuffer(this.device, slot, buffer.use().handle(), this.vertexOffsets[slot]);
            }
        }
        if (this.indexBuffer != null && !this.indexBuffer.isClosed()) {
            MetalNative.passSetIndexBuffer(this.device, this.indexBuffer.use().handle(), this.indexType == IndexType.INT ? 1 : 0);
        }
        if (this.pushLength >= 0 && this.pushLength <= 4096) {
            try (MemoryStack stack = MemoryStack.stackPush()) {
                ByteBuffer bytes = stack.malloc(Math.max(this.pushLength, 1));
                bytes.put(0, this.pushBytes, 0, this.pushLength);
                MetalNative.passSetBytes(this.device, MemoryUtil.memAddress(bytes), this.pushLength, MetalPipeline.PUSH_CONSTANT_INDEX);
            }
        }
        this.bindingsDirty = true;
    }

    @Override
    public void pushDebugGroup(final Supplier<String> label) {
        this.debugGroups++;
        if (this.encoder.device().debugLabels()) {
            String text = label.get();
            if (this.groupLabels != null) {
                this.groupLabels.add(text);
            }
            try (MemoryStack stack = MemoryStack.stackPush()) {
                MetalNative.pushDebugGroup(this.device, MemoryUtil.memAddress(stack.UTF8Safe(text)));
            }
        }
    }

    @Override
    public void popDebugGroup() {
        if (this.debugGroups == 0) {
            throw new IllegalStateException("Can't pop more debug groups than was pushed!");
        }
        this.debugGroups--;
        if (this.encoder.device().debugLabels()) {
            if (this.groupLabels != null && !this.groupLabels.isEmpty()) {
                this.groupLabels.removeLast();
            }
            MetalNative.popDebugGroup(this.device);
        }
    }

    @Override
    public void setPipeline(final BackendRenderPipeline pipeline) {
        if (!(pipeline instanceof MetalPipeline metalPipeline)) {
            throw new IllegalArgumentException("Pipeline must be a Pure Metal pipeline");
        }
        this.applyPipeline(metalPipeline, false);
    }

    /**
     * The one path that sets a pipeline, for the frontend's call and for the replay after a segment. {@code replay}: the pipeline
     * is the one that was set before the segment, so its uniform values (and the push-constant region the probe reads) are kept.
     */
    private void applyPipeline(final MetalPipeline metalPipeline, final boolean replay) {
        long state = 0L;
        // Shaders P0: in the opaque window of the world pass, terrain pipelines draw through their light packing variant once it is built
        // (until then, and always with Shaders off, the plain state: nothing is skipped or stalled). Off: one boolean read per pipeline change.
        if (io.github.imcinq.puremetal.visual.ShaderPasses.packWindowOpen() && this.colorTexture != null && metalPipeline.packable()
            && io.github.imcinq.puremetal.visual.ShaderPasses.packTarget(this.colorTexture)) {
            state = metalPipeline.packState(this.depthFormat, this.colorHdr);
            if (state != 0L) {
                io.github.imcinq.puremetal.visual.ShaderPasses.notePackedPipeline();
            }
        }
        // Shaders phase 8 (T): between the P1 water prep and the P1.5 water pass, terrain pipelines that may draw water draw through their water mark
        // variant once it is built (the mark binding first: without it the variant must not draw). Off: one static boolean read.
        if (state == 0L && io.github.imcinq.puremetal.visual.ShaderPasses.waterWindowOpen() && metalPipeline.waterCandidate()) {
            long water = metalPipeline.waterState(this.depthFormat, this.colorHdr);
            boolean use = water != 0L && io.github.imcinq.puremetal.visual.ShaderPasses.waterUse(metalPipeline.waterDiscards());
            if (use && MetalNative.passBindWater(this.device) == 1) {
                state = water;
            } else {
                // a variant that was due but could not bind counts as a miss too (the stage would draw vanilla water beside discarded stages)
                io.github.imcinq.puremetal.visual.ShaderPasses.noteWaterMiss(metalPipeline.waterDiscards(), water != 0L && !use);
            }
        }
        // Waving Leaves: while it is on (Low and up, wind block staged this frame), no-blend terrain pipelines draw through their wave variant once it is built
        // (built from the light packing functions in the packing window); until then, and always with it off, the state chosen above. Off: one volatile read.
        if (io.github.imcinq.puremetal.visual.WaveSprites.ready() && metalPipeline.waveCandidate()) {
            long wave = metalPipeline.waveState(this.depthFormat, this.colorHdr, state != 0L);
            if (wave != 0L && MetalNative.passBindWave(this.device) == 1) {
                state = wave;
            }
        }
        // Distant Horizons LOD shaders: while Shaders is on in the Overworld, DH terrain draws through its patched relight + water variant.
        if (state == 0L && io.github.imcinq.puremetal.visual.ShaderPasses.dhReady() && metalPipeline.dhCandidate()) {
            long dh = metalPipeline.dhState(this.depthFormat, this.colorHdr);
            if (dh != 0L && MetalNative.passBindDh(this.device) == 1) {
                state = dh;
            }
        }
        if (state == 0L) {
            state = metalPipeline.state(this.depthFormat, this.colorHdr);
        }
        if (state == 0L) {
            // Logged once by the pipeline; skip its draws rather than crash.
            this.pipeline = null;
            return;
        }
        this.pipeline = metalPipeline;
        if (!replay) {
            this.probeRegionKnown = false;
            this.uniforms.clear();
            for (int i = 0; i < metalPipeline.uniforms().size(); i++) {
                this.uniforms.add(null);
            }
        }
        this.bindingsDirty = true;
        MetalNative.passSetPipeline(
            this.device, state, metalPipeline.depthState(this.depthFormat != MetalConst.FORMAT_S8_UINT),
            metalPipeline.cull ? 1 : 0, metalPipeline.wireframe ? 1 : 0,
            metalPipeline.depthBiasConstant, metalPipeline.depthBiasSlope
        );
        if (metalPipeline.stencilRef >= 0) {
            MetalNative.passSetStencilRef(this.device, metalPipeline.stencilRef);
        }
    }

    @Override
    public void setUniform(final int index, final @Nullable Object value) {
        if (this.pipeline != null) {
            this.uniforms.set(index, value);
            this.bindingsDirty = true;
        }
    }

    @Override
    public void pushConstants(final ByteBuffer value) {
        if (this.pipeline != null) {
            if (io.github.imcinq.puremetal.perf.TerrainProbeScope.ENABLED) {
                this.probeRegionKnown = false;
            }
            if (io.github.imcinq.puremetal.perf.TerrainProbeScope.ENABLED && value.remaining() == 20) {
                var copy=value.duplicate().order(java.nio.ByteOrder.nativeOrder());int start=copy.position();
                this.probeRegionX=copy.getFloat(start);this.probeRegionY=copy.getFloat(start+4);this.probeRegionZ=copy.getFloat(start+8);
                this.probeRegionKnown=true;
            }
            MetalNative.passSetBytes(this.device, MemoryUtil.memAddress(value), value.remaining(), MetalPipeline.PUSH_CONSTANT_INDEX);
            if (this.segmentTargets != null) {
                int length = value.remaining();
                byte[] bytes = this.pushBytes;
                if (bytes == null || bytes.length < length) {
                    bytes = new byte[Math.max(length, 64)];
                    this.pushBytes = bytes;
                }
                value.get(value.position(), bytes, 0, length);
                this.pushLength = length;
            }
        }
    }

    @Override
    public void enableScissor(final int x, final int y, final int width, final int height) {
        // Metal requires the scissor to stay inside the attachment.
        int x0 = Math.clamp(x, 0, this.width);
        int y0 = Math.clamp(y, 0, this.height);
        int x1 = Math.clamp((long)x + width, x0, this.width);
        int y1 = Math.clamp((long)y + height, y0, this.height);
        MetalNative.passSetScissor(this.device, x0, y0, x1 - x0, y1 - y0);
        {
            this.scissorSet = true;
            this.scissorX = x0;
            this.scissorY = y0;
            this.scissorWidth = x1 - x0;
            this.scissorHeight = y1 - y0;
        }
    }

    @Override
    public void disableScissor() {
        this.enableScissor(this.renderArea.x(), this.renderArea.y(), this.renderArea.width(), this.renderArea.height());
    }

    @Override
    public void setViewport(final int x, final int y, final int width, final int height) {
        if (this.closed) {
            throw new IllegalStateException("Cannot setViewport on a closed render pass");
        }
        MetalNative.passSetViewport(this.device, x, y, width, height);
        if (width > 0 && height > 0) {
            // The native call ignores an empty viewport, so it is not part of the state to replay either.
            this.viewportSet = true;
            this.viewportX = x;
            this.viewportY = y;
            this.viewportWidth = width;
            this.viewportHeight = height;
        }
    }

    @Override
    public void setVertexBuffer(final int slot, final @Nullable GpuBufferSlice vertexBuffer) {
        if (vertexBuffer != null) {
            MetalBuffer buffer = ((MetalBuffer)vertexBuffer.buffer()).use();
            MetalNative.passSetVertexBuffer(this.device, slot, buffer.handle(), vertexBuffer.offset());
            if (slot >= 0 && slot < MAX_VERTEX_SLOTS) {
                this.vertexBuffers[slot] = buffer;
                this.vertexOffsets[slot] = vertexBuffer.offset();
            }
        }
    }

    @Override
    public void setIndexBuffer(final GpuBuffer indexBuffer, final IndexType indexType) {
        this.indexBuffer = ((MetalBuffer)indexBuffer).use();
        this.indexType = indexType;
        MetalNative.passSetIndexBuffer(this.device, this.indexBuffer.handle(), indexType == IndexType.INT ? 1 : 0);
    }

    /** Flushes pending uniform bindings. Returns false if this draw must be skipped. */
    private boolean prepareDraw() {
        MetalPipeline p = this.pipeline;
        if (p == null) {
            Debug.skippedDraws++;
            return false;
        }
        Debug.draws++;
        Debug.metalDraws++;
        if (!this.bindingsDirty) {
            return true;
        }
        MetalPipeline.Bindings b = p.bindings();
        int count = 0;
        for (int i = 0; i < b.count(); i++) {
            UniformType type = b.types()[i];
            if (type == UniformType.INPUT_ATTACHMENT) {
                MetalTextureView input = this.inputAttachment(p.uniforms().get(i).inputAttachmentIndex());
                if (input == null) {
                    throw new IllegalStateException("Missing input attachment " + p.uniforms().get(i).name() + " for pipeline " + p.name());
                }
                count = this.put(count, 1, b.textureIndex(i), input.handle(), 0L);
                continue;
            }
            Object value = this.uniforms.get(i);
            if (value == null) {
                throw new IllegalStateException("Missing uniform " + p.uniforms().get(i).name() + " for pipeline " + p.name());
            }
            switch (type) {
                case UNIFORM_BUFFER -> {
                    GpuBufferSlice slice = (GpuBufferSlice)value;
                    MetalBuffer buffer = (MetalBuffer)slice.buffer();
                    long bytes = (slice.length() + 15L) & ~15L;
                    if (buffer.shadow() != 0L && bytes <= 4096L && slice.offset() + bytes <= buffer.shadowBytes()) {
                        // Small uniform: setBytes copies the CPU shadow now, so the MTLBuffer is not referenced by this draw.
                        MetalNative.passSetBytes(this.device, buffer.shadow() + slice.offset(), (int)bytes, b.bufferIndex(i));
                        io.github.imcinq.puremetal.bench.Bench.bytesBinds++;
                    } else {
                        count = this.put(count, 0, b.bufferIndex(i), buffer.use().handle(), slice.offset());
                    }
                }
                case COMBINED_IMAGE_SAMPLER -> {
                    TextureViewAndSampler ts = (TextureViewAndSampler)value;
                    count = this.put(count, 1, b.textureIndex(i), ((MetalTextureView)ts.view()).handle(), 0L);
                    count = this.put(count, 2, b.samplerIndex(i), ((MetalSampler)ts.sampler()).handle(), 0L);
                }
                case TEXEL_BUFFER -> {
                    GpuBufferSlice slice = (GpuBufferSlice)value;
                    if (b.directTexel(i)) {
                        MetalBuffer buffer = ((MetalBuffer)slice.buffer()).use();
                        count = this.put(count, 0, b.bufferIndex(i), buffer.handle(), slice.offset());
                        continue;
                    }
                    var format = p.uniforms().get(i).gpuFormat();
                    MetalBuffer buffer = ((MetalBuffer)slice.buffer()).use();
                    TexelViewKey key = new TexelViewKey(buffer, slice.offset(), slice.length(), MetalConst.format(format));
                    Map<TexelViewKey, Long> views = this.texelViews;
                    if (views == null) {
                        views = new HashMap<>();
                        this.texelViews = views;
                    }
                    Long cached = views.get(key);
                    long view;
                    if (cached != null) {
                        view = cached;
                    } else {
                        view = MetalNative.bufferTexture(buffer.handle(), key.offset(), key.length(), key.format(), format.blockSize());
                        if (view == 0L) {
                            throw new IllegalStateException("Could not create a texel buffer view (" + format + ") for pipeline " + p.name());
                        }
                        views.put(key, view);
                    }
                    count = this.put(count, 1, b.textureIndex(i), view, 0L);
                }
            }
        }
        MetalNative.passBind(this.device, count, this.kinds, this.indices, this.objects, this.offsets);
        this.bindingsDirty = false;
        return true;
    }

    private int put(final int at, final int kind, final int index, final long object, final long offset) {
        MemoryUtil.memPutInt(this.kinds + at * 4L, kind);
        MemoryUtil.memPutInt(this.indices + at * 4L, index);
        MemoryUtil.memPutLong(this.objects + at * 8L, object);
        MemoryUtil.memPutLong(this.offsets + at * 8L, offset);
        return at + 1;
    }

    private int primitive() {
        return this.pipeline.primitive;
    }

    @Override
    public void drawIndexed(final int indexCount, final int instanceCount, final int firstIndex, final int vertexOffset, final int firstInstance) {
        this.probeTerrain(1);
        if (!this.prepareDraw()) {
            return;
        }
        if (this.pipeline.triangleFan) {
            this.drawIndexedFan(indexCount, instanceCount, firstIndex, vertexOffset, firstInstance);
            return;
        }
        MetalNative.passDrawIndexed(this.device, this.primitive(), indexCount, instanceCount, firstIndex, vertexOffset, firstInstance);
    }

    @Override
    public void multiDrawIndexed(final IntBuffer drawParameters, final int instanceCount, final int firstInstance, final int drawCount) {
        this.probeTerrain(drawCount);
        if (this.prepareDraw() && drawCount > 0) {
            Debug.metalDraws += -1 + MetalNative.passMultiDrawIndexed(this.device, this.primitive(), MemoryUtil.memAddress(drawParameters), drawCount, instanceCount, firstInstance);
        }
    }

    @Override
    public void multiDrawIndexed(final PointerBuffer firstIndexOffsets, final IntBuffer indexCounts, final IntBuffer vertexOffsets, final int drawCount) {
        this.probeTerrain(drawCount);
        // Sodium's terrain path on non-Vulkan backends (glMultiDrawElementsBaseVertex style).
        long prepareStart = Bench.SECONDS > 0 ? System.nanoTime() : 0;
        if (this.prepareDraw() && drawCount > 0) {
            long encodeStart = Bench.SECONDS > 0 ? System.nanoTime() : 0;
            int issued = MetalNative.passMultiDrawIndexedSeparate(
                this.device, this.primitive(), MemoryUtil.memAddress(firstIndexOffsets), MemoryUtil.memAddress(indexCounts),
                MemoryUtil.memAddress(vertexOffsets), drawCount
            );
            if (Bench.SECONDS > 0) {
                Bench.terrainPrepareNs += encodeStart - prepareStart;
                Bench.terrainEncodeNs += System.nanoTime() - encodeStart;
                Bench.terrainBatches++;
                Bench.terrainDraws += issued;
            }
            Debug.metalDraws += -1 + issued;
        }
    }

    @Override
    public void drawIndexedIndirect(final GpuBufferSlice commands, final int drawCount) {
        this.probeTerrain(drawCount);
        if (this.prepareDraw() && drawCount > 0) {
            MetalNative.passDrawIndexedIndirect(this.device, this.primitive(), ((MetalBuffer)commands.buffer()).use().handle(), commands.offset(), drawCount);
        }
    }

    /** Copies only CPU-known uniform bytes; never waits for or reads back GPU buffers. */
    private long probeUniform(String name,int bytes) {
        for(int i=0;i<this.pipeline.uniforms().size();i++) {
            if(!this.pipeline.uniforms().get(i).name().equals(name) || !(this.uniforms.get(i) instanceof GpuBufferSlice slice)
                || !(slice.buffer() instanceof MetalBuffer buffer) || buffer.isClosed() || slice.offset()<0 || slice.length()<bytes
                || slice.offset()>buffer.size()-bytes) continue;
            if(buffer.shadow()!=0 && slice.offset()<=buffer.shadowBytes()-bytes) return buffer.shadow()+slice.offset();
            if(!buffer.gpuWritten) return buffer.contents()+slice.offset();
        }
        return 0;
    }
    private static float[] probeMatrix(long address) {
        float[] matrix=new float[16];for(int i=0;i<16;i++) matrix[i]=MemoryUtil.memGetFloat(address+i*4L);return matrix;
    }
    private void probeTerrain(int count) {
        if(!io.github.imcinq.puremetal.perf.TerrainProbeScope.ENABLED || count<=0) return;
        var scope=io.github.imcinq.puremetal.perf.TerrainProbeScope.current();if(scope==null) return;
        var ranges=scope.consume(count);
        if(!probeStateLogged && !ranges.isEmpty() && this.pipeline!=null) {
            probeStateLogged=true;
            LOGGER.info("Pure Metal: terrain probe first draw pipeline={} transform={} sodium={} push={} area={}x{} target={}x{} uniforms={}",
                this.pipeline.name(),this.pipeline.terrainProbeTransform,scope.sodium,this.probeRegionKnown,
                this.renderArea.width(),this.renderArea.height(),this.width,this.height,this.pipeline.uniforms());
        }
        if(ranges.isEmpty() || this.pipeline==null || this.pipeline.terrainProbeTransform!=(scope.sodium?2:1)
            || this.renderArea.x()!=0 || this.renderArea.y()!=0 || this.renderArea.width()!=this.width || this.renderArea.height()!=this.height) return;
        long projection,model,globals=0;
        if(scope.sodium) {
            if(!this.probeRegionKnown) return;
            // std140: two matrices, fog colour, then a vec3 fractional camera origin.
            projection=this.probeUniform("u_Globals",156);if(projection==0) return;model=projection+64;
            globals=projection+144;
        } else {
            projection=this.probeUniform("Projection",64);model=this.probeUniform("TerrainUniform",64);globals=this.probeUniform("Globals",32);
            if(projection==0 || model==0 || globals==0) return;
        }
        float[] view=probeMatrix(model),clip=probeMatrix(projection);
        try(MemoryStack stack=MemoryStack.stackPush()) {
            // Native code copies these bytes before returning. Cap stack scratch independently of metadata size.
            ByteBuffer queries=stack.malloc(Math.min(1024,ranges.size())*24).order(java.nio.ByteOrder.nativeOrder());int written=0;
            for(var range:ranges) {
                float x,y,z,magnitude;
                if(scope.sodium) {
                    x=io.github.imcinq.puremetal.perf.BoundsProjection.sodiumTranslation(
                        range.x(), scope.regionX, this.probeRegionX, MemoryUtil.memGetFloat(globals+0));
                    y=io.github.imcinq.puremetal.perf.BoundsProjection.sodiumTranslation(
                        range.y(), scope.regionY, this.probeRegionY, MemoryUtil.memGetFloat(globals+4));
                    z=io.github.imcinq.puremetal.perf.BoundsProjection.sodiumTranslation(
                        range.z(), scope.regionZ, this.probeRegionZ, MemoryUtil.memGetFloat(globals+8));
                    magnitude=Math.max(Math.abs(this.probeRegionX)+Math.abs((float)(range.x()-scope.regionX)),
                        Math.max(Math.abs(this.probeRegionY)+Math.abs((float)(range.y()-scope.regionY)),Math.abs(this.probeRegionZ)+Math.abs((float)(range.z()-scope.regionZ))));
                } else {
                    x=(float)(range.x()-MemoryUtil.memGetInt(globals))+MemoryUtil.memGetFloat(globals+16);
                    y=(float)(range.y()-MemoryUtil.memGetInt(globals+4))+MemoryUtil.memGetFloat(globals+20);
                    z=(float)(range.z()-MemoryUtil.memGetInt(globals+8))+MemoryUtil.memGetFloat(globals+24);
                    magnitude=Math.max(Math.abs((float)(range.x()-MemoryUtil.memGetInt(globals)))+Math.abs(MemoryUtil.memGetFloat(globals+16)),
                        Math.max(Math.abs((float)(range.y()-MemoryUtil.memGetInt(globals+4)))+Math.abs(MemoryUtil.memGetFloat(globals+20)),
                            Math.abs((float)(range.z()-MemoryUtil.memGetInt(globals+8)))+Math.abs(MemoryUtil.memGetFloat(globals+24))));
                }
                var b=range.bounds();
                float extent=Math.max(Math.max(Math.abs(b.minX()),Math.abs(b.maxX())),
                    Math.max(Math.max(Math.abs(b.minY()),Math.abs(b.maxY())),Math.max(Math.abs(b.minZ()),Math.abs(b.maxZ()))));
                // The shader and CPU associate additions differently; preserve an error bound on operands before cancellation.
                float roundoff=8*Math.ulp(magnitude+extent+1.0f);
                var q=io.github.imcinq.puremetal.perf.BoundsProjection.project(b,view,clip,x,y,z,this.width,this.height,roundoff,this.pipeline.terrainProbeReverse);
                if(q==null) continue;
                queries.putInt(q.x0()).putInt(q.y0()).putInt(q.x1()).putInt(q.y1()).putFloat(q.nearest()).putInt(0);
                if(++written==1024) break;
            }
            if(written>0) MetalNative.passProbeQueries(this.device,MemoryUtil.memAddress(queries.flip()),written,this.pipeline.terrainProbeReverse?1:0);
        }
    }

    @Override
    public void draw(final int vertexCount, final int instanceCount, final int firstVertex, final int firstInstance) {
        if (!this.prepareDraw()) {
            return;
        }
        if (this.pipeline.triangleFan) {
            this.drawFan(vertexCount, instanceCount, firstVertex, firstInstance);
            return;
        }
        MetalNative.passDraw(this.device, this.primitive(), vertexCount, instanceCount, firstVertex, firstInstance);
    }

    @Override
    public void multiDraw(final IntBuffer drawParameters, final int instanceCount, final int firstInstance, final int drawCount) {
        if (this.prepareDraw() && drawCount > 0) {
            Debug.metalDraws += -1 + MetalNative.passMultiDraw(this.device, this.primitive(), MemoryUtil.memAddress(drawParameters), drawCount, instanceCount, firstInstance);
        }
    }

    @Override
    public void multiDraw(final IntBuffer firstVertices, final IntBuffer vertexCounts, final int drawCount) {
        if (this.prepareDraw() && drawCount > 0) {
            Debug.metalDraws += -1 + MetalNative.passMultiDrawSeparate(this.device, this.primitive(), MemoryUtil.memAddress(firstVertices), MemoryUtil.memAddress(vertexCounts), drawCount);
        }
    }

    @Override
    public void drawIndirect(final GpuBufferSlice commands, final int drawCount) {
        if (this.prepareDraw() && drawCount > 0) {
            MetalNative.passDrawIndirect(this.device, this.primitive(), ((MetalBuffer)commands.buffer()).use().handle(), commands.offset(), drawCount);
        }
    }

    // Metal has no triangle fans: expand to a triangle list (vanilla's sky disc uses a fan).

    private void drawFan(final int vertexCount, final int instanceCount, final int firstVertex, final int firstInstance) {
        int triangles = vertexCount - 2;
        if (triangles <= 0) {
            return;
        }
        GpuBufferSlice.MappedView out = this.encoder.transientMemoryImpl().allocateGpuMapped(triangles * 12L, 4L, GpuBuffer.USAGE_INDEX);
        IntBuffer idx = out.data().asIntBuffer();
        for (int t = 0; t < triangles; t++) {
            idx.put(0).put(t + 1).put(t + 2);
        }
        this.drawExpanded(out.slice(), triangles * 3, instanceCount, firstVertex, firstInstance);
    }

    private void drawIndexedFan(final int indexCount, final int instanceCount, final int firstIndex, final int vertexOffset, final int firstInstance) {
        int triangles = indexCount - 2;
        if (triangles <= 0 || this.indexBuffer == null) {
            return;
        }
        if (this.indexBuffer.gpuWritten && !warnedIndexedFan) {
            warnedIndexedFan = true;
            LOGGER.warn("Pure Metal: a triangle fan reads an index buffer written by the GPU; it may draw incorrectly");
        }
        long src = this.indexBuffer.contents();
        boolean wide = this.indexType == IndexType.INT;
        GpuBufferSlice.MappedView out = this.encoder.transientMemoryImpl().allocateGpuMapped(triangles * 12L, 4L, GpuBuffer.USAGE_INDEX);
        IntBuffer idx = out.data().asIntBuffer();
        int first = this.readIndex(src, wide, firstIndex);
        for (int t = 0; t < triangles; t++) {
            idx.put(first).put(this.readIndex(src, wide, firstIndex + t + 1)).put(this.readIndex(src, wide, firstIndex + t + 2));
        }
        this.drawExpanded(out.slice(), triangles * 3, instanceCount, vertexOffset, firstInstance);
    }

    private int readIndex(final long base, final boolean wide, final int i) {
        return wide ? MemoryUtil.memGetInt(base + 4L * i) : Short.toUnsignedInt(MemoryUtil.memGetShort(base + 2L * i));
    }

    private void drawExpanded(final GpuBufferSlice indices, final int count, final int instances, final int baseVertex, final int firstInstance) {
        MetalBuffer buffer = ((MetalBuffer)indices.buffer()).use();
        MetalNative.passSetIndexBuffer(this.device, buffer.handle(), 1);
        MetalNative.passDrawIndexed(this.device, MetalConst.PRIM_TRIANGLES, count, instances, (int)(indices.offset() / 4L), baseVertex, firstInstance);
        if (this.indexBuffer != null) {
            MetalNative.passSetIndexBuffer(this.device, this.indexBuffer.handle(), this.indexType == IndexType.INT ? 1 : 0);
        }
    }

    @Override
    public void writeTimestamp(final GpuQueryPool pool, final int index) {
        if (this.closed) {
            throw new IllegalStateException("Cannot writeTimestamp on a closed render pass");
        }
        if (pool instanceof MetalQueryPool metalPool) {
            if (metalPool.device() != this.encoder.device()) {
                throw new IllegalArgumentException("Query pool does not belong to this Metal device");
            }
            metalPool.writeTimestamp(index, true);
        }
    }
}
