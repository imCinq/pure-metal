#!/bin/bash
# Image compare for speed work on the sun pass (Shaders phases 4 and 5): builds tools/test_shaders_sun.m against the native source of a base revision and against
# the working tree, renders the realistic benchmark of test_perf with both (Medium, High, the cave variant; Metal 3 and Metal 4) and fails when the final color, the
# visibility view or the AO view differ by more than PM_SUN_REF_TOL (default 0.000489, one RGBA16F step below 1.0; 0 asks for bit identical images) or by two
# 8-bit steps anywhere. Also prints the GPU time per pass of both builds. Usage: tools/test_shaders_speed_compare.sh [base revision, default HEAD]
set -e
set -o pipefail
cd "$(dirname "$0")/.."
BASE=${1:-HEAD}
export PM_SUN_REF_TOL=${PM_SUN_REF_TOL:-0.000489}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/base/src/main/native" "$T/base/tools"
git show "$BASE:src/main/native/puremetal.m" > "$T/base/src/main/native/puremetal.m"
git show "$BASE:src/main/native/present_credits.h" > "$T/base/src/main/native/present_credits.h"
cp tools/test_shaders_sun.m "$T/base/tools/"
FLAGS="-fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface"
clang $FLAGS "$T/base/tools/test_shaders_sun.m" -o "$T/sun-base"
clang $FLAGS tools/test_shaders_sun.m -o "$T/sun-new"
for case in medium high medium-cave high-cave; do
    preset=${case%-cave}
    cave=""
    [ "$case" != "$preset" ] && cave=1
    echo "== $case: base $BASE"
    env PM_SUN_PERF_ONLY=1 PM_SUN_BIG=1 PM_SUN_PRESET=$preset ${cave:+PM_SUN_CAVE=1} PM_SUN_DUMP="$T/$case" "$T/sun-base" | grep -E "GPU time|fragment|FAIL"
    echo "== $case: working tree"
    env PM_SUN_PERF_ONLY=1 PM_SUN_BIG=1 PM_SUN_PRESET=$preset ${cave:+PM_SUN_CAVE=1} PM_SUN_REF="$T/$case" "$T/sun-new" | grep -E "GPU time|fragment|image compare|FAIL"
done
echo "PASS image compare against $BASE"
