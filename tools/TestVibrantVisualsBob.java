import io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsBob;
import org.joml.Matrix4f;

/**
 * Offline test of VibrantVisualsBob: a reverse-Z perspective with temporal jitter times a bob (rotation + translation) splits back into both;
 * a plain projection gives an identity bob; a scaled (nausea) matrix is refused.
 * Usage: java -cp build/classes/java/main:JOML_JAR tools/TestVibrantVisualsBob.java
 */
public final class TestVibrantVisualsBob {
    static int failed;

    static void check(String name, boolean ok) {
        if (!ok) failed++;
        System.out.println((ok ? "PASS " : "FAIL ") + name);
    }

    static Matrix4f perspective(float jx, float jy) {
        // reverse Z [0, 1], near 0.05, infinite-ish far as the game's: clip z = 0.05, w = -z
        Matrix4f p = new Matrix4f().zero();
        p.m00(1.2F).m11(2.1F).m20(jx).m21(jy).m22(0.0F).m23(-1.0F).m32(0.05F);
        return p;
    }

    static boolean near(Matrix4f a, Matrix4f b) {
        return a.equals(b, 1.0e-4F);
    }

    public static void main(String[] args) {
        Matrix4f bob = new Matrix4f().translate(0.03F, -0.02F, 0.0F).rotateZ(0.02F).rotateX(0.015F);
        for (float j : new float[] {0.0F, 0.0007F}) {
            Matrix4f p = perspective(j, -j);
            Matrix4f m = new Matrix4f(p).mul(bob);
            float[] level = new float[16], out = new float[16];
            m.get(level);
            Matrix4f b = new Matrix4f();
            boolean ok = VibrantVisualsBob.split(level, out, b);
            check("split jitter " + j, ok);
            check("plain projection back, jitter " + j, ok && near(new Matrix4f().set(out), p));
            check("bob back, jitter " + j, ok && near(b, bob));
        }
        float[] plain = new float[16], out = new float[16];
        perspective(0.0F, 0.0F).get(plain);
        Matrix4f b = new Matrix4f();
        check("no bob gives identity", VibrantVisualsBob.split(plain, out, b) && near(b, new Matrix4f()));
        float[] warped = new float[16];
        new Matrix4f(perspective(0.0F, 0.0F)).mul(new Matrix4f().scale(1.0F, 1.2F, 0.9F)).get(warped);
        check("scaled matrix refused", !VibrantVisualsBob.split(warped, out, new Matrix4f()));
        System.out.println(failed == 0 ? "all checks passed" : failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }
}
