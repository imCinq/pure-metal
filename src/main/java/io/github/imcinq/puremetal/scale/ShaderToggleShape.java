package io.github.imcinq.puremetal.scale;

import java.util.function.Function;
import org.objectweb.asm.tree.ClassNode;

/**
 * Decides whether the optional Sodium page mixins (ShaderToggleLive) can run on the installed Sodium: StatefulOption.modifyValue,
 * Option.state, and Config.getOption, resetAllOptionsFromBindings and applyAllOptions must exist with these descriptors. Any doubt is a refusal.
 * ASM only, so it is testable offline (tools/TestShaderToggles.java).
 */
public final class ShaderToggleShape {
    static final String PACKAGE = "net/caffeinemc/mods/sodium/client/config/structure/";
    public static final String OPTION = PACKAGE + "Option";
    static final String STATEFUL = PACKAGE + "StatefulOption";
    public static final String CONFIG = PACKAGE + "Config";

    private ShaderToggleShape() {
    }

    /** Null when the shape matches; otherwise the reason it does not. */
    public static String refusal(final Function<String, ClassNode> reader) {
        ClassNode stateful = reader.apply(STATEFUL);
        if (stateful == null) {
            return "StatefulOption not found";
        }
        if (!OPTION.equals(stateful.superName)) {
            return "StatefulOption no longer extends Option";
        }
        if (!hasMethod(stateful, "modifyValue", "(Ljava/lang/Object;)V")) {
            return "StatefulOption.modifyValue changed";
        }
        ClassNode option = reader.apply(OPTION);
        if (option == null || !hasField(option, "state", "L" + CONFIG + ";")) {
            return "Option.state changed";
        }
        ClassNode config = reader.apply(CONFIG);
        if (config == null) {
            return "Config not found";
        }
        if (!hasMethod(config, "getOption", "(Lnet/minecraft/resources/Identifier;)L" + OPTION + ";")) {
            return "Config.getOption changed";
        }
        if (!hasMethod(config, "resetAllOptionsFromBindings", "()V")) {
            return "Config.resetAllOptionsFromBindings changed";
        }
        if (!hasMethod(config, "applyAllOptions", "()V")) {
            return "Config.applyAllOptions changed";
        }
        return null;
    }

    private static boolean hasMethod(final ClassNode node, final String name, final String desc) {
        return node.methods.stream().anyMatch(m -> name.equals(m.name) && desc.equals(m.desc));
    }

    private static boolean hasField(final ClassNode node, final String name, final String desc) {
        return node.fields.stream().anyMatch(f -> name.equals(f.name) && desc.equals(f.desc));
    }
}
