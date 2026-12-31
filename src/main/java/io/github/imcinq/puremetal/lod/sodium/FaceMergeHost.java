package io.github.imcinq.puremetal.lod.sodium;

/** Implemented by Sodium's BlockRenderer (BlockRendererFacesMixin). */
public interface FaceMergeHost {
    /** The merger of the section being built, or null to store every face as usual. */
    void puremetal$setFaceMerger(SodiumFaceMerger merger);
}
