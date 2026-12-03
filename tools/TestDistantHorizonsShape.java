import io.github.imcinq.puremetal.backend.DistantHorizonsShape;

import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.*;
import java.util.function.Function;
import java.util.function.UnaryOperator;
import java.util.zip.ZipFile;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.Handle;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.*;

/**
 * Offline test of DistantHorizonsShape (gates Pure Metal's DH support on any DH version).
 * Every given official DH jar must be accepted; tampering with each thing Pure Metal relies on must be refused; unrelated changes stay accepted.
 * Usage (after ./gradlew compileJava): java -cp build/classes/java/main:ASM_JARS tools/TestDistantHorizonsShape.java DH_JAR...
 */
public final class TestDistantHorizonsShape {
    static int passed, failed;
    static final String WRAPPER = "com/seibel/distanthorizons/common/wrappers/minecraft/MinecraftRenderWrapper.class";
    static final String API = "com/seibel/distanthorizons/api/enums/config/EDhApiRenderingApi.class";
    static final String SETUP = "com/seibel/distanthorizons/common/wrappers/DependencySetup.class";

    record Jar(List<String> classes, Map<String, byte[]> bytes) {
        Jar with(String entry, UnaryOperator<ClassNode> edit) {
            Map<String, byte[]> copy = new HashMap<>(bytes);
            ClassNode node = new ClassNode();
            new ClassReader(bytes.get(entry)).accept(node, 0);
            node = edit.apply(node);
            if (node == null) {copy.remove(entry); return new Jar(classes, copy);}
            ClassWriter w = new ClassWriter(0);
            node.accept(w);
            copy.put(entry, w.toByteArray());
            return new Jar(classes, copy);
        }
        Jar plus(String entry, byte[] b) {
            Map<String, byte[]> copy = new HashMap<>(bytes);
            copy.put(entry, b);
            List<String> list = new ArrayList<>(classes);
            list.add(entry);
            return new Jar(list, copy);
        }
        String refusal() {return DistantHorizonsShape.refusal(classes, bytes::get);}
    }

    static Jar load(String path) throws Exception {
        List<String> classes = new ArrayList<>();
        Map<String, byte[]> bytes = new HashMap<>();
        try (ZipFile z = new ZipFile(path)) {
            for (var e : Collections.list(z.entries())) {
                if (!e.getName().endsWith(".class")) continue;
                try (var in = z.getInputStream(e)) {bytes.put(e.getName(), in.readAllBytes());}
                classes.add(e.getName());
            }
        }
        return new Jar(classes, bytes);
    }

    static void expect(String name, boolean accept, Jar jar) {
        String refusal;
        try {refusal = jar.refusal();} catch (Throwable crash) {refusal = null; failed++; System.out.println("FAIL " + name + " crashed: " + crash); return;}
        boolean ok = accept == (refusal == null);
        if (ok) passed++; else failed++;
        System.out.println((ok ? "PASS " : "FAIL ") + name + " -> " + (refusal == null ? "accepted" : "refused: " + refusal));
    }

    static MethodNode method(ClassNode c, String name) {
        for (MethodNode m : c.methods) if (m.name.equals(name)) return m;
        throw new IllegalStateException(name);
    }

    /** A class whose only content is a method calling the given owner/name/desc, or holding the given string constant. */
    static byte[] probe(String name, String owner, String method, String desc, String ldc) {
        ClassNode c = new ClassNode();
        c.version = Opcodes.V21; c.access = Opcodes.ACC_PUBLIC; c.name = name; c.superName = "java/lang/Object";
        MethodNode m = new MethodNode(Opcodes.ACC_PUBLIC | Opcodes.ACC_STATIC, "probe", "()V", null, null);
        if (owner != null) {m.instructions.add(new InsnNode(Opcodes.ACONST_NULL)); m.instructions.add(new MethodInsnNode(Opcodes.INVOKEVIRTUAL, owner, method, desc)); m.instructions.add(new InsnNode(Opcodes.POP));}
        if (ldc != null) {m.instructions.add(new LdcInsnNode(ldc)); m.instructions.add(new InsnNode(Opcodes.POP));}
        m.instructions.add(new InsnNode(Opcodes.RETURN));
        m.maxStack = 2; m.maxLocals = 0;
        c.methods.add(m);
        ClassWriter w = new ClassWriter(0);
        c.accept(w);
        return w.toByteArray();
    }

    static byte[] fieldProbe() {
        ClassNode c = new ClassNode();
        c.version = Opcodes.V21; c.access = Opcodes.ACC_PUBLIC; c.name = "com/seibel/distanthorizons/Field"; c.superName = "java/lang/Object";
        c.fields.add(new FieldNode(Opcodes.ACC_PUBLIC, "backendName", "Ljava/lang/String;", null, null));
        ClassWriter w = new ClassWriter(0);
        c.accept(w);
        return w.toByteArray();
    }

    public static void main(String[] args) throws Exception {
        for (int j = 0; j < args.length; j++) {
            Jar jar = load(args[j]);
            String tag = Path.of(args[j]).getFileName().toString();
            expect(tag + " official", true, jar);
            if (j != 0) continue;
            String dev = "com/mojang/renderpearl/api/device/DeviceInfo";
            String apiDesc = "()Lcom/seibel/distanthorizons/api/enums/config/EDhApiRenderingApi;";
            // Rule 1: the hook target.
            expect("getMcRenderingApi removed", false, jar.with(WRAPPER, c -> {c.methods.removeIf(m -> m.name.equals("getMcRenderingApi")); return c;}));
            expect("getMcRenderingApi renamed", false, jar.with(WRAPPER, c -> {method(c, "getMcRenderingApi").name = "getRenderingApi"; return c;}));
            expect("getMcRenderingApi returns another type", false, jar.with(WRAPPER, c -> {method(c, "getMcRenderingApi").desc = "()Ljava/lang/Object;"; return c;}));
            expect("getMcRenderingApi made static", false, jar.with(WRAPPER, c -> {method(c, "getMcRenderingApi").access |= Opcodes.ACC_STATIC; return c;}));
            expect("MinecraftRenderWrapper missing", false, jar.with(WRAPPER, c -> null));
            expect("VULKAN constant removed", false, jar.with(API, c -> {c.fields.removeIf(f -> f.name.equals("VULKAN")); return c;}));
            expect("VULKAN no longer static", false, jar.with(API, c -> {c.fields.stream().filter(f -> f.name.equals("VULKAN")).forEach(f -> f.access &= ~Opcodes.ACC_STATIC); return c;}));
            expect("EDhApiRenderingApi missing", false, jar.with(API, c -> null));
            // Rule 2: the backend name is read only inside getMcRenderingApi.
            expect("backend name read in another class", false, jar.plus("com/seibel/distanthorizons/Probe.class", probe("com/seibel/distanthorizons/Probe", dev, "backendName", "()Ljava/lang/String;", null)));
            expect("backend name read reflectively", false, jar.plus("com/seibel/distanthorizons/Probe.class", probe("com/seibel/distanthorizons/Probe", null, null, null, "backendName")));
            expect("backend name read in another wrapper method", false, jar.with(WRAPPER, c -> {
                MethodNode m = new MethodNode(Opcodes.ACC_PUBLIC, "isVulkan", "()V", null, null);
                m.instructions.add(new InsnNode(Opcodes.ACONST_NULL));
                m.instructions.add(new MethodInsnNode(Opcodes.INVOKEVIRTUAL, dev, "backendName", "()Ljava/lang/String;"));
                m.instructions.add(new InsnNode(Opcodes.POP));
                m.instructions.add(new InsnNode(Opcodes.RETURN));
                m.maxStack = 1; m.maxLocals = 1;
                c.methods.add(m);
                return c;
            }));
            // Rule 3: DH consults the label (DependencySetup and the Blaze definition call it in the official builds).
            UnaryOperator<ClassNode> dropCalls = c -> {
                for (MethodNode m : c.methods) if (m.instructions != null) for (AbstractInsnNode i : m.instructions.toArray())
                    if (i instanceof MethodInsnNode call && call.name.equals("getMcRenderingApi")) call.name = "unrelatedApi";
                return c;
            };
            Jar noCallers = jar;
            for (String e : jar.classes()) {
                if (e.equals(WRAPPER)) continue;
                byte[] b = jar.bytes().get(e);
                if (new String(b, StandardCharsets.ISO_8859_1).contains("getMcRenderingApi")) noCallers = noCallers.with(e, dropCalls);
            }
            expect("nothing consults getMcRenderingApi", false, noCallers);
            // Rule 4: no Vulkan-backend internals.
            expect("Vulkan backend class referenced", false, jar.plus("com/seibel/distanthorizons/Probe.class", probe("com/seibel/distanthorizons/Probe", "com/mojang/renderpearl/backend/vulkan/VulkanTexture", "handle", "()J", null)));
            expect("LWJGL Vulkan referenced", false, jar.plus("com/seibel/distanthorizons/Probe.class", probe("com/seibel/distanthorizons/Probe", "org/lwjgl/vulkan/VK10", "vkDeviceWaitIdle", "()I", null)));
            expect("Vulkan backend named reflectively", false, jar.plus("com/seibel/distanthorizons/Probe.class", probe("com/seibel/distanthorizons/Probe", null, null, null, "com.mojang.renderpearl.backend.vulkan.VulkanDevice")));
            expect("Vulkan referenced from a bundled library", false, jar.plus("DistantHorizons/libraries/x/Probe.class", probe("DistantHorizons/libraries/x/Probe", "org/lwjgl/vulkan/VK10", "vkDeviceWaitIdle", "()I", null)));
            {
                String r = DistantHorizonsShape.refusal(jar.classes(), e -> e.equals(SETUP) ? null : jar.bytes().get(e));
                boolean ok = r != null;
                if (ok) passed++; else failed++;
                System.out.println((ok ? "PASS " : "FAIL ") + "unreadable class -> " + (r == null ? "accepted" : "refused: " + r));
            }
            expect("corrupt class bytes", false, jar.plus("com/seibel/distanthorizons/Bad.class", new byte[] {(byte) 0xCA, (byte) 0xFE, 0, 0}));
            // Review fixes: overloads, AUTO engine, method references and reflective names inside the wrapper.
            String vc = "com/seibel/distanthorizons/common/wrappers/VersionConstants.class";
            String engine = "com/seibel/distanthorizons/api/enums/config/EDhApiRenderingEngine";
            expect("getMcRenderingApi overload added", false, jar.with(WRAPPER, c -> {
                MethodNode m = new MethodNode(Opcodes.ACC_PUBLIC, "getMcRenderingApi", "(Z)V", null, null);
                m.instructions.add(new InsnNode(Opcodes.RETURN)); m.maxStack = 0; m.maxLocals = 2;
                c.methods.add(0, m); return c;}));
            expect("AUTO engine defaults to OpenGL", false, jar.with(vc, c -> {
                for (AbstractInsnNode i : method(c, "getDefaultRenderingEngine").instructions) if (i instanceof FieldInsnNode f && f.owner.equals(engine)) f.name = "OPEN_GL";
                return c;}));
            expect("AUTO engine decided at runtime", false, jar.with(vc, c -> {
                MethodNode m = method(c, "getDefaultRenderingEngine");
                m.instructions.insert(new InsnNode(Opcodes.POP2));
                m.instructions.insert(new MethodInsnNode(Opcodes.INVOKESTATIC, "java/lang/System", "nanoTime", "()J"));
                m.maxStack = 4; return c;}));
            expect("VersionConstants missing", false, jar.with(vc, c -> null));
            expect("backend name via method reference in the wrapper", false, jar.with(WRAPPER, c -> {
                MethodNode m = new MethodNode(Opcodes.ACC_PUBLIC, "nameRef", "()V", null, null);
                Handle bsm = new Handle(Opcodes.H_INVOKESTATIC, "java/lang/invoke/LambdaMetafactory", "metafactory",
                    "(Ljava/lang/invoke/MethodHandles$Lookup;Ljava/lang/String;Ljava/lang/invoke/MethodType;Ljava/lang/invoke/MethodType;Ljava/lang/invoke/MethodHandle;Ljava/lang/invoke/MethodType;)Ljava/lang/invoke/CallSite;", false);
                m.instructions.add(new InvokeDynamicInsnNode("get", "()Ljava/util/function/Function;", bsm,
                    org.objectweb.asm.Type.getType("(Ljava/lang/Object;)Ljava/lang/Object;"),
                    new Handle(Opcodes.H_INVOKEINTERFACE, dev, "backendName", "()Ljava/lang/String;", true),
                    org.objectweb.asm.Type.getType("(L" + dev + ";)Ljava/lang/String;")));
                m.instructions.add(new InsnNode(Opcodes.POP)); m.instructions.add(new InsnNode(Opcodes.RETURN));
                m.maxStack = 1; m.maxLocals = 1; c.methods.add(m); return c;}));
            expect("backend name named reflectively in the wrapper", false, jar.with(WRAPPER, c -> {
                MethodNode m = new MethodNode(Opcodes.ACC_PUBLIC, "nameLdc", "()V", null, null);
                m.instructions.add(new LdcInsnNode("backendName")); m.instructions.add(new InsnNode(Opcodes.POP)); m.instructions.add(new InsnNode(Opcodes.RETURN));
                m.maxStack = 1; m.maxLocals = 1; c.methods.add(m); return c;}));
            expect("log text mentioning backendName", true, jar.plus("com/seibel/distanthorizons/Log.class", probe("com/seibel/distanthorizons/Log", null, null, null, "backendName changed to Vk")));
            expect("field named backendName", true, jar.plus("com/seibel/distanthorizons/Field.class", fieldProbe()));
            // Unrelated changes stay accepted (what a normal DH update looks like).
            expect("unrelated class added", true, jar.plus("com/seibel/distanthorizons/Extra.class", probe("com/seibel/distanthorizons/Extra", "java/lang/Object", "hashCode", "()I", null)));
            expect("unrelated OpenGL use added", true, jar.plus("com/seibel/distanthorizons/Gl.class", probe("com/seibel/distanthorizons/Gl", "org/lwjgl/opengl/GL11C", "glFlush", "()V", null)));
            expect("DependencySetup body changed elsewhere", true, jar.with(SETUP, c -> {c.methods.add(new MethodNode(Opcodes.ACC_PUBLIC | Opcodes.ACC_ABSTRACT, "extra", "()V", null, null)); return c;}));
        }
        System.out.println("TOTAL " + passed + " passed, " + failed + " failed");
        if (failed != 0) System.exit(1);
    }
}
