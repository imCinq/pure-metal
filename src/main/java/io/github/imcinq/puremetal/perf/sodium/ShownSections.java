package io.github.imcinq.puremetal.perf.sodium;

import net.caffeinemc.mods.sodium.client.util.iterator.ByteIterator;

/** The sections of a region without the hidden ones, in the same order. */
public final class ShownSections implements ByteIterator {
    private final ByteIterator all;
    private final long[] hidden;
    private int next;

    public ShownSections(ByteIterator all, long[] hidden) {
        this.all = all;
        this.hidden = hidden;
        this.advance();
    }

    private void advance() {
        while (this.all.hasNext()) {
            int i = this.all.nextByteAsInt();
            if ((this.hidden[i >> 6] >>> i & 1L) == 0L) {
                this.next = i;
                return;
            }
        }
        this.next = -1;
    }

    @Override
    public boolean hasNext() {
        return this.next >= 0;
    }

    @Override
    public int nextByteAsInt() {
        int i = this.next;
        this.advance();
        return i;
    }
}
