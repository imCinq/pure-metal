import io.github.imcinq.puremetal.perf.TerrainFaceCulling;
import java.nio.ByteBuffer;
import java.util.Random;
import org.lwjgl.system.MemoryUtil;

/** Standalone differential checks for stable face sorting, including guard bytes around each payload. */
public class TestTerrainFaceCulling {
    public static void main(String[] args) {
        Random random = new Random(42);
        for (int stride : new int[]{20, 32, 48}) {
            for (int n : new int[]{1, 7, 128, 4095, 4096, 4097, 8200}) {
                for (int trial = 0; trial < 20; trial++) checkSort(random, stride, n);
            }
        }
        System.out.println("Terrain face sorting checks passed");
    }

    private static void checkSort(Random random, int stride, int n) {
        byte[] source = new byte[n * stride + 16];
        random.nextBytes(source);
        byte[] expected = source.clone();
        byte[] keys = new byte[n];
        int[] counts = new int[7];
        for (int i = 0; i < n; i++) {
            keys[i] = (byte) random.nextInt(7);
            counts[keys[i]]++;
        }
        int dst = 8;
        for (int bucket = 0; bucket < counts.length; bucket++) {
            for (int i = 0; i < n; i++) {
                if (keys[i] != bucket) continue;
                System.arraycopy(source, 8 + i * stride, expected, dst, stride);
                dst += stride;
            }
        }
        ByteBuffer actual = MemoryUtil.memAlloc(source.length);
        try {
            actual.put(source).flip();
            if (!TerrainFaceCulling.sortFacesInPlace(MemoryUtil.memAddress(actual) + 8, n, stride, keys, counts)
                || !actual.equals(ByteBuffer.wrap(expected))) {
                throw new AssertionError("Sort or guard mismatch at stride " + stride + ", faces " + n);
            }
        } finally {
            MemoryUtil.memFree(actual);
        }
    }
}
