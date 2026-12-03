package io.github.imcinq.puremetal.backend;

import java.nio.charset.StandardCharsets;
import java.util.function.Function;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.Handle;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.FieldInsnNode;
import org.objectweb.asm.tree.FieldNode;
import org.objectweb.asm.tree.InvokeDynamicInsnNode;
import org.objectweb.asm.tree.LdcInsnNode;
import org.objectweb.asm.tree.MethodInsnNode;
import org.objectweb.asm.tree.MethodNode;

/**
 * Decides whether a Distant Horizons build can run on Pure Metal, from its class bytes (nothing is loaded), instead of pinning release hashes.
 * Pure Metal makes DH's getMcRenderingApi() report VULKAN on the Metal device, so DH takes the same Blaze3D path it uses on Minecraft's own Vulkan
 * backend; that path draws through Minecraft's GPU API, which Pure Metal implements. What must hold for that, and is checked here:
 *   1. the hook target exists: MinecraftRenderWrapper.getMcRenderingApi() returning EDhApiRenderingApi, and EDhApiRenderingApi.VULKAN;
 *   2. DH reads the backend name nowhere else, so the label Pure Metal returns is the only thing DH learns about the backend;
 *   3. DH consults that label (some code outside the wrapper calls getMcRenderingApi), so it decides DH's renderer;
 *   4. DH references no Vulkan-backend internals (classes or reflective names), which do not exist behind the Metal device;
 *   5. DH's AUTO rendering engine resolves to Blaze3D (VersionConstants.getDefaultRenderingEngine() names BLAZE_3D, not OPEN_GL),
 *      so AUTO never picks DH's raw OpenGL engine.
 * Any doubt is a refusal (the game keeps its normal backend). ASM only, so it is testable offline (tools/TestDistantHorizonsShape.java).
 */
public final class DistantHorizonsShape {
    static final String WRAPPER = "com/seibel/distanthorizons/common/wrappers/minecraft/MinecraftRenderWrapper";
    static final String API = "com/seibel/distanthorizons/api/enums/config/EDhApiRenderingApi";
    static final String GET_API = "getMcRenderingApi";
    static final String GET_API_DESC = "()L" + API + ";";
    static final String VERSION_CONSTANTS = "com/seibel/distanthorizons/common/wrappers/VersionConstants";
    static final String ENGINE = "com/seibel/distanthorizons/api/enums/config/EDhApiRenderingEngine";
    static final String DEFAULT_ENGINE = "getDefaultRenderingEngine";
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
            byte[] versionBytes = read.apply(VERSION_CONSTANTS + ".class");
            if (versionBytes == null || !autoIsBlaze(parse(versionBytes))) return "DH's AUTO rendering engine may not be Blaze3D";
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
                if (!contains(bytes, BACKEND_NAME) && !contains(bytes, GET_API_BYTES)) continue;
                ClassNode node = parse(bytes);
                for (MethodNode m : node.methods) {
                    if (m.instructions == null) continue;
                    boolean hook = WRAPPER.equals(node.name) && GET_API.equals(m.name) && GET_API_DESC.equals(m.desc);
                    for (AbstractInsnNode insn : m.instructions) {
                        // The backend name may be read only inside the hooked method: as a call, a method reference or a reflective name.
                        if (!hook && readsBackendName(insn)) return node.name + "." + m.name + " reads the GPU backend name";
                        if (insn instanceof MethodInsnNode call && GET_API.equals(call.name) && GET_API_DESC.equals(call.desc) && !WRAPPER.equals(node.name)) consulted = true;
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

    private static boolean readsBackendName(AbstractInsnNode insn) {
        if (insn instanceof MethodInsnNode call) return "backendName".equals(call.name);
        if (insn instanceof LdcInsnNode ldc) return "backendName".equals(ldc.cst) || (ldc.cst instanceof Handle h && "backendName".equals(h.getName()));
        if (insn instanceof InvokeDynamicInsnNode indy) {
            for (Object arg : indy.bsmArgs) if (arg instanceof Handle h && "backendName".equals(h.getName())) return true;
        }
        return false;
    }

    /** Exactly one getMcRenderingApi (no overloads, so the mixin's target is unambiguous), a non-static method with code. */
    private static boolean hookTarget(ClassNode wrapper) {
        MethodNode found = null;
        for (MethodNode m : wrapper.methods) {
            if (!GET_API.equals(m.name)) continue;
            if (found != null || !GET_API_DESC.equals(m.desc)) return false;
            found = m;
        }
        return found != null && (found.access & (Opcodes.ACC_STATIC | Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) == 0
            && found.instructions != null && found.instructions.size() > 0;
    }

    /** getDefaultRenderingEngine() exists, names BLAZE_3D and never OPEN_GL (AUTO resolves through it). */
    private static boolean autoIsBlaze(ClassNode constants) {
        boolean blaze = false, found = false;
        for (MethodNode m : constants.methods) {
            if (!DEFAULT_ENGINE.equals(m.name) || !("()L" + ENGINE + ";").equals(m.desc) || m.instructions == null) continue;
            found = true;
            for (AbstractInsnNode insn : m.instructions) {
                if (insn instanceof FieldInsnNode f && ENGINE.equals(f.owner)) {
                    if (!"BLAZE_3D".equals(f.name)) return false;
                    blaze = true;
                } else if (insn instanceof MethodInsnNode || insn instanceof InvokeDynamicInsnNode) {
                    return false;
                }
            }
        }
        return found && blaze;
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
