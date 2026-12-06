package io.github.imcinq.puremetal.backend;

import io.github.imcinq.puremetal.ModPlatform;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Optional;
import java.util.function.Function;

/** Headless tests for {@link MetalOffNote}: crash-to-mod mapping, the stored record, and when it is cleared. */
public final class TestMetalOffNote {
    private static void require(final boolean condition, final String message) {
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static String version = "1.0";
    private static boolean present = true;

    public static void main(final String[] args) throws Exception {
        Path temp = Files.createTempDirectory("pm-off-note-test-");
        long now = System.currentTimeMillis();
        Function<String, Optional<ModPlatform.ModMeta>> lookup = id -> {
            if (id.equals("journeymap") && present) {
                return Optional.of(new ModPlatform.ModMeta("journeymap", "JourneyMap", version));
            }
            if (id.equals("puremetal") || id.equals("minecraft")) {
                return Optional.of(new ModPlatform.ModMeta(id, id, "1"));
            }
            return Optional.empty();
        };
        DirectGlCrashAttribution.ModResolver resolver = (cls, method) -> {
            String norm = DirectGlCrashAttribution.normalizeClassName(cls);
            return norm.startsWith("journeymap.client.") ? new DirectGlCrashAttribution.ModRef("journeymap", "JourneyMap") : null;
        };

        // 1. Stack with frames from a mod, Pure Metal and Minecraft: the mod is the culprit.
        Path d1 = Files.createDirectory(temp.resolve("c1"));
        Files.writeString(d1.resolve("hs_err_pid7001.log"), """
            #  SIGSEGV (0xb) at pc=0x0, pid=7001, tid=259
            Java frames:
            j  org.lwjgl.opengl.GL11C.glBindTexture(II)V+12
            j  io.github.imcinq.puremetal.backend.MetalDevice.helper()V+1
            j  journeymap.client.render.MapRenderer.draw()V+9
            j  net.minecraft.client.gui.Gui.render()V+10
            """);
        var a1 = DirectGlCrashAttribution.checkDirectories(List.of(d1), d1.resolve("m.txt"), 7001L, now, resolver);
        require(a1 != null && a1.confirmedMetal() && "journeymap".equals(a1.modId()), "case 1 maps to the mod: " + a1);

        Path store = temp.resolve("config").resolve("puremetal-metal-off.properties");
        require(MetalOffNote.write(store, "crash", a1.modId(), a1.modName(), MetalOffNote.Reason.OPENGL, lookup), "case 1 writes");
        String text = Files.readString(store);
        require(text.contains("modId=journeymap") && text.contains("modName=JourneyMap") && text.contains("reason=opengl"), "stored format: " + text);
        require(!text.contains(System.getProperty("user.home")) && !text.contains("/" + "Users/"), "no home path in the stored file");
        var c1 = MetalOffNote.load(store, lookup, null, false);
        require(c1 != null && "JourneyMap".equals(c1.modName()) && c1.reason() == MetalOffNote.Reason.OPENGL, "case 1 loads: " + c1);
        require(Files.exists(store), "peek keeps a crash record");
        require(MetalOffNote.load(store, lookup, null, false) != null && Files.exists(store), "building the note again does not consume it");
        MetalOffNote.deleteIfUnchanged(store, c1.raw());
        require(!Files.exists(store), "crash record is removed once shown");
        require(MetalOffNote.load(store, lookup, null, false) == null, "nothing left after being shown");

        // Metal running: a crash record is hidden and dropped.
        MetalOffNote.write(store, "crash", "journeymap", "JourneyMap", MetalOffNote.Reason.OPENGL, lookup);
        require(MetalOffNote.load(store, lookup, null, true) == null && !Files.exists(store), "crash record hidden while Metal runs");

        // Another launch's fresh record is not deleted by a stale cleanup.
        MetalOffNote.write(store, "crash", "journeymap", "JourneyMap", MetalOffNote.Reason.OPENGL, lookup);
        byte[] stale = MetalOffNote.load(store, lookup, null, false).raw();
        MetalOffNote.write(store, "preflight", "journeymap", null, MetalOffNote.Reason.INCOMPATIBLE, lookup);
        MetalOffNote.deleteIfUnchanged(store, stale);
        require(Files.exists(store), "changed record survives a stale delete");
        Files.deleteIfExists(store);

        // Stale preflight: the same check no longer fails (conflict gone or different), so the record is dropped.
        MetalOffNote.write(store, "preflight", "journeymap", null, MetalOffNote.Reason.INCOMPATIBLE, lookup);
        require(MetalOffNote.load(store, lookup, null, false) == null && !Files.exists(store), "fixed setup drops the preflight record");

        // 2. Same record, but the mod was updated or removed: dropped.
        MetalOffNote.write(store, "crash", "journeymap", "JourneyMap", MetalOffNote.Reason.OPENGL, lookup);
        version = "2.0";
        require(MetalOffNote.load(store, lookup, null, false) == null && !Files.exists(store), "updated mod drops the record");
        version = "1.0";
        MetalOffNote.write(store, "crash", "journeymap", "JourneyMap", MetalOffNote.Reason.OPENGL, lookup);
        present = false;
        require(MetalOffNote.load(store, lookup, null, false) == null && !Files.exists(store), "removed mod drops the record");
        present = true;

        // 3. Frames only from Minecraft and Pure Metal: no mod, so nothing is recorded.
        Path d3 = Files.createDirectory(temp.resolve("c3"));
        Files.writeString(d3.resolve("hs_err_pid7003.log"), """
            #  SIGSEGV (0xb) at pc=0x0, pid=7003, tid=259
            Java frames:
            j  org.lwjgl.opengl.GL11C.glFinish()V+0
            j  io.github.imcinq.puremetal.backend.MetalDevice.helper()V+1
            j  net.minecraft.client.gui.Gui.render()V+10
            """);
        var a3 = DirectGlCrashAttribution.checkDirectories(List.of(d3), d3.resolve("m.txt"), 7003L, now, resolver);
        require(a3 != null && a3.modId() == null, "case 3 has no mod: " + a3);
        Files.deleteIfExists(store);
        require(!MetalOffNote.write(store, "crash", "puremetal", "Pure Metal", MetalOffNote.Reason.OPENGL, lookup), "never Pure Metal");
        require(!MetalOffNote.write(store, "crash", "minecraft", "Minecraft", MetalOffNote.Reason.OPENGL, lookup), "never Minecraft");
        require(!MetalOffNote.write(store, "crash", "ghostmod", "Ghost", MetalOffNote.Reason.OPENGL, lookup), "unknown mod is not recorded");
        require(!Files.exists(store), "nothing written for rejected culprits");

        // 4. Preflight record stays while the mod is loaded, is not consumed, and is cleared when the conflict is gone.
        MetalOffNote.write(store, "preflight", "journeymap", null, MetalOffNote.Reason.INCOMPATIBLE, lookup);
        var pre = MetalOffNote.load(store, lookup, "journeymap", false);
        require(pre != null && pre.reason() == MetalOffNote.Reason.INCOMPATIBLE && Files.exists(store), "preflight record is kept");
        require(Files.readString(store).contains("reason=incompatible"), "preflight stores reason incompatible");
        require(MetalOffNote.load(store, lookup, "journeymap", false) != null, "preflight record shows again");
        MetalOffNote.clearPreflight(store);
        require(!Files.exists(store), "preflight cleared");
        MetalOffNote.write(store, "crash", "journeymap", "JourneyMap", MetalOffNote.Reason.OPENGL, lookup);
        MetalOffNote.clearPreflight(store);
        require(Files.exists(store), "clearPreflight leaves a crash record");

        // 5. Garbage, path-like and multi-line names.
        Files.writeString(store, "version=1\nsource=crash\nmodId=journeymap\nmodVersion=1.0\nreason=bogus\n");
        require(MetalOffNote.load(store, lookup, null, false) == null, "bad reason is rejected");
        require("id".equals(MetalOffNote.cleanName("/opt/secret/x", "id")), "path-like name falls back to id");
        require("A B".equals(MetalOffNote.cleanName("A\nB", "id")), "newline is flattened");
        require(MetalOffNote.cleanName("x".repeat(200), "id").length() == 64, "name is capped");
        System.out.println("TestMetalOffNote OK");
    }
}
