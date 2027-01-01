package io.github.imcinq.puremetal.perf.sodium;

/** On Sodium's section list of a region: which of its sections {@link io.github.imcinq.puremetal.perf.HiddenTerrain} leaves out. */
public interface HiddenSections {
    /** Render thread, once a frame before the batches are filled: takes over a new answer and has the batches filled again if it matters to them. */
    void puremetal$refreshHidden();
}
