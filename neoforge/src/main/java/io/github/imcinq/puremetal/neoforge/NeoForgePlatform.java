package io.github.imcinq.puremetal.neoforge;

import io.github.imcinq.puremetal.ModPlatform;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.Set;
import net.neoforged.fml.loading.FMLLoader;
import net.neoforged.fml.loading.FMLPaths;
import net.neoforged.fml.loading.LoadingModList;
import net.neoforged.fml.loading.ProgramArgs;
import net.neoforged.fml.loading.moddiscovery.ModFileInfo;
import net.neoforged.neoforgespi.language.IModInfo;

/**
 * NeoForge implementation of {@link ModPlatform}. Uses {@link LoadingModList} and {@link FMLPaths} so every
 * lookup works both during early {@code IMixinConfigPlugin} startup and after mod loading finishes.
 */
public final class NeoForgePlatform implements ModPlatform {
    public NeoForgePlatform() {
        // Force linkage check during ModPlatform.Holder.load().
        FMLPaths.GAMEDIR.get();
    }

    private static LoadingModList modList() {
        FMLLoader loader = FMLLoader.getCurrentOrNull();
        return loader != null ? loader.getLoadingModList() : null;
    }

    @Override
    public String loaderName() {
        return "NeoForge";
    }

    @Override
    public Path gameDir() {
        return FMLPaths.GAMEDIR.get();
    }

    @Override
    public Path configDir() {
        return FMLPaths.CONFIGDIR.get();
    }

    @Override
    public boolean isModLoaded(final String modId) {
        LoadingModList list = modList();
        return list != null && list.getModFileById(modId) != null;
    }

    @Override
    public Optional<ModMeta> mod(final String modId) {
        LoadingModList list = modList();
        if (list == null) {
            return Optional.empty();
        }
        ModFileInfo file = list.getModFileById(modId);
        if (file == null) {
            return Optional.empty();
        }
        for (IModInfo info : file.getMods()) {
            if (modId.equals(info.getModId())) {
                return Optional.of(meta(info));
            }
        }
        return Optional.empty();
    }

    @Override
    public Optional<byte[]> readEntry(final String modId, final String entry, final int maxBytes) {
        LoadingModList list = modList();
        if (list == null) {
            return Optional.empty();
        }
        ModFileInfo file = list.getModFileById(modId);
        if (file == null) {
            return Optional.empty();
        }
        String clean = entry.startsWith("/") ? entry.substring(1) : entry;
        try (InputStream in = file.getFile().getContents().openFile(clean)) {
            if (in == null) {
                return Optional.empty();
            }
            byte[] bytes = in.readNBytes(maxBytes + 1);
            return bytes.length <= maxBytes ? Optional.of(bytes) : Optional.empty();
        } catch (IOException | RuntimeException unavailable) {
            return Optional.empty();
        }
    }

    @Override
    public Optional<List<String>> classEntries(final String modId, final int maxEntries) {
        LoadingModList list = modList();
        if (list == null) {
            return Optional.empty();
        }
        ModFileInfo file = list.getModFileById(modId);
        if (file == null) {
            return Optional.empty();
        }
        List<String> out = new ArrayList<>();
        boolean[] over = {false};
        try {
            file.getFile().getContents().visitContent((path, resource) -> {
                String name = path.startsWith("/") ? path.substring(1) : path;
                if (!name.endsWith(".class")) {
                    return;
                }
                if (out.size() >= maxEntries) {
                    over[0] = true;
                    return;
                }
                out.add(name);
            });
        } catch (RuntimeException unavailable) {
            return Optional.empty();
        }
        return over[0] ? Optional.empty() : Optional.of(out);
    }

    @Override
    public Optional<ModMeta> findUniqueModForClass(final String classEntry, final Set<String> ignoreModIds) {
        LoadingModList list = modList();
        if (list == null) {
            return Optional.empty();
        }
        String clean = classEntry.startsWith("/") ? classEntry.substring(1) : classEntry;
        ModMeta unique = null;
        for (ModFileInfo file : list.getModFiles()) {
            boolean found;
            try {
                found = file.getFile().getContents().containsFile(clean);
            } catch (RuntimeException unavailable) {
                found = false;
            }
            if (!found) {
                continue;
            }
            for (IModInfo info : file.getMods()) {
                String id = info.getModId();
                if (ignoreModIds.contains(id)) {
                    continue;
                }
                if (unique != null) {
                    return Optional.empty();
                }
                unique = meta(info);
            }
        }
        return Optional.ofNullable(unique);
    }

    @Override
    public List<String> launchArguments() {
        FMLLoader loader = FMLLoader.getCurrentOrNull();
        ProgramArgs args = loader != null ? loader.getProgramArgs() : null;
        String[] raw = args != null ? args.getArguments() : null;
        return raw != null && raw.length > 0 ? List.of(raw) : List.of();
    }

    private static ModMeta meta(final IModInfo info) {
        return new ModMeta(info.getModId(), info.getDisplayName(), info.getVersion().toString());
    }
}
