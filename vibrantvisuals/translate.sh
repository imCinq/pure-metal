#!/bin/zsh
# Runs tools/vibrantvisuals/TranslateVibrantVisuals.java with LWJGL (core, shaderc, spvc + macOS arm64 natives) from the Gradle cache.
set -e
C=~/.gradle/caches/modules-2/files-2.1/org.lwjgl
CP=""
for a in lwjgl lwjgl-shaderc lwjgl-spvc; do
  for j in $C/$a/3.4.3/*/$a-3.4.3.jar $C/$a/3.4.3/*/$a-3.4.3-natives-macos-arm64.jar; do CP="$CP:$j"; done
done
cd "$(dirname "$0")/.."
java -Dorg.lwjgl.system.stackSize=16384 --enable-native-access=ALL-UNNAMED -cp "${CP#:}" tools/vibrantvisuals/TranslateVibrantVisuals.java vibrantvisuals/shaders vibrantvisuals/msl "$@"
