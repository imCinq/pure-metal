package io.github.imcinq.puremetal.backend;

/**
 * Native work that runs between the two halves of a split render pass (see {@code MetalRenderPass.segment}). The handles are
 * resolved right before the call: the device, the pass's single color view and its depth view. The work must not record
 * into the render pass and must not write the color or depth attachments.
 */
@FunctionalInterface
public interface SegmentWork {
    /** Returns true when the work ran, false when it skipped (the pass still reopens either way). */
    boolean run(long device, long colorView, long depthView);
}
