package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.backend.MetalOffNote;
import io.github.imcinq.puremetal.backend.PureMetalBackend;
import net.minecraft.ChatFormatting;
import net.minecraft.network.chat.Component;

/** The "Metal turned off last launch" line shown at the top of both Pure Metal settings screens. */
public final class MetalOffNoteText {
    private MetalOffNoteText() {
    }

    /** The settings note, with the Metal-off line above it when a mod made Metal turn off. Never throws. */
    public static Component withMetalOff(final Component note) {
        try {
            MetalOffNote.Culprit culprit = MetalOffNote.current(PureMetalBackend::currentConflictId, PureMetalBackend::metalRunning);
            if (culprit == null) {
                return note;
            }
            boolean opengl = culprit.reason() == MetalOffNote.Reason.OPENGL;
            // A crash record is about the last launch; an incompatible mod blocks Metal on this launch.
            Component line = (opengl
                ? Lang.text("puremetal.metalOff.note", culprit.modName(), Lang.text("puremetal.metalOff.reason.opengl"),
                    Lang.text("puremetal.metalOff.action.opengl"))
                : Lang.text("puremetal.metalOff.noteNow", culprit.modName(), Lang.text("puremetal.metalOff.action.incompatible")))
                .copy().withStyle(ChatFormatting.YELLOW);
            return Component.empty().append(line).append(Component.literal("\n")).append(note);
        } catch (Throwable t) {
            return note;
        }
    }
}
