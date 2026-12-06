#!/usr/bin/env python3
"""Side by side renderer comparison: launch one renderer with the showcase camera, record the screen, then compose.

  python3 tools/showcase/showcase.py run <renderer> [--sodium]   renderer: metal-shaders | pure-metal
  python3 tools/showcase/showcase.py compose <left.mov> <left.csv> <right.mov> <right.csv> <out.mp4>

Both runs share one game directory (tools/showcase/run): the same world, options and camera path. Only the mods folder and the
renderer's own config change between runs. In the game: F6 adds a keyframe, F7 removes the last, F8 previews, Shift+F8 records.
Quit the game when the chat says the frame log was written; the screen recording stops with the game.
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
RUN = HERE / "run"
CACHE = RUN / "cache"
MODS = RUN / "mods"
OUT = RUN / "recordings"
JAVA_HOME = Path.home() / ".gradle/jdks/eclipse_adoptium-25-aarch64-os_x.2/jdk-25.0.4.1+1/Contents/Home"
SCREEN = os.environ.get("SHOWCASE_SCREEN", "4")
TIME = int(os.environ.get("SHOWCASE_TIME", "11500"))  # late golden hour: god rays, sun glints, long shadows  # avfoundation "Capture screen 0"

# Same for both renderers: native resolution, no frame cap, no VSync, 16 chunks, no FOV or bob effects.
OPTIONS = {
    "renderDistance": "16", "simulationDistance": "12", "maxFps": "260", "enableVsync": "false",
    "fullscreen": "true", "exclusiveFullscreen": "false", "fovEffectScale": "0.0", "bobView": "false",
    "inactivityFpsLimit": '"minimized"', "improvedTransparency": "true", "fov": "0.0", "onboardAccessibility": "false",
}
RENDERERS = {
    "metal-shaders": {
        "jars": ["metal-shaders-2.0.1-alpha.jar"],
        # Ultra at native resolution, dynamic resolution off.
        "config": ("mcopt.properties", {"mcopt.shade": "true", "mcopt.shade.preset": "ultra", "mcopt.shade.output": "native",
                                        "mcopt.shade.resolution": "native"}),
    },
    "pure-metal": {
        "jars": [],  # the freshly built jar from build/libs
        "config": ("puremetal.properties", {"shaders": "ultra", "shadersShadows": "on", "shadersClouds": "on", "shadersWater": "on",
                                            "shadersGlow": "on", "shadersWaving": "on", "renderScale": "100",
                                            "renderScaleAuto": "false", "upscaler": "BILINEAR"}),
    },
}
MANAGED = ("metal-shaders-", "pure-metal-", "sodium-")


def edit_kv(path: Path, values: dict, sep: str) -> None:
    lines = path.read_text().splitlines() if path.exists() else []
    seen = set()
    for i, line in enumerate(lines):
        key = line.split(sep, 1)[0].strip()
        if key in values:
            lines[i] = f"{key}{sep}{values[key]}"
            seen.add(key)
    lines += [f"{k}{sep}{v}" for k, v in values.items() if k not in seen]
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n")


def pure_metal_jar() -> Path:
    jars = sorted((REPO / "build/libs").glob("pure-metal-*.jar"), key=lambda p: p.stat().st_mtime)
    if not jars:
        sys.exit("Build Pure Metal first: ./gradlew jar")
    return jars[-1]


def sodium_jar() -> Path:
    found = sorted((Path.home() / ".gradle/caches/modules-2/files-2.1/maven.modrinth/sodium").glob("mc26.3-*-fabric/*/sodium-*.jar"))
    if not found:
        sys.exit("Sodium jar not in the Gradle cache")
    return found[-1]


def run(renderer: str, sodium: bool) -> None:
    spec = RENDERERS[renderer]
    MODS.mkdir(parents=True, exist_ok=True)
    for f in MODS.iterdir():
        if f.name.startswith(MANAGED) and f.suffix == ".jar":
            f.unlink()
    jars = [CACHE / j for j in spec["jars"]]
    if renderer == "pure-metal":
        jars.append(pure_metal_jar())
        if sodium:
            jars.append(sodium_jar())
    for j in jars:
        shutil.copy2(j, MODS / j.name)
    name, values = spec["config"]
    edit_kv(RUN / "config" / name, values, "=")
    edit_kv(RUN / "options.txt", OPTIONS, ":")
    label = renderer + ("-sodium" if sodium else "")
    OUT.mkdir(parents=True, exist_ok=True)
    stamp = time.strftime("%Y%m%d-%H%M%S")
    video = OUT / f"{label}-{stamp}.mov"
    log = OUT / f"{label}-{stamp}.log"
    env = dict(os.environ, JAVA_HOME=str(JAVA_HOME))
    rec = subprocess.Popen(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "avfoundation", "-capture_cursor", "0",
                            "-framerate", "60", "-pixel_format", "nv12", "-i", f"{SCREEN}:none", "-c:v", "h264_videotoolbox",
                            "-b:v", "80M", "-r", "60", str(video)], stdin=subprocess.PIPE)
    try:
        with open(log, "w") as out:
            subprocess.run(["./gradlew", "-p", "tools/showcase", "runClient", f"-Plabel={label}",
                            f"-PjvmExtra=-Dshowcase.time={TIME}"], cwd=REPO, env=env,
                           stdout=out, stderr=subprocess.STDOUT)
    finally:
        rec.stdin.write(b"q")
        rec.stdin.flush()
        try:
            rec.wait(timeout=30)
        except subprocess.TimeoutExpired:
            rec.send_signal(signal.SIGINT)
            rec.wait()
        subprocess.run(["./gradlew", "-p", "tools/showcase", "--stop"], cwd=REPO, env=env, stdout=subprocess.DEVNULL)
    csvs = sorted((RUN / "showcase").glob(f"{label}-*.csv"), key=lambda p: p.stat().st_mtime)
    print(json.dumps({"video": str(video), "frame_log": str(csvs[-1]) if csvs else None, "game_log": str(log)}))


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "run" and sys.argv[2] in RENDERERS:
        run(sys.argv[2], "--sodium" in sys.argv[3:])
    elif len(sys.argv) == 7 and sys.argv[1] == "compose":
        sys.path.insert(0, str(HERE))
        import compose
        compose.compose(*map(Path, sys.argv[2:7]))
    else:
        sys.exit(__doc__)
