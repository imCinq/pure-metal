package io.github.imcinq.puremetal;

import com.mojang.blaze3d.systems.RenderSystem;
import io.github.imcinq.puremetal.backend.DistantHorizonsExperiment;
import net.minecraft.ChatFormatting;
import net.minecraft.client.Minecraft;
import net.minecraft.network.chat.Component;

/**
 * Why Pure Metal is not rendering, shown in chat each time a world or server is joined. Only keys and plain strings are kept
 * until then, because the reason is recorded during backend selection, before the game's text system is ready.
 */
public final class OffNotice {
    private static volatile String key;
    private static volatile Object[] args;

    private OffNotice() {
    }

    /** Records why Metal is off. The first, most specific cause wins over later generic ones. */
    public static synchronized void set(final String reasonKey, final Object... reasonArgs) {
        if (key == null) {
            key = reasonKey;
            args = reasonArgs;
        }
    }

    /** Records a Metal start failure's message and hands the exception back to be thrown. */
    public static <T extends Exception> T failed(final T error) {
        set("puremetal.chat.off.reason", Redact.home(String.valueOf(error.getMessage())));
        return error;
    }

    /** The reason found by PureMetalBackend's preflight; Distant Horizons gets its own, more precise text. */
    public static void setUnsupported(final String reason) {
        if (reason.startsWith("Distant Horizons")) {
            DistantHorizonsExperiment.Status status = DistantHorizonsExperiment.status();
            String arg = DistantHorizonsExperiment.statusArg();
            set("puremetal.chat.off.dh." + status.name().toLowerCase(java.util.Locale.ROOT), arg == null ? "" : arg);
        } else {
            set("puremetal.chat.off.reason", Redact.home(reason));
        }
    }

    /** Called on the render thread after the login packet; silent while Metal is the active backend. */
    public static void showIfOff() {
        String backend;
        try {
            backend = RenderSystem.getDevice().getDeviceInfo().backendName();
        } catch (RuntimeException e) {
            return;
        }
        if ("Metal".equals(backend)) {
            return;
        }
        String reasonKey = key;
        Object[] reasonArgs = args;
        if (reasonKey == null) {
            reasonKey = "puremetal.chat.off.unknown";
            reasonArgs = new Object[0];
        }
        Component message = Component.empty()
            .append(Lang.text("puremetal.chat.off.title", backend).copy().withStyle(ChatFormatting.RED))
            .append("\n")
            .append(Lang.text(reasonKey, reasonArgs).copy().withStyle(ChatFormatting.YELLOW))
            .append("\n")
            .append(Lang.text("puremetal.chat.off.log").copy().withStyle(ChatFormatting.GRAY));
        Minecraft.getInstance().gui.chatListener().handleSystemMessage(message, false);
    }
}
