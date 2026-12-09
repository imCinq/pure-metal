#!/bin/zsh
# Compiles the translated Vibrant Visuals MSL (vibrantvisuals/msl/<dimension>/*.metal) into one metallib per dimension, plus a copy of the pass table.
# Usage: build-metallib.sh MSL_DIR OUT_DIR. Runs from inside each dimension folder so no absolute path ends up in the library.
set -e
MSL=${1:A}
OUT=${2:A}
mkdir -p "$OUT"
for dim in overworld nether end; do
  AIR=$(mktemp -d)
  cd "$MSL/$dim"
  for f in *.metal; do
    xcrun -sdk macosx metal -std=metal3.0 -mmacosx-version-min=14.0 -O2 -Wno-unused-variable -c "$f" -o "$AIR/${f%.metal}.air" &
  done
  wait
  xcrun -sdk macosx metallib "$AIR"/*.air -o "$OUT/$dim.metallib"
  rm -rf "$AIR"
done
cp "$MSL/passes.txt" "$OUT/passes.txt"
