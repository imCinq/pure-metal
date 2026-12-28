#!/usr/bin/env python3
"""Compare the real Metal water resolve on a deterministic, account-free breakwater.

Run python3 tools/water_occlusion.py [--against <unmodified revision>] [--bench].
Needs clang, the macOS SDK and JDK 25. No game, network or shader dumps.
"""
import argparse
import csv
import hashlib
import os
from pathlib import Path
import shutil
import statistics
import subprocess

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/water-occlusion"
TOOLS = ROOT / "tools"
JAVA = Path(os.environ.get("JAVA_HOME", "/usr")) / "bin"


def blocks():
    package = ROOT / "src/main/java/io/github/imcinq/puremetal/visual"
    models = ["SunModel", "SunPass", "SkyModel", "CloudModel", "WaterModel"]
    tests = ["TestCloudModel", "TestWaterModel"]
    (OUT / "blocks").mkdir(parents=True, exist_ok=True)
    subprocess.run([JAVA / "javac", "-proc:none", "-d", OUT / "classes",
                    *[package / (name + ".java") for name in models],
                    *[TOOLS / (name + ".java") for name in tests]], check=True)
    for test in tests:
        subprocess.run([JAVA / "java", "-cp", OUT / "classes", test, OUT / "blocks"], check=True)


def compile_test(side, base=None):
    target = OUT / side
    native = target / "src/main/native"
    native.mkdir(parents=True, exist_ok=True)
    (target / "tools").mkdir(exist_ok=True)
    for name in ["puremetal.m", "present_credits.h", "static_models.inc", "static_draw.inc"]:
        path = "src/main/native/" + name
        if base:
            if name.endswith(".inc"):
                check = subprocess.run(["git", "cat-file", "-e", f"{base}:{path}"], cwd=ROOT, capture_output=True)
                if check.returncode != 0:
                    continue
            (native / name).write_bytes(subprocess.check_output(["git", "show", f"{base}:{path}"], cwd=ROOT))
        else:
            shutil.copyfile(ROOT / path, native / name)
    for name in ["test_water_occlusion.m", "test_shaders_water.m", "shader_scene.h", "metal_texture.h"]:
        shutil.copyfile(TOOLS / name, target / "tools" / name)
    frameworks = "Metal MetalFX QuartzCore Foundation AppKit IOSurface CoreGraphics ImageIO".split()
    subprocess.run(["clang", "-fobjc-arc", "-DPM_TEST_SYNC_PIPES", "-O2", "-Wall", "-Werror",
                    "-mmacosx-version-min=14.0",
                    *[part for f in frameworks for part in ("-framework", f)],
                    "tools/test_water_occlusion.m", "-o", "test"], cwd=target, check=True)
    return target / "test"


def run(binary, bench=False):
    path = binary.parent / ("bench.raw" if bench else "image.raw")
    output = subprocess.check_output([binary, OUT / "blocks", path, str(int(bench))], text=True)
    if not bench:
        if not path.stat().st_size:
            raise RuntimeError("No image generated")
        print(output.strip(), hashlib.sha256(path.read_bytes()).hexdigest())
        return path.read_bytes()
    return [line.split(",")[1:] for line in output.splitlines() if line.startswith("sample,")]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--against")
    parser.add_argument("--bench", action="store_true")
    args = parser.parse_args()
    if args.bench and not args.against:
        parser.error("--bench needs --against to compare both builds")
    blocks()
    binaries = {}
    if args.against:
        base = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                                        args.against + "^{commit}"], text=True, cwd=ROOT).strip()
        print("A", base)
        binaries["A"] = compile_test("A", base)
    binaries["B"] = compile_test("B")
    outputs = [run(binary) for binary in binaries.values()]
    if len(set(outputs)) != 1:
        raise RuntimeError("Color or depth differs; inspect build/water-occlusion/{A,B}/image.raw")
    if args.against:
        print("Color and depth match exactly")
    if args.bench:
        rows = []
        for segment, letter in enumerate("ABBA"):
            rows.extend((segment, letter, *sample) for sample in run(binaries[letter], True))
        if len(rows) != 4 * 4 * 7:
            raise RuntimeError("Incomplete GPU measurements")
        with (OUT / "samples.csv").open("w", newline="") as stream:
            writer = csv.writer(stream)
            writer.writerow(["segment", "variant", "covered_percent", "round", "resolve_pass_ms", "fragment_ms"])
            writer.writerows(rows)
        for case in ["0", "50", "95", "100"]:
            pair = [statistics.median(float(t) for _, v, c, _, span, t in rows if v == side and c == case)
                    for side in "AB"]
            label = case + "% covered"
            print(f"{label:>14}  {pair[0]:.4f} -> {pair[1]:.4f} ms (median GPU fragment stage)")


if __name__ == "__main__":
    main()
