package io.github.imcinq.puremetal.perf;

/**
 * Headless matrix checks for {@link FramePacing#pacingIntervalNs(long, int)} and
 * {@link FramePacing#expectedIntervalNs(long, int)} across common macOS display refresh rates and FPS caps.
 */
public final class TestFramePacing {
    private static void requireEq(final long actual, final long expected, final String label) {
        if (actual != expected) {
            throw new AssertionError(label + ": expected " + expected + ", got " + actual);
        }
    }

    private static void checkCase(final String rateName, final long refreshNs, final int cap,
                                  final int paceMult, final int expectedMult) {
        long actualPace = FramePacing.pacingIntervalNs(refreshNs, cap);
        long actualExpected = FramePacing.expectedIntervalNs(refreshNs, cap);
        requireEq(actualPace, paceMult * refreshNs, rateName + " cap=" + cap + " pacingIntervalNs");
        requireEq(actualExpected, expectedMult * refreshNs, rateName + " cap=" + cap + " expectedIntervalNs");
    }

    public static void main(final String[] args) {
        final long r60 = Math.round(1.0e9 / 60.0);
        final long r59_94 = Math.round(1.0e9 / 59.94);
        final long r120 = Math.round(1.0e9 / 120.0);
        final long r119_88 = Math.round(1.0e9 / 119.88);
        final long r144 = Math.round(1.0e9 / 144.0);
        final long r240 = Math.round(1.0e9 / 240.0);

        // Unknown display refresh rate (0) must yield 0 for every cap.
        for (int cap : new int[]{260, 240, 120, 90, 80, 60, 50, 45, 40, 30, 20, 10, 0}) {
            requireEq(FramePacing.pacingIntervalNs(0L, cap), 0L, "unknown refresh cap=" + cap + " pacing");
            requireEq(FramePacing.expectedIntervalNs(0L, cap), 0L, "unknown refresh cap=" + cap + " expected");
        }

        // Exact 60 Hz panel.
        checkCase("60Hz", r60, 260, 1, 1);
        checkCase("60Hz", r60, 240, 1, 1);
        checkCase("60Hz", r60, 120, 1, 1);
        checkCase("60Hz", r60, 90, 1, 1);
        checkCase("60Hz", r60, 80, 1, 1);
        checkCase("60Hz", r60, 60, 1, 1);
        checkCase("60Hz", r60, 50, 1, 2);
        checkCase("60Hz", r60, 45, 1, 2);
        checkCase("60Hz", r60, 40, 1, 2);
        checkCase("60Hz", r60, 30, 2, 2);
        checkCase("60Hz", r60, 20, 3, 3);
        checkCase("60Hz", r60, 10, 1, 6);
        checkCase("60Hz", r60, 0, 1, 1);

        // NTSC 59.94 Hz panel: 60 cap stays 1R, 30 and 20 match 2R and 3R within tolerance.
        checkCase("59.94Hz", r59_94, 260, 1, 1);
        checkCase("59.94Hz", r59_94, 240, 1, 1);
        checkCase("59.94Hz", r59_94, 120, 1, 1);
        checkCase("59.94Hz", r59_94, 90, 1, 1);
        checkCase("59.94Hz", r59_94, 80, 1, 1);
        checkCase("59.94Hz", r59_94, 60, 1, 1);
        checkCase("59.94Hz", r59_94, 50, 1, 2);
        checkCase("59.94Hz", r59_94, 45, 1, 2);
        checkCase("59.94Hz", r59_94, 40, 1, 2);
        checkCase("59.94Hz", r59_94, 30, 2, 2);
        checkCase("59.94Hz", r59_94, 20, 3, 3);
        checkCase("59.94Hz", r59_94, 10, 1, 6);
        checkCase("59.94Hz", r59_94, 0, 1, 1);

        // Exact 120 Hz panel.
        checkCase("120Hz", r120, 260, 1, 1);
        checkCase("120Hz", r120, 240, 1, 1);
        checkCase("120Hz", r120, 120, 1, 1);
        checkCase("120Hz", r120, 90, 1, 2);
        checkCase("120Hz", r120, 80, 1, 2);
        checkCase("120Hz", r120, 60, 2, 2);
        checkCase("120Hz", r120, 50, 1, 3);
        checkCase("120Hz", r120, 45, 1, 3);
        checkCase("120Hz", r120, 40, 3, 3);
        checkCase("120Hz", r120, 30, 4, 4);
        checkCase("120Hz", r120, 20, 6, 6);
        checkCase("120Hz", r120, 10, 1, 12);
        checkCase("120Hz", r120, 0, 1, 1);

        // NTSC 119.88 Hz panel.
        checkCase("119.88Hz", r119_88, 260, 1, 1);
        checkCase("119.88Hz", r119_88, 240, 1, 1);
        checkCase("119.88Hz", r119_88, 120, 1, 1);
        checkCase("119.88Hz", r119_88, 90, 1, 2);
        checkCase("119.88Hz", r119_88, 80, 1, 2);
        checkCase("119.88Hz", r119_88, 60, 2, 2);
        checkCase("119.88Hz", r119_88, 50, 1, 3);
        checkCase("119.88Hz", r119_88, 45, 1, 3);
        checkCase("119.88Hz", r119_88, 40, 3, 3);
        checkCase("119.88Hz", r119_88, 30, 4, 4);
        checkCase("119.88Hz", r119_88, 20, 6, 6);
        checkCase("119.88Hz", r119_88, 10, 1, 12);
        checkCase("119.88Hz", r119_88, 0, 1, 1);

        // 144 Hz panel.
        checkCase("144Hz", r144, 260, 1, 1);
        checkCase("144Hz", r144, 240, 1, 1);
        checkCase("144Hz", r144, 120, 1, 2);
        checkCase("144Hz", r144, 90, 1, 2);
        checkCase("144Hz", r144, 80, 1, 2);
        checkCase("144Hz", r144, 72, 2, 2);
        checkCase("144Hz", r144, 60, 1, 3);
        checkCase("144Hz", r144, 50, 1, 3);
        checkCase("144Hz", r144, 48, 3, 3);
        checkCase("144Hz", r144, 45, 1, 4);
        checkCase("144Hz", r144, 40, 1, 4);
        checkCase("144Hz", r144, 30, 1, 5);
        checkCase("144Hz", r144, 20, 1, 8);
        checkCase("144Hz", r144, 10, 1, 15);
        checkCase("144Hz", r144, 0, 1, 1);

        // 240 Hz panel.
        checkCase("240Hz", r240, 260, 1, 1);
        checkCase("240Hz", r240, 240, 1, 1);
        checkCase("240Hz", r240, 120, 2, 2);
        checkCase("240Hz", r240, 90, 1, 3);
        checkCase("240Hz", r240, 80, 3, 3);
        checkCase("240Hz", r240, 60, 4, 4);
        checkCase("240Hz", r240, 50, 1, 5);
        checkCase("240Hz", r240, 45, 1, 6);
        checkCase("240Hz", r240, 40, 6, 6);
        checkCase("240Hz", r240, 30, 8, 8);
        checkCase("240Hz", r240, 20, 12, 12);
        checkCase("240Hz", r240, 10, 1, 24);
        checkCase("240Hz", r240, 0, 1, 1);

        // Near-divisors must not be promoted to clean pacing divisors.
        checkCase("60Hz-near", r60, 59, 1, 2);
        checkCase("60Hz-near", r60, 31, 1, 2);
        checkCase("60Hz-near", r60, 29, 1, 3);
        checkCase("120Hz-near", r120, 61, 1, 2);
        checkCase("120Hz-near", r120, 59, 1, 3);
        checkCase("144Hz-near", r144, 73, 1, 2);
        checkCase("144Hz-near", r144, 71, 1, 3);
        checkCase("240Hz-near", r240, 121, 1, 2);
        checkCase("240Hz-near", r240, 119, 1, 3);

        // Fast-side near-divisors within scheduling tolerance keep ceil(ratio) as the hitch baseline so periodic cadence slips are not flagged.
        final long r60_2 = Math.round(1.0e9 / 60.2);
        final long r120_5 = Math.round(1.0e9 / 120.5);
        final long r240_8 = Math.round(1.0e9 / 240.8);
        checkCase("60.2Hz-fast-near", r60_2, 30, 2, 3);
        checkCase("120.5Hz-fast-near", r120_5, 60, 2, 3);
        checkCase("240.8Hz-fast-near", r240_8, 60, 4, 5);

        System.out.println("PASS FramePacing interval matrix across 60/59.94/120/119.88/144/240 Hz and caps");
    }
}
