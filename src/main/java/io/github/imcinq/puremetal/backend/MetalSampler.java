package io.github.imcinq.puremetal.backend;

import com.mojang.renderpearl.api.textures.AddressMode;
import com.mojang.renderpearl.api.textures.FilterMode;
import com.mojang.renderpearl.api.textures.GpuSampler;
import java.util.HashMap;
import java.util.Map;
import java.util.OptionalDouble;

final class MetalSampler implements GpuSampler {
    private final MetalDevice device;
    private final long handle;
    private final AddressMode addressModeU;
    private final AddressMode addressModeV;
    private final FilterMode minFilter;
    private final FilterMode magFilter;
    private final int maxAnisotropy;
    private final OptionalDouble maxLod;
    private boolean closed;
    private final Map<Float, Long> biased = new HashMap<>(0);

    MetalSampler(
        final MetalDevice device,
        final AddressMode addressModeU,
        final AddressMode addressModeV,
        final FilterMode minFilter,
        final FilterMode magFilter,
        final int maxAnisotropy,
        final OptionalDouble maxLod
    ) {
        this.device = device;
        this.addressModeU = addressModeU;
        this.addressModeV = addressModeV;
        this.minFilter = minFilter;
        this.magFilter = magFilter;
        this.maxAnisotropy = maxAnisotropy;
        this.maxLod = maxLod;
        this.handle = this.acquire(0.0F);
    }

    private long acquire(final float lodBias) {
        return this.device.acquireSamplerState(
            this.addressModeU == AddressMode.REPEAT ? 0 : 1,
            this.addressModeV == AddressMode.REPEAT ? 0 : 1,
            this.minFilter == FilterMode.LINEAR ? 1 : 0,
            this.magFilter == FilterMode.LINEAR ? 1 : 0,
            this.mipmapped() ? 2 : 1,
            this.maxAnisotropy,
            (float)Math.max(0.25, this.maxLod.orElse(1000.0)),
            lodBias
        );
    }

    // Same mip rules as VulkanGpuSampler: mipmapping unless maxLod is (near) zero, linear between levels.
    private boolean mipmapped() {
        return this.maxLod.orElse(1000.0) > 0.25;
    }

    long handle() {
        return this.handle;
    }

    /** The state to bind with a mip bias. Each bias is created once and kept until the sampler closes (MetalFX steps are few). */
    long handle(final float lodBias) {
        if (lodBias == 0.0F || !this.mipmapped()) {
            return this.handle;
        }
        Long biased = this.biased.get(lodBias);
        if (biased == null) {
            biased = this.acquire(lodBias);
            this.biased.put(lodBias, biased);
        }
        return biased;
    }

    @Override
    public AddressMode getAddressModeU() {
        return this.addressModeU;
    }

    @Override
    public AddressMode getAddressModeV() {
        return this.addressModeV;
    }

    @Override
    public FilterMode getMinFilter() {
        return this.minFilter;
    }

    @Override
    public FilterMode getMagFilter() {
        return this.magFilter;
    }

    @Override
    public int getMaxAnisotropy() {
        return this.maxAnisotropy;
    }

    @Override
    public OptionalDouble getMaxLod() {
        return this.maxLod;
    }

    @Override
    public boolean isClosed() {
        return this.closed;
    }

    @Override
    public void close() {
        this.destroy();
    }

    void destroy() {
        if (!this.closed) {
            this.closed = true;
            this.device.releaseSamplerState(this.handle);
            this.biased.values().forEach(this.device::releaseSamplerState);
            this.biased.clear();
        }
    }
}
