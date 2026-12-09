package io.github.imcinq.puremetal.backend;

import com.mojang.logging.LogUtils;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import com.mojang.renderpearl.api.buffers.TransientMemory;
import com.mojang.renderpearl.api.commands.GpuFence;
import com.mojang.renderpearl.api.commands.GpuQueryPool;
import com.mojang.renderpearl.api.commands.RenderPass;
import com.mojang.renderpearl.api.commands.RenderPassDescriptor;
import com.mojang.renderpearl.api.device.GpuDeviceLossException;
import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.backend.api.CommandEncoderBackend;
import com.mojang.renderpearl.backend.api.RenderPassBackend;
import java.nio.ByteBuffer;
import java.nio.FloatBuffer;
import java.nio.IntBuffer;
import java.nio.LongBuffer;
import java.util.ArrayDeque;
import java.util.List;
import java.util.Optional;
import java.util.OptionalDouble;
import org.joml.Vector4fc;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.slf4j.Logger;

/**
 * Records into one Metal command buffer per submit, in call order. Copies use blit encoders between render passes,
 * which gives the same ordering the Vulkan backend gets from its barriers. Up to {@link #SUBMITS_IN_FLIGHT} submits are in flight.
 */
final class MetalCommandEncoder implements CommandEncoderBackend {
    private static final Logger LOGGER = LogUtils.getLogger();
    private static boolean warnedHdrCopy;
    /**
     * Like vanilla Vulkan. Each extra submit adds a full GPU frame of input latency when GPU-bound (3 measured
     * ~70 ms present-to-screen at 45 FPS); presenting no longer stalls the queue, so 2 keeps the GPU fed.
     */
    static final long SUBMITS_IN_FLIGHT = Math.clamp(Long.getLong("puremetal.submitsInFlight", 2L), 1L, 4L);
    private static final long SUBMIT_TIMEOUT_NS = 5_000_000_000L;

    private record Deferred(long submitIndex, Runnable action) {
    }

    private final MetalDevice device;
    private final MetalTransientMemory transientMemory;
    private final ArrayDeque<Deferred> deferred = new ArrayDeque<>();
    private long currentSubmitIndex = 1L;
    private @Nullable MetalRenderPass currentRenderPass;
    private boolean warnedUnalignedWrite;
    private boolean warnedRegionClearFallback;

    MetalCommandEncoder(final MetalDevice device) {
        this.device = device;
        // Pooled buffers closed while recording submit 1 must wait for it, so the tag starts at this encoder's index.
        MetalBuffer.recordingSubmit = this.currentSubmitIndex;
        this.transientMemory = new MetalTransientMemory(device, this);
    }

    long handle() {
        return this.device.handle();
    }

    MetalDevice device() {
        return this.device;
    }

    /** Runs {@code action} once the GPU has finished every command recorded so far. */
    void runWhenSubmitDone(final Runnable action) {
        this.deferred.add(new Deferred(this.currentSubmitIndex, action));
    }

    private void runCompleted() {
        this.runCompleted(MetalNative.completed(this.handle()));
    }

    private void runCompleted(final long completed) {
        Throwable failure = null;
        while (!this.deferred.isEmpty() && this.deferred.peekFirst().submitIndex() <= completed) {
            try {
                this.deferred.pollFirst().action().run();
            } catch (RuntimeException | Error error) {
                if (failure == null) failure = error;
                else if (failure != error) failure.addSuppressed(error);
            }
        }
        if (failure instanceof RuntimeException error) throw error;
        if (failure instanceof Error error) throw error;
    }

    private void checkNotInRenderPass(final String what) {
        if (this.currentRenderPass != null) {
            throw new IllegalStateException("Cannot " + what + " while inside a render pass");
        }
    }

    /** Thrown by destroy() when GPU work may still be running, so the device must stay alive. */
    static final class NotDrainedException extends IllegalStateException {
        NotDrainedException(final String message, final Throwable cause) {
            super(message, cause);
        }
    }

    void destroy() {
        long last = this.currentSubmitIndex;
        boolean drained;
        try {
            if (this.currentRenderPass != null) {
                this.currentRenderPass.end();
                MetalNative.passEnd(this.handle());
                this.currentRenderPass = null;
            }
            MetalNative.submit(this.handle(), last);
            this.transientMemory.endSubmit();
            drained = MetalNative.waitSubmit(this.handle(), last, SUBMIT_TIMEOUT_NS) != 0 || MetalNative.waitIdle(this.handle()) != 0;
        } catch (Throwable error) {
            // Drain was never confirmed, so GPU state may still be in use.
            throw new NotDrainedException("Pure Metal: GPU shutdown state unknown; scratch retained", error);
        }
        if (!drained) {
            // Retain unfinished resources rather than running readback callbacks or freeing GPU-owned scratch.
            throw new NotDrainedException("Pure Metal: GPU shutdown could not drain; scratch retained", null);
        }
        try {
            // A successful queue barrier proves completion even if native submit callbacks are still catching up.
            this.runCompleted(last);
        } finally {
            this.transientMemory.destroy();
        }
    }

    @Override
    public void submit() {
        this.checkNotInRenderPass("submit");
        this.transientMemory.endSubmit();
        MetalNative.submit(this.handle(), this.currentSubmitIndex);
        Debug.endSubmit(this.currentSubmitIndex, Debug.ENABLED ? MetalNative.deviceAllocatedSize(this.device.handle()) : 0L);
        this.currentSubmitIndex++;
        MetalBuffer.recordingSubmit = this.currentSubmitIndex;
        if (MetalNative.deviceFailed(this.handle()) != 0) {
            throw new GpuDeviceLossException("Metal command buffer failed: " + this.lastError());
        }
        if (io.github.imcinq.puremetal.perf.TerrainProbeScope.ENABLED) {
            try(MemoryStack stack=MemoryStack.stackPush()) {
                LongBuffer stats=stack.mallocLong(6);
                MetalNative.takeProbeStats(this.handle(),org.lwjgl.system.MemoryUtil.memAddress(stats));
            io.github.imcinq.puremetal.bench.TerrainProbeProfile.record(
                stats.get(0),stats.get(1),stats.get(2),stats.get(3),stats.get(4),stats.get(5));
            }
        }
        long waitFor = this.currentSubmitIndex - SUBMITS_IN_FLIGHT;
        long waitStart = System.nanoTime();
        FrameTrace.mark(FrameTrace.WAIT_ENTER, waitFor);
        if (waitFor > 0L && MetalNative.waitSubmit(this.handle(), waitFor, SUBMIT_TIMEOUT_NS) == 0) {
            throw new IllegalStateException("Pure Metal: the GPU did not finish submit " + waitFor + " within 5s");
        }
        FrameTrace.mark(FrameTrace.WAIT_EXIT, waitFor);
        if (io.github.imcinq.puremetal.bench.Bench.SECONDS > 0 || io.github.imcinq.puremetal.bench.SubmissionProfile.ENABLED) {
            long wait = System.nanoTime() - waitStart;
            long gpu = MetalNative.takeGpuNs(this.handle());
            long gpuFrames = MetalNative.takeGpuFrames(this.handle());
            long uploadGpu = MetalNative.takeUploadGpuNs(this.handle());
            io.github.imcinq.puremetal.scale.AutoScale.addGpuNs(gpu + uploadGpu);
            long uploads = MetalNative.takeUploadGpuCommands(this.handle());
            // The pass-timing bins are taken once and used by both consumers: the JFR event and the bench line.
            long p0 = MetalNative.takeProfileStat(this.handle(), 0), p1 = MetalNative.takeProfileStat(this.handle(), 1);
            long p2 = MetalNative.takeProfileStat(this.handle(), 2), p3 = MetalNative.takeProfileStat(this.handle(), 3);
            long p4 = MetalNative.takeProfileStat(this.handle(), 4), p5 = MetalNative.takeProfileStat(this.handle(), 5);
            if (io.github.imcinq.puremetal.bench.SubmissionProfile.ENABLED) {
                io.github.imcinq.puremetal.bench.SubmissionProfile.record(wait, gpu, uploadGpu, gpuFrames, uploads, p0, p1, p2, p3, p4, p5);
            }
            if (io.github.imcinq.puremetal.bench.Bench.SECONDS > 0) {
                io.github.imcinq.puremetal.bench.Bench.submitWaitNs += wait;
                io.github.imcinq.puremetal.bench.Bench.gpuNs += gpu;
                io.github.imcinq.puremetal.bench.Bench.gpuFrames += gpuFrames;
                io.github.imcinq.puremetal.bench.Bench.uploadGpuNs += uploadGpu;
                io.github.imcinq.puremetal.bench.Bench.uploadGpuCommands += uploads;
                io.github.imcinq.puremetal.bench.Bench.profileSpanNs += p0;
                io.github.imcinq.puremetal.bench.Bench.profileFragTailNs += p1;
                io.github.imcinq.puremetal.bench.Bench.profileBlitNs += p2;
                io.github.imcinq.puremetal.bench.Bench.profileSpanSamples += p3;
                io.github.imcinq.puremetal.bench.Bench.profileFragTailSamples += p4;
                io.github.imcinq.puremetal.bench.Bench.profileBlitSamples += p5;
                for (int i = 0; i < io.github.imcinq.puremetal.bench.Bench.stats.length; i++) {
                    io.github.imcinq.puremetal.bench.Bench.stats[i] += MetalNative.takeStat(this.handle(), i);
                }
                io.github.imcinq.puremetal.bench.Bench.frameFences += MetalNative.takeStat(this.handle(), 28);
                for (int i = 0; i < io.github.imcinq.puremetal.bench.Bench.encoders.length; i++) {
                    io.github.imcinq.puremetal.bench.Bench.encoders[i] += MetalNative.takeStat(this.handle(), 29 + i);
                }
                io.github.imcinq.puremetal.bench.Bench.surfaceBlockedNs += MetalNative.takeStat(this.handle(), 35);
                io.github.imcinq.puremetal.bench.Bench.surfaceBlockedWaits += MetalNative.takeStat(this.handle(), 36);
                io.github.imcinq.puremetal.bench.Bench.profileDroppedSamples += MetalNative.takeStat(this.handle(), 37);
                if (io.github.imcinq.puremetal.bench.PassTiming.ENABLED) {
                    io.github.imcinq.puremetal.bench.PassTiming.droppedPasses += MetalNative.takePassTimingDropped(this.handle(), 0);
                    io.github.imcinq.puremetal.bench.PassTiming.partialPasses += MetalNative.takePassTimingDropped(this.handle(), 1);
                    try (MemoryStack stack = MemoryStack.stackPush()) {
                        ByteBuffer timing = stack.calloc(16384);
                        int length = MetalNative.takePassTiming(this.handle(), MemoryUtil.memAddress(timing), timing.capacity());
                        if (length > 0) {
                            byte[] bytes = new byte[length];
                            timing.get(0, bytes);
                            io.github.imcinq.puremetal.bench.PassTiming.add(new String(bytes, java.nio.charset.StandardCharsets.UTF_8));
                        }
                    }
                }
                try (MemoryStack stack = MemoryStack.stackPush()) {
                    ByteBuffer trace = stack.calloc(32768);
                    int length = MetalNative.takePassTrace(this.handle(), MemoryUtil.memAddress(trace), trace.capacity());
                    if (length > 0) {
                        byte[] bytes = new byte[length];
                        trace.get(0, bytes);
                        io.github.imcinq.puremetal.bench.Bench.addPassTrace(new String(bytes, java.nio.charset.StandardCharsets.UTF_8));
                    }
                }
            }
        } else if (io.github.imcinq.puremetal.scale.AutoScale.sampling()) {
            // Early uploads commit on their own and count separately; they share the GPU with the frame, so they count toward its budget.
            io.github.imcinq.puremetal.scale.AutoScale.addGpuNs(MetalNative.takeGpuNs(this.handle()) + MetalNative.takeUploadGpuNs(this.handle()));
        }
        if (io.github.imcinq.puremetal.bench.PassTiming.liveDue()) {
            // Gameplay (no benchmark): once per second drain the native per-pass keys and log the Shaders sun passes.
            try (MemoryStack stack = MemoryStack.stackPush()) {
                ByteBuffer timing = stack.calloc(16384);
                int length = MetalNative.takePassTiming(this.handle(), MemoryUtil.memAddress(timing), timing.capacity());
                if (length > 0) {
                    byte[] bytes = new byte[length];
                    timing.get(0, bytes);
                    io.github.imcinq.puremetal.bench.PassTiming.logLive(org.slf4j.LoggerFactory.getLogger("Pure Metal"), new String(bytes, java.nio.charset.StandardCharsets.UTF_8));
                }
            }
        }
        this.runCompleted();
        this.device.sweepBufferPool();
    }

    private String lastError() {
        try (MemoryStack stack = MemoryStack.stackPush()) {
            ByteBuffer out = stack.calloc(512);
            MetalNative.deviceLastError(this.handle(), MemoryUtil.memAddress(out), out.capacity());
            return MemoryUtil.memUTF8(MemoryUtil.memAddress(out));
        }
    }

    @Override
    public TransientMemory transientMemory() {
        return this.transientMemory;
    }

    @Override
    public RenderPassBackend createRenderPass(final RenderPassDescriptor descriptor) {
        this.checkNotInRenderPass("start a render pass");
        // 26.4: one descriptor holds every attachment of its layout; each subpass names the ones it draws to. A pass with more than
        // one subpass (vanilla OIT) cannot be split by the Shaders segments, which assume one color and one depth attachment.
        boolean[] started = new boolean[descriptor.attachments().size()];
        Subpass first = this.beginSubpass(descriptor, 0, started);
        MetalRenderPass.SegmentTargets segmentTargets = null;
        if (io.github.imcinq.puremetal.visual.ShaderPasses.enabled() && descriptor.layout().subpasses().size() == 1) {
            segmentTargets = MetalRenderPass.segmentTargets(
                first.colorCount(), first.colorCount() == 1 ? first.color0() : null, first.depth(), descriptor.renderArea(), first.width(), first.height(), first.label()
            );
        }
        this.currentRenderPass = new MetalRenderPass(this, descriptor, started, first, segmentTargets);
        Debug.passes++;
        return this.currentRenderPass;
    }

    /** What one opened subpass encoder draws to. */
    record Subpass(int colorCount, @Nullable MetalTextureView color0, @Nullable MetalTextureView depth, int width, int height, int depthFormat,
        boolean colorHdr, @Nullable String label) {}

    private static int attachmentIndex(final int raw, final int count) {
        int index = raw & 0xFF;
        return index == (com.mojang.renderpearl.api.pipeline.RenderPassLayout.ATTACHMENT_UNUSED & 0xFF) || raw < 0 && raw == com.mojang.renderpearl.api.pipeline.RenderPassLayout.ATTACHMENT_UNUSED
            || index >= count ? -1 : index;
    }

    /**
     * Opens the Metal render encoder for one subpass of the descriptor's layout. An attachment's first use in the pass applies its clear
     * value (or load / don't care); later subpasses load what the earlier ones stored, as Vulkan subpasses would see it.
     */
    Subpass beginSubpass(final RenderPassDescriptor descriptor, final int subpassIndex, final boolean[] started) {
        List<RenderPassDescriptor.Attachment> attachments = descriptor.attachments();
        com.mojang.renderpearl.api.pipeline.RenderPassLayout.Subpass subpass = descriptor.layout().subpass(subpassIndex);
        it.unimi.dsi.fastutil.bytes.ByteList colorList = subpass.colorAttachments();
        int width = 0;
        int height = 0;
        RenderPass.RenderArea area = descriptor.renderArea();
        try (MemoryStack stack = MemoryStack.stackPush()) {
            int n = colorList.size();
            LongBuffer textures = stack.callocLong(Math.max(n, 1));
            IntBuffer loads = stack.mallocInt(Math.max(n, 1));
            FloatBuffer clears = stack.callocFloat(Math.max(n, 1) * 4);
            MetalTextureView color0 = null;
            for (int i = 0; i < n; i++) {
                int index = attachmentIndex(colorList.getByte(i), attachments.size());
                RenderPassDescriptor.Attachment attachment = index < 0 ? null : attachments.get(index);
                if (attachment == null) {
                    loads.put(i, -1);
                    continue;
                }
                MetalTextureView view = (MetalTextureView)attachment.textureView();
                if (i == 0) {
                    color0 = view;
                }
                width = view.getWidth(0);
                height = view.getHeight(0);
                boolean firstUse = !started[index];
                started[index] = true;
                RenderPassDescriptor.Attachment.ClearValue clear = firstUse ? attachment.clearValue() : null;
                Vector4fc c = clear != null ? clear.color() : null;
                boolean fullOverwrite = c != null && area.x() == 0 && area.y() == 0 && area.width() == width && area.height() == height;
                view.metalTexture().beforeWrite(fullOverwrite);
                textures.put(i, view.handle());
                if (c != null) {
                    loads.put(i, 1);
                    clears.put(i * 4, c.x()).put(i * 4 + 1, c.y()).put(i * 4 + 2, c.z()).put(i * 4 + 3, c.w());
                } else if (firstUse && !attachment.load() && area.x() == 0 && area.y() == 0 && area.width() == width && area.height() == height) {
                    // 26.4 marks transient attachments (the OIT depth bounds target) as not loaded: their old contents are never read, so
                    // Metal may skip the load (2 = DontCare). The store is kept: a later subpass, which is its own Metal encoder, samples it.
                    loads.put(i, 2);
                } else {
                    loads.put(i, 0);
                }
            }
            long depthHandle = 0L;
            int depthLoad = 0;
            double clearDepth = 0.0;
            int depthFormat = -1;
            MetalTextureView depthView = null;
            int depthIndex = attachmentIndex(subpass.depthStencilAttachment(), attachments.size());
            RenderPassDescriptor.Attachment depth = depthIndex < 0 ? null : attachments.get(depthIndex);
            if (depth != null) {
                MetalTextureView view = (MetalTextureView)depth.textureView();
                depthView = view;
                depthHandle = view.handle();
                depthFormat = MetalConst.format(view.texture().getFormat());
                if (width == 0 && height == 0) {
                    width = view.getWidth(0);
                    height = view.getHeight(0);
                }
                boolean firstUse = !started[depthIndex];
                started[depthIndex] = true;
                RenderPassDescriptor.Attachment.ClearValue clear = firstUse ? depth.clearValue() : null;
                if (clear != null) {
                    depthLoad = 1;
                    clearDepth = clear.depth();
                }
            }
            String labelText = this.device.debugLabels() || io.github.imcinq.puremetal.bench.SubmissionProfile.ENABLED || io.github.imcinq.puremetal.bench.Bench.SECONDS > 0
                ? (subpassIndex == 0 ? descriptor.label().get() : descriptor.label().get() + " / " + subpass.name()) : null;
            long label = labelText != null ? MemoryUtil.memAddress(stack.UTF8Safe(labelText)) : 0L;
            int ok = MetalNative.passBegin(
                this.handle(), n, MemoryUtil.memAddress(textures), MemoryUtil.memAddress(loads), MemoryUtil.memAddress(clears),
                depthHandle, depthLoad, clearDepth, width, height, area.x(), area.y(), area.width(), area.height(), label
            );
            if (ok == 0) {
                throw new IllegalStateException("Metal could not start render pass " + descriptor.label().get() + " (subpass " + subpassIndex + ")");
            }
            // Only the Shaders HDR world target's texture (by identity, not format: Minecraft's own OIT targets are RGBA16F too) draws through RGBA16F variants of 8-bit pipelines.
            boolean colorHdr = color0 != null && io.github.imcinq.puremetal.visual.WorldHdr.isHdrTexture(color0.texture());
            return new Subpass(n, color0, depthView, width, height, depthFormat, colorHdr, labelText);
        }
    }

    @Override
    public void submitRenderPass() {
        if (this.currentRenderPass == null) {
            throw new IllegalStateException("Cannot submit a renderpass if one hasn't been started!");
        }
        this.currentRenderPass.end();
        MetalNative.passEnd(this.handle());
        this.currentRenderPass = null;
    }

    @Override
    public void clearColorTexture(final GpuTexture texture, final Vector4fc color) {
        this.checkNotInRenderPass("clear a texture");
        ((MetalTexture)texture).beforeWrite(true);
        MetalNative.clearTexture(this.handle(), ((MetalTexture)texture).handle(), color.x(), color.y(), color.z(), color.w(), -1.0);
    }

    @Override
    public void clearColorAndDepthTextures(final GpuTexture colorTexture, final Vector4fc clearColor, final GpuTexture depthTexture, final double clearDepth) {
        this.clearColorTexture(colorTexture, clearColor);
        this.clearDepthTexture(depthTexture, clearDepth);
    }

    public void clearColorAndDepthTextures(
        final GpuTexture colorTexture,
        final Vector4fc clearColor,
        final GpuTexture depthTexture,
        final double clearDepth,
        final int regionX,
        final int regionY,
        final int regionWidth,
        final int regionHeight,
        final int mipLevel
    ) {
        this.checkNotInRenderPass("clear a texture region");
        if (regionWidth <= 0 || regionHeight <= 0) {
            return;
        }
        // Check both formats before encoding either copy, so an unsupported depth format never wastes a color blit or wipes
        // unrelated pixels after partially mutating one attachment.
        if (canFillRegion(colorTexture.getFormat()) && canFillRegion(depthTexture.getFormat())) {
            this.fillRegion(colorTexture, clearColor, 0.0, regionX, regionY, regionWidth, regionHeight, mipLevel);
            this.fillRegion(depthTexture, clearColor, clearDepth, regionX, regionY, regionWidth, regionHeight, mipLevel);
            return;
        }
        // Whole-texture clear is the documented fallback (0.4.1 notes); warn once so it does not spam the log per call.
        if (!this.warnedRegionClearFallback) {
            this.warnedRegionClearFallback = true;
            LOGGER.warn("Pure Metal: region clear of {} / {} not supported for these formats, clearing whole textures",
                colorTexture.getFormat(), depthTexture.getFormat());
        }
        this.clearColorAndDepthTextures(colorTexture, clearColor, depthTexture, clearDepth);
    }

    private static boolean canFillRegion(final GpuFormat format) {
        return switch (format) {
            case RGBA8_UNORM, R8_UNORM, RG16_FLOAT, RGBA16_FLOAT, R32_FLOAT, RGBA32_FLOAT, D32_FLOAT, D16_UNORM -> true;
            default -> false;
        };
    }

    private void fillRegion(
        final GpuTexture texture, final Vector4fc color, final double depth, final int x, final int y, final int width, final int height, final int mip
    ) {
        GpuFormat format = texture.getFormat();
        int texel = format.blockSize();
        ByteBuffer pixel = MemoryUtil.memAlloc(16);
        try {
            switch (format) {
                case RGBA8_UNORM -> pixel.put(unorm8(color.x())).put(unorm8(color.y())).put(unorm8(color.z())).put(unorm8(color.w()));
                case R8_UNORM -> pixel.put(unorm8(color.x()));
                case RG16_FLOAT -> pixel.putShort(half(color.x())).putShort(half(color.y()));
                case RGBA16_FLOAT -> pixel.putShort(half(color.x())).putShort(half(color.y())).putShort(half(color.z())).putShort(half(color.w()));
                case R32_FLOAT -> pixel.putFloat(color.x());
                case RGBA32_FLOAT -> pixel.putFloat(color.x()).putFloat(color.y()).putFloat(color.z()).putFloat(color.w());
                case D32_FLOAT -> pixel.putFloat((float)depth);
                case D16_UNORM -> pixel.putShort((short)Math.round(Math.clamp(depth, 0.0, 1.0) * 65535.0));
                default -> throw new IllegalStateException("Unexpected region-clear format " + format);
            }
            long size = (long)texel * width * height;
            GpuBufferSlice.MappedView staging = this.transientMemory.allocateGpuMapped(size, Math.max(4, texel), GpuBuffer.USAGE_COPY_SRC);
            long base = MemoryUtil.memAddress(staging.data());
            for (long offset = 0; offset < size; offset += texel) {
                MemoryUtil.memCopy(MemoryUtil.memAddress(pixel, 0), base + offset, texel);
            }
            ((MetalTexture)texture).beforeWrite(false);
            MetalNative.copyBufferToTexture(
                this.handle(), ((MetalBuffer)staging.slice().buffer()).use().handle(), staging.slice().offset(), texel * width, height,
                ((MetalTexture)texture).handle(), mip, 0, x, y, width, height
            );
        } finally {
            MemoryUtil.memFree(pixel);
        }
    }

    private static byte unorm8(final float v) {
        return (byte)Math.round(Math.clamp(v, 0.0F, 1.0F) * 255.0F);
    }

    private static short half(final float v) {
        return Float.floatToFloat16(v);
    }

    @Override
    public void clearDepthTexture(final GpuTexture depthTexture, final double clearDepth) {
        this.checkNotInRenderPass("clear a texture");
        MetalNative.clearTexture(this.handle(), ((MetalTexture)depthTexture).handle(), 0.0F, 0.0F, 0.0F, 0.0F, clearDepth);
    }

    @Override
    public void writeToBuffer(final GpuBufferSlice destination, final ByteBuffer data) {
        this.checkNotInRenderPass("write to a buffer");
        MetalBuffer target = (MetalBuffer)destination.buffer();
        long dstOffset = destination.offset();
        int size = data.remaining();
        if (dstOffset < 0L || size < 0L || dstOffset > target.size() || size > target.size() - dstOffset) {
            throw new IllegalArgumentException("Cannot write " + size + " bytes at offset " + dstOffset + " of a " + target.size() + " byte buffer");
        }
        if (size == 0) {
            return;
        }
        // The CPU knows these bytes, so keep the shadow current; this does not drop it (the copy below is CPU-sourced).
        target.shadowWrite(dstOffset, MemoryUtil.memAddress(data), size);
        if ((dstOffset & 3L) == 0L && (size & 3) == 0) {
            if (target.unusedThisSubmit()) {
                // Nothing recorded this submit touches the target, so the copy can run ahead of the whole frame and
                // the open render pass stays open.
                GpuBufferSlice staging = this.transientMemory.uploadStaging(data, 4L, GpuBuffer.USAGE_COPY_SRC);
                MetalNative.copyBufferEarly(this.handle(), ((MetalBuffer)staging.buffer()).handle(), staging.offset(), target.handle(), dstOffset, size);
                target.gpuWritten = true;
                return;
            }
            if (io.github.imcinq.puremetal.bench.Bench.SECONDS > 0) {
                io.github.imcinq.puremetal.bench.Bench.countBlit(target.benchLabel, target.usage(), size);
            }
            GpuBufferSlice staging = this.transientMemory.uploadStaging(data, 4L, GpuBuffer.USAGE_COPY_SRC);
            MetalNative.copyBuffer(this.handle(), ((MetalBuffer)staging.buffer()).use().handle(), staging.offset(), target.handle(), dstOffset, size);
        } else if (target.shadow() == 0L && target.gpuWritten) {
            // An earlier GPU write may still be queued for this non-shadowed buffer, so reading neighbor bytes from
            // contents() would overwrite them with stale data. Copy only the exact bytes in GPU order instead.
            if (!this.warnedUnalignedWrite) {
                this.warnedUnalignedWrite = true;
                LOGGER.info("Pure Metal: copying an unaligned buffer write on the GPU ({} bytes at offset {})", size, dstOffset);
            }
            if (io.github.imcinq.puremetal.bench.Bench.SECONDS > 0) {
                io.github.imcinq.puremetal.bench.Bench.countBlit(target.benchLabel, target.usage(), size);
            }
            GpuBufferSlice staging = this.transientMemory.uploadStaging(data, 4L, GpuBuffer.USAGE_COPY_SRC);
            MetalNative.copyBuffer(this.handle(), ((MetalBuffer)staging.buffer()).use().handle(), staging.offset(), target.handle(), dstOffset, size);
        } else {
            // Metal blits need 4-byte aligned offsets and sizes on macOS. Widen the copy and keep the bytes around
            // the write from the buffer's current CPU-known contents (shadow, or contents() when the GPU has never written it).
            if (!this.warnedUnalignedWrite) {
                this.warnedUnalignedWrite = true;
                LOGGER.info("Pure Metal: widening an unaligned buffer write ({} bytes at offset {})", size, dstOffset);
            }
            if (io.github.imcinq.puremetal.bench.Bench.SECONDS > 0) {
                io.github.imcinq.puremetal.bench.Bench.countBlit(target.benchLabel, target.usage(), size);
            }
            long start = dstOffset & ~3L;
            // The allocation is padded to 16 bytes (see MetalBuffer), so the widened end can always be 4-aligned.
            long end = (dstOffset + size + 3L) & ~3L;
            int widened = (int)(end - start);
            GpuBufferSlice.MappedView staging = this.transientMemory.allocateGpuMapped(widened, 4L, GpuBuffer.USAGE_COPY_SRC);
            long base = MemoryUtil.memAddress(staging.data());
            // Read the bytes around the write from the shadow when it is current: the MTLBuffer may lag pending copies.
            MemoryUtil.memCopy((target.shadow() != 0L ? target.shadow() : target.contents()) + start, base, widened);
            MemoryUtil.memCopy(MemoryUtil.memAddress(data), base + (dstOffset - start), size);
            MetalNative.copyBuffer(this.handle(), ((MetalBuffer)staging.slice().buffer()).use().handle(), staging.slice().offset(), target.handle(), start, widened);
        }
        target.use().gpuWritten = true;
    }

    @Override
    public void copyToBuffer(final GpuBufferSlice source, final GpuBufferSlice target) {
        this.checkNotInRenderPass("copy a buffer");
        if (source.length() == 0L) {
            return;
        }
        if (io.github.imcinq.puremetal.bench.Bench.SECONDS > 0) {
            MetalBuffer t = (MetalBuffer)target.buffer();
            io.github.imcinq.puremetal.bench.Bench.countBlit("copy " + ((MetalBuffer)source.buffer()).benchLabel + " -> " + t.benchLabel, t.usage(), source.length());
        }
        MetalBuffer src = (MetalBuffer)source.buffer();
        MetalBuffer dst = (MetalBuffer)target.buffer();
        boolean aligned = (source.offset() & 3L) == 0L && (target.offset() & 3L) == 0L && (source.length() & 3L) == 0L;
        if (aligned && src.unusedThisSubmit() && dst.unusedThisSubmit()) {
            // Nothing recorded this submit touches either buffer, so the copy can run ahead of the whole frame (like
            // writeToBuffer's early path) and the open render pass stays open.
            MetalNative.copyBufferEarly(this.handle(), src.handle(), source.offset(), dst.handle(), target.offset(), source.length());
            dst.markGpuWritten();
            return;
        }
        MetalNative.copyBuffer(
            this.handle(), src.use().handle(), source.offset(), dst.use().handle(), target.offset(), source.length()
        );
        dst.markGpuWritten();
    }

    @Override
    public void writeToTexture(
        final GpuTexture destination, final ByteBuffer source, final int mipLevel, final int depthOrLayer, final int destX, final int destY,
        final int width, final int height
    ) {
        this.checkNotInRenderPass("write to a texture");
        int texel = destination.getFormat().blockSize();
        GpuBufferSlice staging = this.transientMemory.uploadStaging(source, Math.max(4, texel), GpuBuffer.USAGE_COPY_SRC);
        ((MetalTexture)destination).beforeWrite(false);
        MetalNative.copyBufferToTexture(
            this.handle(), ((MetalBuffer)staging.buffer()).use().handle(), staging.offset(), width * texel, height,
            ((MetalTexture)destination).handle(), mipLevel, depthOrLayer, destX, destY, width, height
        );
    }

    @Override
    public void copyBufferToTexture(
        final GpuBufferSlice source,
        final int sourceX,
        final int sourceY,
        final int sourceWidth,
        final int sourceHeight,
        final GpuTexture destination,
        final int destinationX,
        final int destinationY,
        final int copyWidth,
        final int copyHeight,
        final int mipLevel,
        final int arrayLayer
    ) {
        this.checkNotInRenderPass("copy to a texture");
        int texel = destination.getFormat().blockSize();
        long skip = ((long)sourceX + (long)sourceY * sourceWidth) * texel;
        ((MetalTexture)destination).beforeWrite(false);
        MetalNative.copyBufferToTexture(
            this.handle(), ((MetalBuffer)source.buffer()).use().handle(), source.offset() + skip, sourceWidth * texel, copyHeight,
            ((MetalTexture)destination).handle(), mipLevel, arrayLayer, destinationX, destinationY, copyWidth, copyHeight
        );
    }

    void copyTextureToBuffer(final GpuTexture source, final GpuBuffer destination, final long offset, final Runnable callback, final int mipLevel) {
        this.copyTextureToBuffer(source, destination, offset, callback, mipLevel, 0, 0, source.getWidth(mipLevel), source.getHeight(mipLevel));
    }

    @Override
    public void copyTextureToBuffer(
        final GpuTexture source, final GpuBuffer destination, final long offset, final int mipLevel, final int x, final int y, final int width, final int height
    ) {
        this.copyTextureToBuffer(source, destination, offset, null, mipLevel, x, y, width, height);
    }

    void copyTextureToBuffer(
        final GpuTexture source, final GpuBuffer destination, final long offset, final @Nullable Runnable callback, final int mipLevel,
        final int x, final int y, final int width, final int height
    ) {
        this.checkNotInRenderPass("copy from a texture");
        MetalBuffer target = ((MetalBuffer)destination).use();
        MetalNative.copyTextureToBuffer(
            this.handle(), ((MetalTexture)source).handle(), mipLevel, 0, x, y, width, height, target.handle(), offset, width * source.getFormat().blockSize()
        );
        target.markGpuWritten();
        if (callback != null) {
            this.runWhenSubmitDone(callback);
        }
    }

    @Override
    public void copyTextureToTexture(
        final GpuTexture source, final GpuTexture destination, final int mipLevel, final int destX, final int destY,
        final int sourceX, final int sourceY, final int width, final int height
    ) {
        this.checkNotInRenderPass("copy a texture");
        // A blit needs equal formats. Only the Shaders HDR world target (RGBA16F while the world renders) can meet a different one
        // here, from a mod that copies the world color: skipped (logged once) instead of recording an invalid blit.
        GpuFormat sourceFormat = source.getFormat();
        GpuFormat destinationFormat = destination.getFormat();
        if (sourceFormat != destinationFormat && (sourceFormat == GpuFormat.RGBA16_FLOAT || destinationFormat == GpuFormat.RGBA16_FLOAT)) {
            if (!warnedHdrCopy) {
                warnedHdrCopy = true;
                LOGGER.warn("Pure Metal: a texture copy between {} and {} was skipped (the Shaders HDR world target is RGBA16F while the world renders); logged once", sourceFormat, destinationFormat);
            }
            return;
        }
        ((MetalTexture)destination).beforeWrite(false);
        MetalNative.copyTextureToTexture(
            this.handle(), ((MetalTexture)source).handle(), ((MetalTexture)destination).handle(), mipLevel, sourceX, sourceY, destX, destY, width, height
        );
    }

    @Override
    public GpuFence createFence() {
        final long submitIndex = this.currentSubmitIndex;
        return new GpuFence() {
            private boolean completed;

            @Override
            public boolean awaitCompletion(final long timeoutNs) {
                if (this.completed) {
                    return true;
                }
                if (submitIndex >= MetalCommandEncoder.this.currentSubmitIndex) {
                    if (timeoutNs == 0L) {
                        return false;
                    }
                    throw new IllegalStateException("Cannot wait on a fence for the current submit");
                }
                this.completed = MetalNative.waitSubmit(MetalCommandEncoder.this.handle(), submitIndex, timeoutNs) != 0;
                return this.completed;
            }

            @Override
            public void close() {
                this.completed = true;
            }
        };
    }

    /** NeoForge RenderPearl extension: clears the stencil aspect of a depth-stencil texture. */
    public void clearStencilTexture(final GpuTexture texture, final byte stencilValue) {
        this.checkNotInRenderPass("clear a stencil texture");
        ((MetalTexture)texture).beforeWrite(false);
        MetalNative.clearStencil(this.handle(), ((MetalTexture)texture).handle(), stencilValue & 0xFF);
    }

    @Override
    public void writeTimestamp(final GpuQueryPool pool, final int index) {
        this.checkNotInRenderPass("writeTimestamp");
        if (pool instanceof MetalQueryPool metalPool) {
            if (metalPool.device() != this.device) {
                throw new IllegalArgumentException("Query pool does not belong to this Metal device");
            }
            metalPool.writeTimestamp(index, false);
        }
    }

    MetalTransientMemory transientMemoryImpl() {
        return this.transientMemory;
    }
}
