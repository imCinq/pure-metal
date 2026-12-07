package io.github.imcinq.puremetal.scale;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.function.Function;
import org.objectweb.asm.Handle;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.Type;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.FieldInsnNode;
import org.objectweb.asm.tree.FieldNode;
import org.objectweb.asm.tree.InvokeDynamicInsnNode;
import org.objectweb.asm.tree.LabelNode;
import org.objectweb.asm.tree.LdcInsnNode;
import org.objectweb.asm.tree.LocalVariableNode;
import org.objectweb.asm.tree.MethodInsnNode;
import org.objectweb.asm.tree.MethodNode;
import org.objectweb.asm.tree.MultiANewArrayInsnNode;
import org.objectweb.asm.tree.TypeInsnNode;

/**
 * Decides whether the optional Sodium settings note and GitHub card (OptionListWidgetMixin, SodiumNoteWidget, SodiumStarWidget) can run on the installed
 * Sodium, from bytecode only (nothing is loaded). Instead of pinning Sodium's class bytes it checks exactly what that code touches:
 * every Sodium class, method and field our classes reference must resolve with the same static-ness and be accessible, every abstract method our widgets
 * inherit must be implemented, and the locals the mixin captures by slot must be live with the expected types at each injection point.
 * Any doubt is a refusal (the note and card are skipped). ASM only, so it is testable offline (tools/TestSodiumUiShape.java).
 */
public final class SodiumUiShape {
    public static final String LIST = "net/caffeinemc/mods/sodium/client/gui/widgets/OptionListWidget";
    public static final String PARENT = "net/caffeinemc/mods/sodium/client/gui/widgets/AbstractParentWidget";
    static final String SCROLLABLE = "net/caffeinemc/mods/sodium/client/gui/options/control/AbstractScrollable";
    static final String MOD_OPTIONS = "Lnet/caffeinemc/mods/sodium/client/config/structure/ModOptions;";
    static final String PAGE = "Lnet/caffeinemc/mods/sodium/client/config/structure/Page;";
    static final String ADD_CHILD = "(Lnet/minecraft/client/gui/components/events/GuiEventListener;)Lnet/minecraft/client/gui/components/events/GuiEventListener;";
    static final String RENDER_ALL_PAGES = "(Lnet/minecraft/client/gui/screens/Screen;III)I";
    /** Our classes that run against Sodium's settings UI (nested classes are found from their InnerClasses attribute). */
    public static final List<String> OURS = List.of(
        "io/github/imcinq/puremetal/mixin/ui/sodium/OptionListWidgetMixin",
        "io/github/imcinq/puremetal/scale/SodiumNoteWidget",
        "io/github/imcinq/puremetal/scale/SodiumStarWidget",
        "io/github/imcinq/puremetal/scale/ShaderStyleUi");
    private static final String SODIUM = "net/caffeinemc/";

    private SodiumUiShape() {}

    /**
     * Null when supported, otherwise the reason. {@code read} returns the class node (with code, LVT kept) for an internal name, or null when absent;
     * it must serve Sodium, Minecraft, JDK and Pure Metal classes.
     */
    public static String refusal(Function<String, ClassNode> read) {
        try {
            ClassNode list = read.apply(LIST), parent = read.apply(PARENT);
            if (list == null || parent == null) return "settings widget classes missing";
            if (!declaresField(list, "entryHeight", "I", false)) return "OptionListWidget.entryHeight changed";
            if (!declaresMethod(parent, "addRenderableChild", ADD_CHILD, false)) return "AbstractParentWidget.addRenderableChild changed";
            if (!subclassOf(read, LIST, PARENT)) return "OptionListWidget no longer extends AbstractParentWidget";
            ClassNode scrollable = read.apply(SCROLLABLE);
            if (scrollable == null || !subclassOf(read, LIST, SCROLLABLE)
                || !declaresField(scrollable, "scrollbar", "Lnet/caffeinemc/mods/sodium/client/gui/widgets/ScrollbarWidget;", false)) return "AbstractScrollable.scrollbar changed";
            String locals = renderAllPagesLocals(list);
            if (locals != null) return locals;
            Set<String> ours = new HashSet<>();
            ArrayDeque<String> queue = new ArrayDeque<>(OURS);
            while (!queue.isEmpty()) {
                String name = queue.poll();
                if (!ours.add(name)) continue;
                ClassNode node = read.apply(name);
                if (node == null) return "missing Pure Metal class " + name;
                if (node.innerClasses != null) for (var inner : node.innerClasses) if (inner.name.startsWith(name + "$")) queue.add(inner.name);
                String link = links(read, node);
                if (link != null) return link;
            }
            return null;
        } catch (RuntimeException | LinkageError failed) {
            return "check failed: " + failed;
        }
    }

    /** The mixin captures renderAllPages locals by slot: 5 = int offset and 7 = ModOptions after the first addRenderableChild call, plus 12 = Page at each new SectionInfo. */
    static String renderAllPagesLocals(ClassNode list) {
        MethodNode method = null;
        for (MethodNode m : list.methods) if ("renderAllPages".equals(m.name) && RENDER_ALL_PAGES.equals(m.desc)) method = m;
        if (method == null || method.instructions == null || method.localVariables == null) return "renderAllPages changed";
        AbstractInsnNode firstAdd = null;
        int sections = 0;
        for (AbstractInsnNode insn : method.instructions) {
            if (firstAdd == null && insn instanceof MethodInsnNode call && LIST.equals(call.owner) && "addRenderableChild".equals(call.name) && ADD_CHILD.equals(call.desc)) firstAdd = insn;
            if (insn instanceof TypeInsnNode type && insn.getOpcode() == Opcodes.NEW && (LIST + "$SectionInfo").equals(type.desc)) {
                sections++;
                if (!live(method, insn, 5, "I") || !live(method, insn, 7, MOD_OPTIONS) || !live(method, insn, 12, PAGE)) return "renderAllPages locals changed at SectionInfo";
            }
        }
        if (firstAdd == null || sections == 0) return "renderAllPages injection points changed";
        // Shift.AFTER: the handler runs right after the call returns.
        AbstractInsnNode after = firstAdd.getNext();
        if (after == null || !live(method, after, 5, "I") || !live(method, after, 7, MOD_OPTIONS)) return "renderAllPages locals changed at addRenderableChild";
        return null;
    }

    /** True when exactly one LVT entry for {@code slot} covers {@code at} and it has {@code desc}. */
    static boolean live(MethodNode method, AbstractInsnNode at, int slot, String desc) {
        int index = method.instructions.indexOf(at);
        LocalVariableNode found = null;
        int covering = 0;
        for (LocalVariableNode v : method.localVariables) {
            if (v.index != slot) continue;
            if (method.instructions.indexOf(v.start) <= index && index < method.instructions.indexOf(v.end)) {covering++; found = v;}
        }
        return covering == 1 && desc.equals(found.desc);
    }

    /** Every Sodium reference in {@code node} resolves. */
    private static String links(Function<String, ClassNode> read, ClassNode node) {
        // Mixin code runs as its target class, which decides protected access.
        String as = node.name.equals(OURS.get(0)) ? LIST : node.name;
        // Loading our class loads its whole hierarchy.
        if (hierarchy(read, node.name).contains(null)) return "missing class in the hierarchy of " + node.name;
        if (isSodium(node.superName) || anySodium(node.interfaces)) {
            String abstracts = unimplemented(read, node);
            if (abstracts != null) return node.name + " does not implement " + abstracts;
        }
        for (FieldNode f : node.fields) {
            if (missing(read, Type.getType(f.desc))) return "missing class " + f.desc;
        }
        for (MethodNode m : node.methods) {
            for (Type t : Type.getArgumentTypes(m.desc)) if (missing(read, t)) return "missing class " + t;
            if (missing(read, Type.getReturnType(m.desc))) return "missing class " + Type.getReturnType(m.desc);
            if (m.instructions == null) continue;
            for (AbstractInsnNode insn : m.instructions) {
                String bad = null;
                if (insn instanceof MethodInsnNode call && isSodium(call.owner)) bad = method(read, as, call.owner, call.name, call.desc, call.getOpcode() == Opcodes.INVOKESTATIC);
                else if (insn instanceof FieldInsnNode field && isSodium(field.owner))
                    bad = field(read, as, field.owner, field.name, field.desc, field.getOpcode() == Opcodes.GETSTATIC || field.getOpcode() == Opcodes.PUTSTATIC);
                else if (insn instanceof TypeInsnNode type && missing(read, Type.getObjectType(type.desc))) bad = "missing class " + type.desc;
                else if (insn instanceof MultiANewArrayInsnNode array && missing(read, Type.getType(array.desc))) bad = "missing class " + array.desc;
                else if (insn instanceof LdcInsnNode ldc && ldc.cst instanceof Type t && missing(read, t)) bad = "missing class " + t;
                else if (insn instanceof InvokeDynamicInsnNode indy) {
                    for (Object arg : indy.bsmArgs) if (arg instanceof Handle h && isSodium(h.getOwner())) {
                        boolean isField = h.getTag() <= Opcodes.H_PUTSTATIC;
                        bad = isField ? field(read, as, h.getOwner(), h.getName(), h.getDesc(), h.getTag() == Opcodes.H_GETSTATIC || h.getTag() == Opcodes.H_PUTSTATIC)
                            : method(read, as, h.getOwner(), h.getName(), h.getDesc(), h.getTag() == Opcodes.H_INVOKESTATIC);
                        if (bad != null) break;
                    }
                }
                if (bad != null) return node.name + "." + m.name + ": " + bad;
            }
        }
        return null;
    }

    /** Resolves a method like the JVM (class chain, then interfaces); null when found with the right static-ness and not private. */
    private static String method(Function<String, ClassNode> read, String as, String owner, String name, String desc, boolean isStatic) {
        String array = arrayOwner(read, owner);
        if (array != null) return array;
        if (owner.startsWith("[")) return null;
        List<ClassNode> chain = hierarchy(read, owner);
        // Loading the owner needs its whole hierarchy, even when the member is found early.
        if (chain.contains(null)) return "missing class in the hierarchy of " + owner;
        for (ClassNode c : chain) {
            for (MethodNode m : c.methods) {
                if (!name.equals(m.name) || !desc.equals(m.desc)) continue;
                if (((m.access & Opcodes.ACC_STATIC) != 0) != isStatic) return owner + "." + name + desc + " changed static-ness";
                // An abstract match on a concrete owner must have a body somewhere in its hierarchy, or the call fails with AbstractMethodError.
                if ((m.access & Opcodes.ACC_ABSTRACT) != 0 && (chain.get(0).access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_INTERFACE)) == 0
                    && !concrete(chain, name, desc)) return owner + "." + name + desc + " has no implementation";
                return access(read, as, c.name, m.access, owner + "." + name + desc);
            }
        }
        return "missing method " + owner + "." + name + desc;
    }

    private static String field(Function<String, ClassNode> read, String as, String owner, String name, String desc, boolean isStatic) {
        List<ClassNode> chain = hierarchy(read, owner);
        if (chain.contains(null)) return "missing class in the hierarchy of " + owner;
        for (ClassNode c : chain) {
            for (FieldNode f : c.fields) {
                if (!name.equals(f.name) || !desc.equals(f.desc)) continue;
                if (((f.access & Opcodes.ACC_STATIC) != 0) != isStatic) return owner + "." + name + " changed static-ness";
                return access(read, as, c.name, f.access, owner + "." + name);
            }
        }
        return "missing field " + owner + "." + name + ":" + desc;
    }

    private static boolean concrete(List<ClassNode> chain, String name, String desc) {
        for (ClassNode c : chain) for (MethodNode m : c.methods) {
            if (name.equals(m.name) && desc.equals(m.desc) && (m.access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_STATIC)) == 0) return true;
        }
        return false;
    }

    /** Our code (in other packages) may use public members, and protected ones only from a subclass of the declaring class. */
    private static String access(Function<String, ClassNode> read, String as, String declaring, int access, String member) {
        if ((access & Opcodes.ACC_PUBLIC) != 0) return null;
        if ((access & Opcodes.ACC_PROTECTED) != 0 && subclassOf(read, as, declaring)) return null;
        return member + " is not accessible";
    }

    /** Abstract methods inherited by {@code node} without a concrete implementation anywhere in its chain (or an interface default). */
    private static String unimplemented(Function<String, ClassNode> read, ClassNode node) {
        if ((node.access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_INTERFACE)) != 0) return null;
        List<ClassNode> all = hierarchy(read, node.name);
        Set<String> concrete = new HashSet<>();
        for (ClassNode c : all) {
            if (c == null) return "(missing class in its hierarchy)";
            for (MethodNode m : c.methods) if ((m.access & Opcodes.ACC_ABSTRACT) == 0) concrete.add(m.name + m.desc);
        }
        for (ClassNode c : all) for (MethodNode m : c.methods) {
            if ((m.access & Opcodes.ACC_ABSTRACT) != 0 && (m.access & Opcodes.ACC_STATIC) == 0 && !concrete.contains(m.name + m.desc)) return m.name + m.desc;
        }
        return null;
    }

    /** The class, its superclasses, then all their interfaces (breadth first). A null element means a class could not be read. */
    private static List<ClassNode> hierarchy(Function<String, ClassNode> read, String name) {
        List<ClassNode> out = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        ArrayDeque<String> interfaces = new ArrayDeque<>();
        for (String c = name; c != null; ) {
            ClassNode node = read.apply(c);
            out.add(node);
            if (node == null) return out;
            seen.add(c);
            if (node.interfaces != null) interfaces.addAll(node.interfaces);
            c = node.superName;
        }
        while (!interfaces.isEmpty()) {
            String i = interfaces.poll();
            if (!seen.add(i)) continue;
            ClassNode node = read.apply(i);
            out.add(node);
            if (node == null) return out;
            if (node.interfaces != null) interfaces.addAll(node.interfaces);
        }
        return out;
    }

    private static boolean subclassOf(Function<String, ClassNode> read, String name, String parent) {
        for (ClassNode c : hierarchy(read, name)) {
            if (c == null) return false;
            if (parent.equals(c.name)) return true;
        }
        return false;
    }

    private static String arrayOwner(Function<String, ClassNode> read, String owner) {
        if (!owner.startsWith("[")) return null;
        return missing(read, Type.getType(owner)) ? "missing class " + owner : null;
    }

    private static boolean missing(Function<String, ClassNode> read, Type type) {
        String t = sodiumType(type.getDescriptor());
        return t != null && hierarchy(read, t).contains(null);
    }

    private static String sodiumType(String desc) {
        Type t = Type.getType(desc);
        while (t.getSort() == Type.ARRAY) t = t.getElementType();
        return t.getSort() == Type.OBJECT && isSodium(t.getInternalName()) ? t.getInternalName() : null;
    }

    private static boolean isSodium(String name) {
        return name != null && name.startsWith(SODIUM);
    }

    private static boolean anySodium(List<String> names) {
        if (names != null) for (String n : names) if (isSodium(n)) return true;
        return false;
    }

    private static boolean declaresField(ClassNode node, String name, String desc, boolean isStatic) {
        for (FieldNode f : node.fields) if (name.equals(f.name) && desc.equals(f.desc)) return ((f.access & Opcodes.ACC_STATIC) != 0) == isStatic;
        return false;
    }

    private static boolean declaresMethod(ClassNode node, String name, String desc, boolean isStatic) {
        for (MethodNode m : node.methods) if (name.equals(m.name) && desc.equals(m.desc)) return ((m.access & Opcodes.ACC_STATIC) != 0) == isStatic;
        return false;
    }
}
