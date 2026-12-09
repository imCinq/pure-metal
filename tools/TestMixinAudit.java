// Fabric initialization and class transformation only. Does not start Minecraft or open a window.
// Applies every Pure Metal mixin to its target (Mixin audit) and fails on any apply error or, with
// -Dmixin.debug.countInjections=true, on any injector that matched nothing. Catches handler descriptor drift
// that a target-exists check misses. Run on the Loom dev runtime classpath (with and without -Psodium) with
// -Dfabric.development=true and -Dfabric.classPathGroups=<classes dir>:<resources dir>; args: GAME_DIR.
import java.io.OutputStream;
import java.io.PrintStream;
import java.util.ArrayList;
import java.util.List;
import net.fabricmc.api.EnvType;
import net.fabricmc.loader.impl.launch.knot.Knot;

public final class TestMixinAudit {
    static final PrintStream OUT = System.out;
    static final List<String> PROBLEMS = new ArrayList<>();

    public static void main(String[] args) throws Exception {
        // Fabric's logger writes to System.out; keep every puremetal mixin failure or injection warning.
        System.setOut(new PrintStream(new OutputStream() {
            private final StringBuilder line = new StringBuilder();
            @Override public void write(int b) {
                if (b == '\n') { take(line.toString()); line.setLength(0); } else line.append((char) b);
            }
        }, true));
        System.setErr(System.out);
        ClassLoader loader = new Knot(EnvType.CLIENT).init(new String[]{"--gameDir", args[0]});
        Object mods = Class.forName("TestMixinAudit$Run", true, loader).getMethod("run").invoke(null);
        System.out.flush();
        OUT.println("mods: " + mods);
        for (String problem : PROBLEMS) OUT.println("FAIL " + problem);
        OUT.println(PROBLEMS.isEmpty() ? "PASS mixin audit: every applicable Pure Metal mixin applied" : PROBLEMS.size() + " mixin problems");
        if (!PROBLEMS.isEmpty()) System.exit(1);
    }

    static void take(String text) {
        boolean ours = text.contains("puremetal");
        if (ours && (text.contains("Mixin apply for mod puremetal failed") || text.contains("Injection warning")
                || text.contains("InvalidInjectionException") || text.contains("Critical injection failure")
                || text.contains("FAILED during") || text.contains("was not located") || text.contains("could not be applied"))) {
            PROBLEMS.add(text.length() > 600 ? text.substring(0, 600) : text);
        }
    }

    public static final class Run {
        public static String run() {
            var loader = net.fabricmc.loader.api.FabricLoader.getInstance();
            var mods = new StringBuilder();
            for (String id : new String[]{"puremetal", "sodium", "sodium-extra", "distanthorizons", "fabric-rendering-fluids-v1"})
                loader.getModContainer(id).ifPresent(m -> mods.append(id).append(' ').append(m.getMetadata().getVersion().getFriendlyString()).append("; "));
            org.spongepowered.asm.mixin.MixinEnvironment.getCurrentEnvironment().audit();
            return mods.toString();
        }
    }
}
