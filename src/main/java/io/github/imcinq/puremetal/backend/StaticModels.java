package io.github.imcinq.puremetal.backend;

import com.mojang.blaze3d.vertex.BufferBuilder;
import com.mojang.blaze3d.vertex.ByteBufferBuilder;
import com.mojang.blaze3d.vertex.DefaultVertexFormat;
import com.mojang.blaze3d.vertex.PoseStack;
import com.mojang.blaze3d.vertex.VertexConsumer;
import com.mojang.blaze3d.vertex.VertexFormat;
import com.mojang.logging.LogUtils;
import com.mojang.renderpearl.api.pipeline.PrimitiveTopology;
import io.github.imcinq.puremetal.bench.ModelProfile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.Set;
import net.minecraft.client.Minecraft;
import net.minecraft.client.model.geom.EntityModelSet;
import net.minecraft.client.model.object.chest.ChestModel;
import net.minecraft.client.renderer.feature.ModelFeatureRenderer;
import net.minecraft.client.renderer.StagedVertexBuffer;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import org.joml.Matrix3f;
import org.joml.Matrix4f;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.slf4j.Logger;

/**
 * Optional Metal 3 path for closed chests and shulker boxes. Prepare keeps the first model in each draw in the
 * ordinary buffer, so Minecraft still owns the draw, indices and bindings. Subsequent copies
 * record their insertion points relative to that buffer. At execution we split the original
 * draw around the inserts. Sorted quads, damage decals and animated lids stay on the regular path.
 * All mutable state belongs to the render thread.
 */
public final class StaticModels {
    private StaticModels() {}

    static final boolean ENABLED = Boolean.getBoolean("puremetal.residentModels");
    /** Runtime switch for in-process A/B runs (-Dpuremetal.benchAB=residentModels). Only read while preparing a draw. */
    private static volatile boolean live = true;
    // The inner model class is package-private. Only match the exact vanilla implementation.
    private static final String SHULKER_MODEL = "net.minecraft.client.renderer.blockentity.ShulkerBoxRenderer$ShulkerBoxModel";
    private static final Logger LOG = LogUtils.getLogger();

    public interface Count {
        int puremetal$vertices();
    }

    public interface Layout extends Count {
        VertexFormat puremetal$format();
        boolean puremetal$unsorted();
    }
    private static long handle;

    private static final class Template {
        final Object mapping;
        final Matrix3f basis, normal;
        final int first, vertices;
        Template(ModelFeatureRenderer.Submit<?> submit, int first, int vertices) {
            PoseStack.Pose pose = submit.pose();
            this.mapping = submit.uvMapping();
            this.first = first;
            this.vertices = vertices;
            this.basis = new Matrix3f(pose.pose());
            this.normal = new Matrix3f(pose.normal());
        }
        boolean matches(ModelFeatureRenderer.Submit<?> s) { return mapping == s.uvMapping() && aligned(s.pose()); }
        boolean aligned(PoseStack.Pose pose) {
            if (!normal.equals(pose.normal()))
                return false;
            Matrix4f p = pose.pose();
            return basis.m00() == p.m00() && basis.m01() == p.m01() && basis.m02() == p.m02() && basis.m10() == p.m10()
                    && basis.m11() == p.m11() && basis.m12() == p.m12() && basis.m20() == p.m20() && basis.m21() == p.m21()
                    && basis.m22() == p.m22();
        }
    }
    private static final IdentityHashMap<Object, ArrayList<Template>> library = new IdentityHashMap<>();
    private static final Set<Object> approved = Collections.newSetFromMap(new IdentityHashMap<>());
    private static int templates;

    private static final class Batch {
        int seen, vertices, largest;
        boolean drawn;
        Object renderType;
        ByteBuffer records;
        void clear() {
            seen = vertices = largest = 0;
            drawn = false;
            renderType = null;
            if (records != null)
                records.clear();
        }
        int size() { return records == null ? 0 : records.position() / 32; }
        void add(Template template, Matrix4f p, int light, int overlay, int position) {
            if (records == null)
                records = ByteBuffer.allocateDirect(8192).order(ByteOrder.nativeOrder());
            else if (records.remaining() < 32) {
                var bigger = ByteBuffer.allocateDirect(records.capacity() * 2).order(ByteOrder.nativeOrder());
                bigger.put(records.flip());
                records = bigger;
            }
            records.putFloat(p.m30()).putFloat(p.m31()).putFloat(p.m32()).putInt(template.first);
            records.putInt(light).putInt(overlay).putInt(template.vertices).putInt(position);
            vertices += template.vertices;
        }
    }

    private static final IdentityHashMap<StagedVertexBuffer.Draw, Batch> batches = new IdentityHashMap<>();
    private static final ArrayDeque<Batch> free = new ArrayDeque<>();
    private static StagedVertexBuffer.Draw last;
    private static VertexConsumer sink;
    private static StagedVertexBuffer.ExecuteInfo pending;
    private static Batch next;
    private static Batch active;
    private static int peak;
    private static boolean seenReady;
    private static EntityModelSet modelSet;

    static void release(long device) {
        if (device != handle) return;
        handle = 0;
        modelSet = null;
        templates = 0;
        peak = 0;
        seenReady = false;
        library.clear();
        approved.clear();
        end();
        free.clear();
    }

    static void init(long device) {
        release(handle);
        try (var input = StaticModels.class.getResourceAsStream("/assets/puremetal/shaders/static_models.metal");
                var stack = MemoryStack.stackPush()) {
            if (input == null)
                return;
            var src = stack.UTF8(new String(input.readAllBytes(), java.nio.charset.StandardCharsets.UTF_8));
            if (MetalNative.modelsInit(
                        device, MemoryUtil.memAddress(src), Boolean.getBoolean("puremetal.residentModelsCpu") ? 1 : 0)) {
                handle = device;
                io.github.imcinq.puremetal.bench.Bench.registerAB("residentModels", on -> live = on);
                LOG.info("Pure Metal: resident model arena initialized");
            }
        } catch (java.io.IOException failure) {
            LOG.warn("Pure Metal: model shader cannot be read", failure);
        }
    }

    public static void builder(StagedVertexBuffer.Draw draw, VertexConsumer builder) {
        last = draw;
        sink = builder;
    }

    private static <S> Template template(ModelFeatureRenderer.Submit<S> submit) {
        var group = library.get(submit.model());
        if (group == null) {
            if (library.size() >= 512 || templates >= 512)
                return null;
            group = new ArrayList<>();
            library.put(submit.model(), group);
        }
        for (int i = 0; i < group.size(); i++)
            if (group.get(i).matches(submit))
                return group.get(i);
        if (templates >= 512)
            return null;
        // Bake at the origin to retain precision even on servers far from world zero.
        try (var bytes = new ByteBufferBuilder(8192)) {
            var builder = new BufferBuilder(bytes, PrimitiveTopology.QUADS, DefaultVertexFormat.ENTITY);
            var pose = new PoseStack();
            pose.last().set(submit.pose());
            pose.last().pose().setTranslation(0, 0, 0);
            submit.model().setupAnim(submit.state());
            submit.model().renderToBuffer(
                    pose, submit.uvMapping().wrap(builder), submit.lightCoords(), submit.overlayCoords(), submit.tintedColor());
            try (var data = builder.build()) {
                if (data == null)
                    return null;
                int n = data.drawState().vertexCount();
                ByteBuffer raw = data.vertexBuffer();
                if (n <= 0 || n > 128 || n % 4 != 0 || raw.remaining() != 36 * n)
                    return null;
                int slot = MetalNative.modelStore(handle, MemoryUtil.memAddress(raw), n);
                if (slot < 0)
                    return null;
                var result = new Template(submit, slot, n);
                group.add(result);
                templates++;
                return result;
            }
        }
    }

    public static boolean accept(ModelFeatureRenderer.Submit<?> submit, VertexConsumer builder) {
        if (handle == 0 || !live)
            return false;
        Class<?> type = submit.model().getClass();
        if (type != ChestModel.class && !type.getName().equals(SHULKER_MODEL)) return false;
        Matrix4f pose = submit.pose().pose();
        if ((pose.properties() & Matrix4f.PROPERTY_AFFINE) == 0 || !pose.isFinite() || !submit.pose().normal().isFinite())
            return false;
        if (!(last instanceof Layout layout) || !(builder instanceof Count target) || builder != sink
                || !layout.puremetal$unsorted() || layout.puremetal$format() != DefaultVertexFormat.ENTITY
                || layout.puremetal$format().getVertexSize() != 36 || submit.sheetedDecalPose() != null
                || !(submit.state() instanceof Float f) || f != 0.0f || submit.tintedColor() != -1
                || !(submit.uvMapping() instanceof TextureAtlasSprite))
            return false;
        // A resource reload replaces the model set. Drop references to the old models and
        // sprites before preparing the first batch in the new generation.
        if (batches.isEmpty()) {
            EntityModelSet current = Minecraft.getInstance().getEntityModels();
            if (current != modelSet) {
                if (modelSet != null && !MetalNative.modelReset(handle)) {
                    release(handle);
                    return false;
                }
                library.clear();
                approved.clear();
                templates = 0;
                modelSet = current;
            }
        }
        Batch b = batches.get(last);
        if (b == null) {
            b = free.pollFirst();
            if (b == null)
                b = new Batch();
            b.renderType = submit.renderType();
            batches.put(last, b);
        }
        b.seen++;
        if (b.renderType != submit.renderType() || !approved.contains(b.renderType) || b.size() >= 16384)
            return false;
        Template t = template(submit);
        if (t == null)
            return false;
        // One full model of each maximum size stays in the original stream. This
        // requests a large enough shared quad index buffer and anchors the draw.
        if (t.vertices > b.largest) {
            b.largest = t.vertices;
            return false;
        }
        int position = layout.puremetal$vertices() + target.puremetal$vertices();
        if (position <= 0 || position % 4 != 0)
            return false;
        b.add(t, submit.pose().pose(), submit.lightCoords(), submit.overlayCoords(), position);
        return true;
    }

    public static void execution(StagedVertexBuffer.Draw draw, StagedVertexBuffer.ExecuteInfo info) {
        pending = info;
        next = batches.get(draw);
    }

    public static void bind(StagedVertexBuffer.ExecuteInfo info) { active = info == pending ? next : null; }
    public static void unbind() { active = null; }

    public static void end() {
        if (!batches.isEmpty()) {
            for (Batch b : batches.values()) {
                if (b.size() > 0 && !b.drawn)
                    warn("Pure Metal: {} resident model instances were prepared but never drawn", b.size());
                b.clear();
                if (free.size() < 32)
                    free.add(b);
            }
            batches.clear();
        }
        last = null;
        sink = null;
        pending = null;
        next = null;
        active = null;
    }

    private static boolean warned;

    private static void warn(String message, Object detail) {
        if (warned)
            return;
        warned = true;
        LOG.warn(message + " (reported once)", detail);
    }

    static boolean render(long device, String name, int count, int n, int first, int base, int start) {
        Batch b = active;
        if (b == null)
            return false;
        boolean supported = handle == device && first == 0 && n == 1 && start == 0 && pending.customIndexBuffer() == null
                && MetalNative.modelReady(device);
        if (supported && approved.size() < 512) {
            approved.add(b.renderType);
        }
        int size = b.size();
        long result = 0;
        if (size > 0) {
            b.drawn = true;
            if (device != handle || pending.customIndexBuffer() != null || first != 0 || n != 1 || start != 0) {
                warn("Pure Metal: entity draw layout changed after preparation, {} resident instances skipped", size);
                return false;
            }
            result = MetalNative.modelRender(device, MemoryUtil.memAddress(b.records, 0), size, count, base);
            if (result < 0) {
                // Nothing was drawn natively. Let the ordinary draw run so the frame stays valid.
                warn("Pure Metal: resident model draw rejected (code {}), instances skipped", result);
                return false;
            }
            ModelProfile.record(size, b.vertices, templates, result);
        }
        if ((size > peak && (peak == 0 || size > peak * 1.6)) || (peak == 0 && !seenReady)) {
            seenReady = true;
            peak = size;
            LOG.info("Pure Metal: resident models={} eligible={} ready={} templates={} bytes={} cpu={} pipeline={}", size, b.seen,
                    supported, templates, (int) result, (result & (1L << 62)) != 0, name);
        }
        return size > 0;
    }
}
