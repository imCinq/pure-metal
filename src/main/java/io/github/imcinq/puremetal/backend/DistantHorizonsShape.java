package io.github.imcinq.puremetal.backend;

import java.nio.charset.StandardCharsets;
import java.util.function.Function;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.FieldNode;
import org.objectweb.asm.tree.MethodInsnNode;
import org.objectweb.asm.tree.MethodNode;

/**
 * Decides whether a Distant Horizons build can run on Pure Metal, from its class bytes (nothing is loaded), instead of pinning release hashes.
 * Pure Metal makes DH's getMcRenderingApi() report VULKAN on the Metal device, so DH takes the same Blaze3D path it uses on Minecraft's own Vulkan
 * backend; that path draws through Minecraft's GPU API, which Pure Metal implements. What must hold for that, and is checked here:
 *   1. the hook target exists: MinecraftRenderWrapper.getMcRenderingApi() returning EDhApiRenderingApi, and EDhApiRenderingApi.VULKAN;
 *   2. DH reads the backend name nowhere else, so the label Pure Metal returns is the only thing DH learns about the backend;
 *   3. DH consults that label (some code outside the wrapper calls getMcRenderingApi), so it decides DH's renderer;
 *   4. DH references no Vulkan-backend internals (classes or reflective names), which do not exist behind the Metal device.
 * Any doubt is a refusal (the game keeps its normal backend). ASM only, so it is testable offline (tools/TestDistantHorizonsShape.java).
 */
public final class DistantHorizonsShape {
    static final String WRAPPER = "com/seibel/distanthorizons/common/wrappers/minecraft/MinecraftRenderWrapper";
    static final String API = "com/seibel/distanthorizons/api/enums/config/EDhApiRenderingApi";
    static final String GET_API = "getMcRenderingApi";
    static final String GET_API_DESC = "()L" + API + ";";
    /** Vulkan-backend internals, as class names and as reflective (dotted) names. */
    private static final String[] VULKAN = {
        "com/mojang/renderpearl/backend/vulkan", "com.mojang.renderpearl.backend.vulkan",
        "com/mojang/blaze3d/vulkan", "com.mojang.blaze3d.vulkan",
        "org/lwjgl/vulkan", "org.lwjgl.vulkan"};
    private static final byte[][] VULKAN_BYTES = new byte[VULKAN.length][];
    private static final byte[] BACKEND_NAME = "backendName".getBytes(StandardCharsets.UTF_8);
    private static final byte[] GET_API_BYTES = GET_API.getBytes(StandardCharsets.UTF_8);
    static {
        for (int i = 0; i < VULKAN.length; i++) VULKAN_BYTES[i] = VULKAN[i].getBytes(StandardCharsets.UTF_8);
    }

    private DistantHorizonsShape() {}

    /**
     * Null when supported, otherwise the reason. {@code classes}: every class entry of the DH mod ("a/b/C.class"); {@code read}: its bytes, or null.
     * Only classes whose bytes mention a checked name are parsed, so a full scan stays fast.
     */
    public static String refusal(Iterable<String> classes, Function<String, byte[]> read) {
        try {
            byte[] wrapperBytes = read.apply(WRAPPER + ".class"), apiBytes = read.apply(API + ".class");
            if (wrapperBytes == null || apiBytes == null) return "MinecraftRenderWrapper or EDhApiRenderingApi is missing";
            if (!hookTarget(parse(wrapperBytes))) return "getMcRenderingApi() changed";
            if (!vulkanConstant(parse(apiBytes))) return "EDhApiRenderingApi.VULKAN changed";
            int scanned = 0;
            boolean consulted = false;
            for (String entry : classes) {
                if (!entry.endsWith(".class")) continue;
                if (++scanned > 50_000) return "too many classes";
                byte[] bytes = read.apply(entry);
                if (bytes == null) return "unreadable class " + entry;
                // Names are searched in the raw constant pool, so every class must at least be a class file.
                if (bytes.length < 10 || (bytes[0] & 0xff) != 0xCA || (bytes[1] & 0xff) != 0xFE || (bytes[2] & 0xff) != 0xBA || (bytes[3] & 0xff) != 0xBE) return "not a class file: " + entry;
                for (int i = 0; i < VULKAN.length; i++) if (contains(bytes, VULKAN_BYTES[i])) return entry + " references Vulkan-backend internals (" + VULKAN[i] + ")";
                boolean backend = contains(bytes, BACKEND_NAME), api = contains(bytes, GET_API_BYTES);
                if (!backend && !api) continue;
                // Outside the wrapper, any mention of the backend name (a call or a reflective string) is refused.
                if (backend && !entry.equals(WRAPPER + ".class")) return entry + " reads the GPU backend name";
                ClassNode node = parse(bytes);
                for (MethodNode m : node.methods) {
                    if (m.instructions == null) continue;
                    for (AbstractInsnNode insn : m.instructions) {
                        if (!(insn instanceof MethodInsnNode call)) continue;
                        if ("backendName".equals(call.name) && !(WRAPPER.equals(node.name) && GET_API.equals(m.name) && GET_API_DESC.equals(m.desc)))
                            return node.name + "." + m.name + " reads the GPU backend name";
                        if (GET_API.equals(call.name) && GET_API_DESC.equals(call.desc) && !WRAPPER.equals(node.name)) consulted = true;
                    }
                }
            }
            if (!consulted) return "nothing in DH consults getMcRenderingApi()";
            return null;
        } catch (RuntimeException | LinkageError failed) {
            return "check failed: " + failed;
        }
    }

    static ClassNode parse(byte[] bytes) {
        ClassNode node = new ClassNode();
        new ClassReader(bytes).accept(node, ClassReader.SKIP_FRAMES);
        return node;
    }

    private static boolean hookTarget(ClassNode wrapper) {
        for (MethodNode m : wrapper.methods) {
            if (GET_API.equals(m.name) && GET_API_DESC.equals(m.desc)) {
                return (m.access & (Opcodes.ACC_STATIC | Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) == 0 && m.instructions != null && m.instructions.size() > 0;
            }
        }
        return false;
    }

    private static boolean vulkanConstant(ClassNode api) {
        if ((api.access & Opcodes.ACC_ENUM) == 0) return false;
        for (FieldNode f : api.fields) {
            if ("VULKAN".equals(f.name)) {
                int need = Opcodes.ACC_PUBLIC | Opcodes.ACC_STATIC | Opcodes.ACC_FINAL | Opcodes.ACC_ENUM;
                return (f.access & need) == need && ("L" + API + ";").equals(f.desc);
            }
        }
        return false;
    }

    static boolean contains(byte[] haystack, byte[] needle) {
        outer:
        for (int i = 0, last = haystack.length - needle.length; i <= last; i++) {
            if (haystack[i] != needle[0]) continue;
            for (int j = 1; j < needle.length; j++) if (haystack[i + j] != needle[j]) continue outer;
            return true;
        }
        return false;
    }
}
