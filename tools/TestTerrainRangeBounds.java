import io.github.imcinq.puremetal.perf.TerrainFaceCulling.Buckets;
import io.github.imcinq.puremetal.perf.TerrainRangeBounds;
import net.minecraft.client.renderer.DynamicGpuData.IndexedDraw;
import net.minecraft.client.renderer.culling.Frustum;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.BlockPos;
import net.minecraft.world.phys.AABB;
import org.joml.Matrix4f;
import org.joml.Vector3f;
import java.util.*;

public class TestTerrainRangeBounds {
    public static void main(String[] args) {
        if (!TerrainRangeBounds.ENABLED) throw new AssertionError("Run with -Dpuremetal.terrainTrim=true");
        int reduced = 0;
        Frustum view = new Frustum(new Matrix4f(), new Matrix4f()) {
            public boolean isVisible(AABB box) { return box.maxX >= 8; }
        };
        var p = new Vector3f();
        var quad = new BakedQuad(p, p, p, p, 0, 0, 0, 0, null, null);
        var random = new Random(76);
        for (int k = 0; k < 5000; k++) {
            int[] n = random.ints(7, 0, 128).toArray();
            var bounds = new TerrainRangeBounds();
            var visible = new BitSet();
            int q = 0;
            for (int b = 0; b < 7; b++) {
                boolean show = false;
                for (int i = 0; i < n[b]; i++, q++) {
                    if (i % 16 == 0) show = random.nextBoolean();
                    bounds.add(b, i, show ? 10 : 0, 8, 8, quad);
                    if (show) visible.set(q);
                }
            }
            var buckets = new Buckets(n,16,16,16,0,0,0,bounds);
            var baseline = new ArrayList<IndexedDraw>();
            var trimmed = new ArrayList<IndexedDraw>();
            buckets.emitDraws(baseline,10,8,8,17,null,BlockPos.ZERO);
            buckets.emitDraws(trimmed,10,8,8,17,view,BlockPos.ZERO);
            if (!baseline.equals(trimmed)) reduced++;
            if (trimmed.size()>baseline.size()) throw new AssertionError();
            int end=0;
            for (var draw:trimmed) {
                int start=draw.baseVertex()/4;
                if (start<end || draw.baseInstance()!=17 || draw.indexCount()%6!=0 || draw.indexCount()<=0) throw new AssertionError();
                end=start+draw.indexCount()/6;
                visible.clear(start,end);
            }
            if (!visible.isEmpty() || end>q) throw new AssertionError();
        }
        if (reduced == 0) throw new AssertionError("No trimming observed");
        System.out.println("5000 range checks passed");
    }
}
