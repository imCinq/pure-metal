package io.github.imcinq.puremetal.visual.voxel;

// Compile alongside VoxelMath.java. No Minecraft or Metal runtime required.
public final class TestColoredLight {
    public static void main(String[] args) {
        for (int step : new int[] {55, 32}) {
            for (int source : new int[] {0xffa648, 0x41caff, 0x9deaff, 0x84ffad, 0xffffff, 0}) {
                int rgb = source;
                for (int distance = 1; distance <= 8; distance++) {
                    rgb = VoxelMath.attenuateLight(rgb >> 16, (rgb >> 8) & 255, rgb & 255, step);
                    int peak = Math.max(rgb >> 16, Math.max((rgb >> 8) & 255, rgb & 255));
                    int expected = source == 0 ? 0 : Math.max(0, 255 - distance * step);
                    if (peak != expected) throw new AssertionError("Light reach changed");
                    for (int shift = 0; shift <= 16; shift += 8) {
                        double channel = ((source >> shift) & 255) * peak / 255.0;
                        if (Math.abs(((rgb >> shift) & 255) - channel) > 2) throw new AssertionError("Hue drift");
                    }
                }
            }
        }
        System.out.println("PASS colored light falloff");
    }
}
