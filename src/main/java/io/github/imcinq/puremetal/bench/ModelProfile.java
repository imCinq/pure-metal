package io.github.imcinq.puremetal.bench;
import jdk.jfr.*;

/** One record per original render type, not per block entity. */
@Name("puremetal.StaticModels")
@Label("Resident model draw")
@Category({"Pure Metal", "Performance"})
@StackTrace(false)
public final class ModelProfile extends Event {
    public int instances, draws, vertices, templates, dirtyBytes;
    public boolean fallback;
    public static void record(int instances, int vertices, int templates, long result) {
        if (!SubmissionProfile.ENABLED)
            return;
        var event = new ModelProfile();
        event.instances = instances;
        event.vertices = vertices;
        event.templates = templates;
        event.fallback = (result & (1L << 62)) != 0;
        event.draws = (int) (result >>> 32) & 0x3fffffff;
        event.dirtyBytes = (int) result;
        event.commit();
    }
}
