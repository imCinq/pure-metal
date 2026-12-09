package io.github.imcinq.puremetal.mixin.ui.sodium;

import com.llamalad7.mixinextras.injector.ModifyExpressionValue;
import com.llamalad7.mixinextras.sugar.Local;
import com.llamalad7.mixinextras.sugar.ref.LocalIntRef;
import io.github.imcinq.puremetal.scale.SodiumNoteWidget;
import io.github.imcinq.puremetal.scale.SodiumStarWidget;
import io.github.imcinq.puremetal.scale.GitHubCardDismissal;
import io.github.imcinq.puremetal.scale.ShaderStyleUi;
import java.util.List;
import net.caffeinemc.mods.sodium.client.config.structure.ModOptions;
import net.caffeinemc.mods.sodium.client.config.structure.Option;
import net.caffeinemc.mods.sodium.client.config.structure.Page;
import net.caffeinemc.mods.sodium.client.gui.widgets.OptionListWidget;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * Adds the optional-extras note right under Pure Metal's title row in Sodium's option list (not the search view), and lists the Shaders level only under
 * Shader Style Pure Metal Shaders (its pending value, before Apply; the list rebuilds when it changes).
 */
@Pseudo
@Mixin(value = OptionListWidget.class, remap = false)
public abstract class OptionListWidgetMixin {
    @Shadow private int entryHeight;
    @Unique private boolean puremetal$levelHidden;

    @Inject(
        method = "renderAllPages",
        at = @At(
            value = "INVOKE",
            target = "Lnet/caffeinemc/mods/sodium/client/gui/widgets/OptionListWidget;addRenderableChild(Lnet/minecraft/client/gui/components/events/GuiEventListener;)Lnet/minecraft/client/gui/components/events/GuiEventListener;",
            ordinal = 0,
            shift = At.Shift.AFTER
        ),
        require = 0
    )
    private void puremetal$addNote(
        final net.minecraft.client.gui.screens.Screen screen, final int x, final int y, final int width,
        final CallbackInfoReturnable<Integer> cir,
        @Local(index = 7) final ModOptions mod,
        @Local(index = 5) final LocalIntRef offset
    ) {
        if (!"puremetal".equals(mod.configId())
            || !io.github.imcinq.puremetal.MixinHooks.sodiumUiBridgeReady()
            || !((Object) this instanceof AbstractParentWidgetInvoker parent)) return;
        final SodiumNoteWidget note = SodiumNoteWidget.create((OptionListWidget) (Object) this, x, y + offset.get() + entryHeight, width);
        parent.puremetal$addRenderableChild(note);
        offset.set(offset.get() + note.height());
    }

    @ModifyExpressionValue(method = "renderAllPages",
        at = @At(value = "INVOKE", target = "Lnet/caffeinemc/mods/sodium/client/config/structure/OptionGroup;options()Ljava/util/List;"), require = 0)
    private List<Option> puremetal$hideLevel(final List<Option> options) {
        return ShaderStyleUi.listed(options);
    }

    @Inject(method = "rebuild", at = @At("HEAD"), require = 0)
    private void puremetal$noteLevel(final net.minecraft.client.gui.screens.Screen screen, final CallbackInfo ci) {
        this.puremetal$levelHidden = ShaderStyleUi.levelHidden();
    }

    /** Before drawing (never inside a click, which iterates the children): rebuild once the pending Shader Style changed what is listed. */
    @Inject(method = "extractRenderState", at = @At("HEAD"), require = 0)
    private void puremetal$followStyle(final net.minecraft.client.gui.GuiGraphicsExtractor graphics, final int mouseX, final int mouseY, final float delta,
                                       final CallbackInfo ci) {
        if (ShaderStyleUi.levelHidden() == this.puremetal$levelHidden
            || !(net.minecraft.client.Minecraft.getInstance().gui.screen() instanceof net.minecraft.client.gui.screens.Screen screen)) return;
        OptionListWidget self = (OptionListWidget) (Object) this;
        int scroll = self.getScrollAmount();
        self.rebuild(screen);
        if ((Object) this instanceof AbstractScrollableAccessor scrollable) scrollable.puremetal$scrollbar().scrollTo(scroll);
    }

    @Inject(method = "renderAllPages", at = @At(value = "NEW", target = "net/caffeinemc/mods/sodium/client/gui/widgets/OptionListWidget$SectionInfo"), require = 0)
    private void puremetal$addStarCard(
        final net.minecraft.client.gui.screens.Screen screen, final int x, final int y, final int width,
        final CallbackInfoReturnable<Integer> cir,
        @Local(index = 7) final ModOptions mod,
        @Local(index = 12) final Page page,
        @Local(index = 5) final LocalIntRef offset
    ) {
        if (!"puremetal".equals(mod.configId()) || GitHubCardDismissal.hidden() || mod.pages().get(mod.pages().size() - 1) != page
            || !io.github.imcinq.puremetal.MixinHooks.sodiumUiBridgeReady()
            || !((Object) this instanceof AbstractParentWidgetInvoker parent)) return;
        final SodiumStarWidget card = SodiumStarWidget.create((OptionListWidget) (Object) this, screen, x, y + offset.get() + 4, width, mod.theme());
        parent.puremetal$addRenderableChild(card.closeButton());
        parent.puremetal$addRenderableChild(card);
        offset.set(offset.get() + card.getHeight() + 4);
    }
}
