import io.github.imcinq.puremetal.scale.SodiumUiShape;

import java.net.URI;
import java.nio.file.FileSystem;
import java.nio.file.FileSystems;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Map;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.zip.ZipFile;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.MethodNode;
import org.objectweb.asm.tree.TypeInsnNode;

/**
 * Offline test of SodiumUiShape (gates the optional Sodium settings note and GitHub card).
 * Every given Sodium jar must be accepted; targeted bytecode tampering must be refused.
 * Usage (after ./gradlew compileJava): java -cp build/classes/java/main:ASM_JARS tools/TestSodiumUiShape.java build/classes/java/main MC_JAR SODIUM_JAR...
 */
public final class TestSodiumUiShape {
    static int passed, failed;
    static final FileSystem JRT = FileSystems.getFileSystem(URI.create("jrt:/"));

    static ClassNode parse(byte[] bytes) {
        ClassNode node = new ClassNode();
        new ClassReader(bytes).accept(node, 0);
        return node;
    }

    static Function<String, ClassNode> reader(Path ours, ZipFile mc, ZipFile sodium, Map<String, Consumer<ClassNode>> tamper) {
        return name -> {
            try {
                byte[] bytes = null;
                Path own = ours.resolve(name + ".class");
                if (Files.exists(own)) bytes = Files.readAllBytes(own);
                for (ZipFile zip : new ZipFile[] {sodium, mc}) {
                    if (bytes != null) break;
                    var e = zip.getEntry(name + ".class");
                    if (e != null) try (var in = zip.getInputStream(e)) {bytes = in.readAllBytes();}
                }
                if (bytes == null) {
                    try (var modules = Files.list(JRT.getPath("/modules"))) {
                        for (Path module : (Iterable<Path>) modules::iterator) {
                            Path p = module.resolve(name + ".class");
                            if (Files.exists(p)) {bytes = Files.readAllBytes(p); break;}
                        }
                    }
                }
                if (bytes == null) return null;
                ClassNode node = parse(bytes);
                Consumer<ClassNode> t = tamper.get(name);
                if (t != null) t.accept(node);
                return node;
            } catch (Exception e) {return null;}
        };
    }

    static void expect(String name, boolean accept, Function<String, ClassNode> read) {
        String refusal = SodiumUiShape.refusal(read);
        boolean ok = accept == (refusal == null);
        if (ok) passed++; else failed++;
        System.out.println((ok ? "PASS " : "FAIL ") + name + " -> " + (refusal == null ? "accepted" : "refused: " + refusal));
    }

    static MethodNode method(ClassNode c, String name) {
        for (MethodNode m : c.methods) if (m.name.equals(name)) return m;
        throw new IllegalStateException("no method " + name + " in " + c.name);
    }

    public static void main(String[] args) throws Exception {
        Path ours = Path.of(args[0]);
        try (ZipFile mc = new ZipFile(args[1])) {
            for (int j = 2; j < args.length; j++) {
                try (ZipFile sodium = new ZipFile(args[j])) {
                    String tag = Path.of(args[j]).getFileName().toString();
                    expect(tag + " stock", true, reader(ours, mc, sodium, Map.of()));
                    if (j != 2) continue;
                    String list = SodiumUiShape.LIST, parent = SodiumUiShape.PARENT;
                    String mod = "net/caffeinemc/mods/sodium/client/config/structure/ModOptions";
                    String widget = "net/caffeinemc/mods/sodium/client/gui/widgets/AbstractWidget";
                    Map<String, Map<String, Consumer<ClassNode>>> cases = new java.util.LinkedHashMap<>();
                    cases.put("entryHeight removed", Map.of(list, c -> c.fields.removeIf(f -> f.name.equals("entryHeight"))));
                    cases.put("addRenderableChild removed", Map.of(parent, c -> c.methods.removeIf(m -> m.name.equals("addRenderableChild"))));
                    cases.put("ModOptions local moved to another slot", Map.of(list, c -> method(c, "renderAllPages").localVariables.forEach(v -> {if (v.index == 7) v.index = 8; else if (v.index == 8) v.index = 7;})));
                    cases.put("offset local type changed", Map.of(list, c -> method(c, "renderAllPages").localVariables.forEach(v -> {if (v.index == 5) v.desc = "F";})));
                    cases.put("page local not live at SectionInfo", Map.of(list, c -> method(c, "renderAllPages").localVariables.removeIf(v -> v.index == 12)));
                    cases.put("local variable table stripped", Map.of(list, c -> method(c, "renderAllPages").localVariables = null));
                    cases.put("SectionInfo no longer created", Map.of(list, c -> method(c, "renderAllPages").instructions.forEach(i -> {if (i instanceof TypeInsnNode t && t.getOpcode() == Opcodes.NEW && t.desc.endsWith("$SectionInfo")) t.desc = "java/lang/Object";})));
                    cases.put("renderAllPages signature changed", Map.of(list, c -> method(c, "renderAllPages").desc = "(Lnet/minecraft/client/gui/screens/Screen;II)I"));
                    cases.put("ModOptions.configId removed", Map.of(mod, c -> c.methods.removeIf(m -> m.name.equals("configId"))));
                    cases.put("ModOptions.theme made private", Map.of(mod, c -> method(c, "theme").access = Opcodes.ACC_PRIVATE));
                    cases.put("ModOptions.pages made static", Map.of(mod, c -> method(c, "pages").access |= Opcodes.ACC_STATIC));
                    cases.put("ModOptions.pages made package-private", Map.of(mod, c -> method(c, "pages").access &= ~Opcodes.ACC_PUBLIC));
                    cases.put("new abstract method on AbstractWidget", Map.of(widget, c -> c.methods.add(new MethodNode(Opcodes.ACC_PUBLIC | Opcodes.ACC_ABSTRACT, "newHook", "()V", null, null))));
                    cases.put("OptionListWidget.rebuild removed", Map.of(list, c -> c.methods.removeIf(m -> m.name.equals("rebuild"))));
                    cases.put("Dim2i class missing", Map.of("net/caffeinemc/mods/sodium/client/util/Dim2i", c -> {throw new RuntimeException("absent");}));
                    for (var e : cases.entrySet()) expect(e.getKey(), false, reader(ours, mc, sodium, e.getValue()));
                    // Harmless: an unrelated method added to OptionListWidget, an unrelated field added to ModOptions.
                    expect("unrelated method added", true, reader(ours, mc, sodium, Map.of(list, c -> c.methods.add(new MethodNode(Opcodes.ACC_PUBLIC, "extra", "()V", null, null)))));
                    expect("unrelated field added", true, reader(ours, mc, sodium, Map.of(mod, c -> c.fields.add(new org.objectweb.asm.tree.FieldNode(Opcodes.ACC_PRIVATE, "extra", "I", null, null)))));
                }
            }
        }
        System.out.println("TOTAL " + passed + " passed, " + failed + " failed");
        if (failed != 0) System.exit(1);
    }
}
