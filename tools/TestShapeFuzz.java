import io.github.imcinq.puremetal.lod.LodShaderPatch;
import io.github.imcinq.puremetal.lod.SodiumLodShape;
import io.github.imcinq.puremetal.perf.CanonicalProgram;
import io.github.imcinq.puremetal.perf.CanonicalSpirv;
import io.github.imcinq.puremetal.scale.SodiumUiShape;

import java.net.URL;
import java.net.URLClassLoader;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.*;
import java.util.function.Function;
import java.util.zip.ZipFile;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.*;

/**
 * Headless fault injection for the three version-independent Sodium/Fast Terrain checks. The oracle everywhere: a fault is either refused cleanly,
 * or (only where that is correct) accepted with a result that still works. Never a crash, never an acceptance that breaks.
 *   A. CanonicalSpirv.sameExceptBindings: every single-word change of real in-game SPIR-V is refused except binding/set literals.
 *   B. SodiumLodShape: every single-line deletion of Sodium's shader texts; when accepted, the patched shaders must compile. Every single-character
 *      change inside the stock sampling functions must be refused.
 *   C. SodiumUiShape: every class it reads made missing or throwing, every Sodium member our UI code uses deleted, made private, package-private
 *      or flipped static; plus the in-game style class-loader resource path.
 * Usage: java --enable-native-access=ALL-UNNAMED -cp build/classes/java/main:build/resources/main:LWJGL:ASM tools/TestShapeFuzz.java SPV_DIR MC_JAR OURS_DIR SODIUM_JAR...
 */
public final class TestShapeFuzz {
    static int passed, failed;
    static final List<String> failures = new ArrayList<>();

    static void check(boolean ok, String what) {
        if (ok) passed++; else {failed++; failures.add(what);}
    }

    public static void main(String[] args) throws Exception {
        Path spv = Path.of(args[0]), ours = Path.of(args[2]);
        try (ZipFile mc = new ZipFile(args[1])) {
            bindings(spv);
            for (int j = 3; j < args.length; j++) {
                try (ZipFile sodium = new ZipFile(args[j])) {
                    String tag = Path.of(args[j]).getFileName().toString();
                    int before = failed;
                    lodShape(tag, sodium, mc);
                    uiShape(tag, ours, sodium, mc, Path.of(args[j]), Path.of(args[1]));
                    System.out.println(tag + ": " + (failed == before ? "ok" : (failed - before) + " failures"));
                }
            }
        }
        failures.stream().limit(40).forEach(f -> System.out.println("FAIL " + f));
        System.out.println("TOTAL " + passed + " passed, " + failed + " failed");
        if (failed != 0) System.exit(1);
    }

    // ---------- A ----------
    static void bindings(Path dir) throws Exception {
        try (var files = Files.list(dir)) {
            for (Path actualPath : files.filter(p -> p.toString().endsWith("-actual.spv")).toList()) {
                byte[] actual = Files.readAllBytes(actualPath);
                byte[] exact = Files.readAllBytes(Path.of(actualPath.toString().replace("-actual.spv", "-exact.spv")));
                String tag = actualPath.getFileName().toString();
                check(CanonicalSpirv.sameExceptBindings(ByteBuffer.wrap(actual), ByteBuffer.wrap(exact)), tag + " real pair accepted");
                Set<Integer> literals = bindingLiterals(exact);
                int words = actual.length / 4, allowed = 0;
                for (int i = 0; i < words; i++) {
                    for (int bit : new int[] {0, 16, 31}) {
                        byte[] m = actual.clone();
                        ByteBuffer b = ByteBuffer.wrap(m).order(ByteOrder.LITTLE_ENDIAN);
                        b.putInt(i * 4, b.getInt(i * 4) ^ (1 << bit));
                        boolean same = CanonicalSpirv.sameExceptBindings(ByteBuffer.wrap(m), ByteBuffer.wrap(exact));
                        boolean expected = literals.contains(i);
                        if (expected) allowed++;
                        check(same == expected, tag + " word " + i + " bit " + bit + " expected " + (expected ? "accept" : "refuse"));
                    }
                }
                check(!CanonicalSpirv.sameExceptBindings(ByteBuffer.wrap(Arrays.copyOf(actual, actual.length - 4)), ByteBuffer.wrap(exact)), tag + " truncated");
                check(!CanonicalSpirv.sameExceptBindings(ByteBuffer.wrap(Arrays.copyOf(actual, actual.length + 4)), ByteBuffer.wrap(exact)), tag + " extended");
                check(!CanonicalSpirv.sameExceptBindings(ByteBuffer.wrap(Arrays.copyOf(actual, 18)), ByteBuffer.wrap(Arrays.copyOf(exact, 18))), tag + " shorter than header");
                // Turning a Binding decoration into a DescriptorSet one (word 2) or retargeting it (word 1) is refused even though word 3 may differ.
                System.out.println(tag + ": " + words + " words, " + literals.size() + " binding/set literals, " + allowed + " allowed flips");
            }
        }
    }

    static Set<Integer> bindingLiterals(byte[] spv) {
        ByteBuffer b = ByteBuffer.wrap(spv).order(ByteOrder.LITTLE_ENDIAN);
        Set<Integer> out = new HashSet<>();
        int i = 5, n = spv.length / 4;
        while (i < n) {
            int head = b.getInt(i * 4), count = head >>> 16, op = head & 0xffff;
            if (op == 71 && count == 4 && (b.getInt((i + 2) * 4) == 33 || b.getInt((i + 2) * 4) == 34)) out.add(i + 3);
            i += Math.max(count, 1);
        }
        return out;
    }

    // ---------- B ----------
    static String read(ZipFile zip, String entry) throws Exception {
        var e = zip.getEntry(entry);
        if (e == null) return null;
        try (var in = zip.getInputStream(e)) {return new String(in.readAllBytes(), StandardCharsets.UTF_8);}
    }

    static void lodShape(String tag, ZipFile sodium, ZipFile mc) throws Exception {
        String base = "assets/sodium/shaders/";
        String[] texts = {read(sodium, base + "blocks/block_layer_opaque.vsh"), read(sodium, base + "blocks/block_layer_opaque.fsh"),
            read(sodium, base + "include/chunk_vertex.glsl"), read(sodium, base + "include/globals.glsl")};
        String[] names = {"vsh", "fsh", "chunk_vertex", "globals"};
        check(refusal(texts) == null, tag + " stock shaders accepted");
        int accepted = 0, refused = 0, sodiumBroken = 0;
        for (int t = 0; t < 4; t++) {
            String[] lines = texts[t].split("\n", -1);
            for (int l = 0; l < lines.length; l++) {
                if (lines[l].isBlank()) continue;
                String[] m = texts.clone();
                List<String> kept = new ArrayList<>(Arrays.asList(lines));
                kept.remove(l);
                m[t] = String.join("\n", kept);
                String refusal = refusal(m);
                String where = tag + " " + names[t] + " line " + (l + 1) + " deleted (" + lines[l].strip() + ")";
                if (refusal != null) {refused++; continue;}
                accepted++;
                // Accepted: the patched shaders must compile whenever Sodium's own (unpatched) shaders still compile.
                boolean stockCompiles = compiles(m, false, sodium, mc, t);
                if (!stockCompiles) {sodiumBroken++; continue;}
                check(compiles(m, true, sodium, mc, t), where + ": accepted but the patched shader does not compile");
                // Lines the patch relies on must never be deletable.
                String s = lines[l].strip();
                check(!(s.contains("_vert_position =") || s.contains("_material_params =") || s.contains("VERTEX_OFFSET =") || s.contains("VERTEX_SCALE =")
                    || s.contains("u_UseRGSS ?") || s.contains("u_TexelSize;") || s.contains("u_UseRGSS;") || s.contains("u_BlockTex;") || s.equals("_vert_init();")),
                    where + ": accepted without a line the patch relies on");
            }
        }
        // Every single-character change inside the stock sampling functions is refused.
        String fsh = texts[1];
        int at = fsh.indexOf("vec4 sampleNearest(sampler2D source, vec2 uv, vec2 pixelSize, vec2 du");
        int end = fsh.indexOf("void main() {");
        int chars = 0;
        for (int i = at; i < end - 1; i++) {
            char c = fsh.charAt(i);
            char r = Character.isDigit(c) ? (c == '9' ? '8' : (char) (c + 1)) : Character.isLetter(c) ? (c == 'z' ? 'y' : (char) (c + 1)) : c == ' ' ? '\t' : c == '\n' ? ' ' : '#';
            String[] m = texts.clone();
            m[1] = fsh.substring(0, i) + r + fsh.substring(i + 1);
            check(refusal(m) != null, tag + " sampling char " + (i - at) + " '" + c + "'->'" + r + "' accepted");
            chars++;
        }
        System.out.println(tag + " LOD shape: line deletions refused " + refused + ", accepted " + accepted + " (of which Sodium itself broken " + sodiumBroken + "); sampling chars changed " + chars);
    }

    static String refusal(String[] t) {
        try {return SodiumLodShape.refusal(t[0], t[1], t[2], t[3]);}
        catch (Throwable crash) {failures.add("SodiumLodShape crashed: " + crash); failed++; return "crash";}
    }

    static boolean compiles(String[] t, boolean patched, ZipFile sodium, ZipFile mc, int mutated) {
        var includes = CanonicalProgram.fromText(name -> {
            try {
                String[] parts = name.split(":", 2);
                if (name.equals("sodium:chunk_vertex.glsl")) return t[2];
                if (name.equals("sodium:globals.glsl")) return t[3];
                return read(parts[0].equals("sodium") ? sodium : mc, "assets/" + parts[0] + "/shaders/include/" + parts[1]);
            } catch (Exception e) {return null;}
        });
        try {
            for (boolean fragment : new boolean[] {false, true}) {
                String text = fragment ? t[1] : t[0];
                if (patched) text = LodShaderPatch.patch(text, true, !fragment, true, true);
                if (CanonicalProgram.compile(text, "sodium:blocks/block_layer_opaque", fragment, Map.of("ALPHA_CUTOUT", "0.5"), Set.of("USE_FOG", "USE_VERTEX_COMPRESSION"),
                    Map.of("RENDERPEARL_DEPTH_IS_ZERO_TO_ONE", ""), includes, true) == null) return false;
            }
            return true;
        } catch (Throwable error) {return false;}
    }

    // ---------- C ----------
    static ClassNode parse(byte[] bytes) {
        ClassNode node = new ClassNode();
        new ClassReader(bytes).accept(node, 0);
        return node;
    }

    static Function<String, ClassNode> jarReader(Path ours, ZipFile sodium, ZipFile mc) {
        Map<String, Optional<byte[]>> cache = new HashMap<>();
        return name -> cache.computeIfAbsent(name, n -> {
            try {
                Path own = ours.resolve(n + ".class");
                if (Files.exists(own)) return Optional.of(Files.readAllBytes(own));
                for (ZipFile zip : new ZipFile[] {sodium, mc}) {
                    var e = zip.getEntry(n + ".class");
                    if (e != null) try (var in = zip.getInputStream(e)) {return Optional.of(in.readAllBytes());}
                }
                try (var in = ClassLoader.getSystemClassLoader().getResourceAsStream(n + ".class")) {
                    return in == null ? Optional.empty() : Optional.of(in.readAllBytes());
                }
            } catch (Exception e) {return Optional.empty();}
        }).map(TestShapeFuzz::parse).orElse(null);
    }

    static String ui(Function<String, ClassNode> read, String what) {
        try {return SodiumUiShape.refusal(read);}
        catch (Throwable crash) {failures.add(what + ": SodiumUiShape crashed: " + crash); failed++; return "crash";}
    }

    record Ref(String owner, String name, String desc, boolean field) {}

    static void uiShape(String tag, Path ours, ZipFile sodium, ZipFile mc, Path sodiumPath, Path mcPath) throws Exception {
        Function<String, ClassNode> base = jarReader(ours, sodium, mc);
        // In-game style: class bytes as class-loader resources (Pure Metal, Sodium, Minecraft on one loader; JDK through the system loader).
        try (URLClassLoader loader = new URLClassLoader(new URL[] {ours.toUri().toURL(), sodiumPath.toUri().toURL(), mcPath.toUri().toURL()}, null)) {
            Function<String, ClassNode> resources = name -> {
                try (var in = loader.getResourceAsStream(name + ".class")) {
                    if (in != null) return parse(in.readAllBytes());
                } catch (Exception e) {return null;}
                try (var in = ClassLoader.getSystemClassLoader().getResourceAsStream(name + ".class")) {
                    return in == null ? null : parse(in.readAllBytes());
                } catch (Exception e) {return null;}
            };
            check(ui(resources, tag) == null, tag + " class-loader resource path accepted");
        }
        Set<String> readNames = new LinkedHashSet<>();
        check(ui(n -> {readNames.add(n); return base.apply(n);}, tag) == null, tag + " stock accepted");
        // Every class the check reads: missing, or the reader throws (runtime and linkage errors).
        for (String name : readNames) {
            check(ui(n -> n.equals(name) ? null : base.apply(n), tag) != null, tag + " accepted with " + name + " missing");
            check(ui(n -> {if (n.equals(name)) throw new IllegalStateException("io"); return base.apply(n);}, tag) != null, tag + " accepted when reading " + name + " throws");
            check(ui(n -> {if (n.equals(name)) throw new NoClassDefFoundError("x"); return base.apply(n);}, tag) != null, tag + " accepted when reading " + name + " throws a linkage error");
        }
        // Every Sodium member our UI code uses.
        Set<Ref> refs = new LinkedHashSet<>();
        ArrayDeque<String> queue = new ArrayDeque<>(SodiumUiShape.OURS);
        Set<String> seen = new HashSet<>();
        while (!queue.isEmpty()) {
            String n = queue.poll();
            if (!seen.add(n)) continue;
            ClassNode c = base.apply(n);
            if (c.innerClasses != null) for (var i : c.innerClasses) if (i.name.startsWith(n + "$")) queue.add(i.name);
            for (MethodNode m : c.methods) if (m.instructions != null) for (AbstractInsnNode insn : m.instructions) {
                if (insn instanceof MethodInsnNode call && call.owner.startsWith("net/caffeinemc/")) refs.add(new Ref(call.owner, call.name, call.desc, false));
                if (insn instanceof FieldInsnNode f && f.owner.startsWith("net/caffeinemc/")) refs.add(new Ref(f.owner, f.name, f.desc, true));
            }
        }
        int members = 0;
        for (Ref ref : refs) {
            String declaring = declaring(base, ref);
            if (declaring == null || !declaring.startsWith("net/caffeinemc/")) continue; // declared by Minecraft or the JDK: fixed for this game version
            members++;
            String what = tag + " " + declaring + "." + ref.name + ref.desc;
            // Deleted: refused unless the JVM would still resolve the call to a concrete method elsewhere in the owner's hierarchy (e.g. a Minecraft default method).
            Function<String, ClassNode> deleted = mutate(base, declaring, ref, x -> -1);
            boolean stillResolves = ref.field ? declaring(deleted, ref) != null : concreteIn(deleted, ref);
            String afterDelete = ui(deleted, what);
            check(stillResolves || afterDelete != null, what + " deleted but accepted");
            check(ui(mutate(base, declaring, ref, a -> (a & ~(Opcodes.ACC_PUBLIC | Opcodes.ACC_PROTECTED)) | Opcodes.ACC_PRIVATE), what) != null, what + " made private but accepted");
            check(ui(mutate(base, declaring, ref, a -> a & ~(Opcodes.ACC_PUBLIC | Opcodes.ACC_PROTECTED | Opcodes.ACC_PRIVATE)), what) != null, what + " made package-private but accepted");
            check(ui(mutate(base, declaring, ref, a -> a ^ Opcodes.ACC_STATIC), what) != null, what + " static flipped but accepted");
        }
        System.out.println(tag + " UI shape: " + readNames.size() + " classes faulted 3 ways, " + members + " Sodium members faulted 4 ways");
    }

    /** True when ref.owner's hierarchy (classes and interfaces) has a non-abstract, non-static method ref.name+desc. */
    static boolean concreteIn(Function<String, ClassNode> read, Ref ref) {
        ArrayDeque<String> todo = new ArrayDeque<>(List.of(ref.owner));
        Set<String> seen = new HashSet<>();
        while (!todo.isEmpty()) {
            String n = todo.poll();
            if (!seen.add(n)) continue;
            ClassNode c = read.apply(n);
            if (c == null) return false;
            if (c.methods.stream().anyMatch(m -> m.name.equals(ref.name) && m.desc.equals(ref.desc) && (m.access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_STATIC)) == 0)) return true;
            if (c.superName != null) todo.add(c.superName);
            if (c.interfaces != null) todo.addAll(c.interfaces);
        }
        return false;
    }

    /** The class in ref.owner's hierarchy (class chain then interfaces) that declares the member. */
    static String declaring(Function<String, ClassNode> read, Ref ref) {
        ArrayDeque<String> todo = new ArrayDeque<>(List.of(ref.owner));
        Set<String> seen = new HashSet<>();
        while (!todo.isEmpty()) {
            String n = todo.poll();
            if (n == null || !seen.add(n)) continue;
            ClassNode c = read.apply(n);
            if (c == null) return null;
            if (ref.field ? c.fields.stream().anyMatch(f -> f.name.equals(ref.name) && f.desc.equals(ref.desc))
                : c.methods.stream().anyMatch(m -> m.name.equals(ref.name) && m.desc.equals(ref.desc))) return n;
            if (c.superName != null) todo.add(c.superName);
            if (c.interfaces != null) todo.addAll(c.interfaces);
        }
        return null;
    }

    /** Reader with the member in {@code declaring} given new access flags ({@code access} returns -1 to delete it). Fresh nodes per call. */
    static Function<String, ClassNode> mutate(Function<String, ClassNode> base, String declaring, Ref ref, java.util.function.IntUnaryOperator access) {
        return n -> {
            ClassNode c = base.apply(n);
            if (c == null || !n.equals(declaring)) return c;
            ClassNode copy = new ClassNode();
            c.accept(copy);
            if (ref.field) {
                for (Iterator<FieldNode> it = copy.fields.iterator(); it.hasNext(); ) {
                    FieldNode f = it.next();
                    if (f.name.equals(ref.name) && f.desc.equals(ref.desc)) {Integer a = apply(access, f.access); if (a == null) it.remove(); else f.access = a;}
                }
            } else {
                for (Iterator<MethodNode> it = copy.methods.iterator(); it.hasNext(); ) {
                    MethodNode m = it.next();
                    if (m.name.equals(ref.name) && m.desc.equals(ref.desc)) {Integer a = apply(access, m.access); if (a == null) it.remove(); else m.access = a;}
                }
            }
            return copy;
        };
    }

    /** -1 from the operator deletes the member. */
    static Integer apply(java.util.function.IntUnaryOperator op, int access) {
        int a = op.applyAsInt(access);
        return a == -1 ? null : a;
    }
}
