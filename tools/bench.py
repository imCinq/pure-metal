"""Runs one dev client per graphics API, strictly one at a time, and prints each BENCH line.
Usage: python3 -I tools/bench.py <tag> <api> [<api> ...]   (api: default | vulkan | opengl; default = Metal)
Env: BENCH_WALK=1 (autopilot: fly forward), BENCH_COMMAND (run once on join, e.g. "gamemode creative"), BENCH_SECONDS / BENCH_WARMUP (default 25 / 10), BENCH_COOLDOWN (idle seconds before each run), NO_SODIUM=1 runs without Sodium; BENCH_ARGS adds extra gradle args (e.g. "-Pvalidate").
BENCH_REPEAT=N runs the API list N times (default 1) and prints a per-API summary (median avgFps, p98Ms, p99.5Ms).
BENCH_PREWARM=1 does one unmeasured run with the first API before the measured runs, so autopilot chunks are generated and saved.
The game window must stay focused and in-world: frames only count with no screen open.
Shader cost comparison: python3 -I tools/bench.py shader-compare A.json B.json [A2.json B2.json]
"""
import json
import os
import tempfile
from pathlib import Path
import re, signal, statistics, subprocess, sys, time

PROJECT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OPTIONS = os.path.join(PROJECT, "run", "options.txt")
ENV = dict(os.environ)
METRICS = [re.compile(rf'{k}=([\d.]+)') for k in ("avgFps", "p98Ms", r"p99\.5Ms")]


def clients_running():
    return subprocess.run(["pgrep", "-f", "KnotClient"], capture_output=True).returncode == 0


def set_options(**updates):
    path = Path(OPTIONS).resolve()
    text = path.read_text()
    for key, value in updates.items():
        text, count = re.subn(rf'^{key}:.*$', lambda _: f'{key}:{value}', text, flags=re.M)
        if count != 1:
            raise ValueError(f"expected exactly one {key} setting")
    # A signal during the write must leave either the old or the complete new file.
    with tempfile.TemporaryDirectory(dir=path.parent) as directory:
        tmp = Path(directory) / path.name
        tmp.write_text(text)
        tmp.chmod(path.stat().st_mode)
        tmp.replace(path)


def run_client(api, log, extra):
    while clients_running():
        time.sleep(2)
    set_options(preferredGraphicsBackend=f'"{api}"')
    with open(log, "w") as out:
        sodium = [] if os.environ.get("NO_SODIUM") else ["-Psodium"]
        subprocess.run(["./gradlew", ":runClient", *sodium, "-Pworld=New World", "-Pbench=" + os.environ.get("BENCH_SECONDS", "25"), "-PbenchWarmup=" + os.environ.get("BENCH_WARMUP", "10"), *extra],
                       cwd=PROJECT, env=ENV, stdout=out, stderr=subprocess.STDOUT, check=True)
    with open(log) as f:
        return [l.split("BENCH", 1)[1].strip() for l in f if "BENCH backend" in l or "BENCH encoders" in l]


def metrics(api, lines):
    records = [line for line in lines if line.startswith("backend=")]
    if len(records) != 1:
        raise ValueError(f"expected one benchmark result, got {len(records)}")
    line = records[0]
    actual = line.split(" res=", 1)[0].removeprefix("backend=").lower()
    expected = "metal" if api == "default" else api
    if actual != expected:
        raise ValueError(f"expected {expected}, got {actual}")
    found = [p.search(line) for p in METRICS]
    if not all(found):
        raise ValueError("incomplete benchmark timings")
    return tuple(float(m.group(1)) for m in found)


def shader_trials(path):
    with open(path, encoding="utf-8") as file:
        result = json.load(file)
    if result["schema"] != 1:
        raise ValueError(f"{path}: unsupported shader benchmark schema")
    trials = {}
    seen = set()
    for trial in result["trials"]:
        case = trial["scene"], trial["config"]
        repeat = trial["repeat"]
        passes = trial["passes"]
        if (case, repeat) in seen or repeat not in (1, 2):
            raise ValueError(f"{path}: invalid repeat for {case}")
        seen.add((case, repeat))
        trials.setdefault(case, {})[repeat] = passes
        if not {"Frame GPU", "Shaders total"} <= passes.keys():
            raise ValueError(f"{path}: missing GPU timings for {case}")
    if not trials or any(set(repeats) != {1, 2} for repeats in trials.values()):
        raise ValueError(f"{path}: every case must have two repeats")
    return result["setup"], {case: [repeats[1], repeats[2]] for case, repeats in trials.items()}


def shader_delta(baseline, candidate):
    """Use matched repeats for the delta and the observed repeat spread as the noise floor."""
    paired = [b - a for a, b in zip(baseline, candidate, strict=True)]
    delta = statistics.median(paired)
    noise = max(max(baseline) - min(baseline), max(candidate) - min(candidate),
                (max(paired) - min(paired)) / 2)
    return delta, noise, abs(delta) <= noise + 1e-12


def compare_shaders(paths):
    if len(paths) not in (2, 4):
        raise ValueError("use A.json B.json or A1.json B1.json A2.json B2.json")
    runs = [shader_trials(path) for path in paths]
    setup, first = runs[0]
    if any(other_setup != setup or trials.keys() != first.keys() for other_setup, trials in runs[1:]):
        raise ValueError("measurement settings or case lists differ")
    print("B - A, GPU ms. Each cell gives the paired median delta and observed noise. ~ = inside noise.")
    print("A missing pass contributes 0 ms; * marks a label missing in at least one repeat.")
    names = ("medianMs", "p95Ms", "maxMs")
    for case in first:
        a = [passes for _, trials in runs[::2] for passes in trials[case]]
        b = [passes for _, trials in runs[1::2] for passes in trials[case]]
        labels = sorted({label for passes in a + b for label in passes},
                        key=lambda label: (label not in ("Frame GPU", "Shaders total"), label))
        print(f"\n{case[0]} / {case[1]} ({len(a)} repeats per side)")
        print(f"{'Pass':<50} {'Median':>20} {'p95':>20} {'Max':>20}")
        for label in labels:
            cells = []
            for name in names:
                baseline = [passes.get(label, {}).get(name, 0.0) for passes in a]
                candidate = [passes.get(label, {}).get(name, 0.0) for passes in b]
                delta, noise, uncertain = shader_delta(baseline, candidate)
                cells.append(f"{delta:+.4f} / {noise:.4f}{' ~' if uncertain else ''}")
            mark = "*" if any(label not in passes for passes in a + b) else ""
            print(f"{label + mark:<50}" + "".join(f" {cell:>20}" for cell in cells))


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "shader-compare":
        try:
            compare_shaders(sys.argv[2:])
        except (OSError, ValueError, KeyError) as error:
            sys.exit(f"Shader comparison failed: {error}")
        return
    run_legacy()


def run_legacy():
    tag, apis = sys.argv[1], sys.argv[2:]
    if not apis or set(apis) - {"default", "vulkan", "opengl"}:
        sys.exit("choose one or more of default, vulkan, opengl")
    extra = os.environ.get("BENCH_ARGS", "").split()
    if os.environ.get("BENCH_WALK"):
        extra.append("-PbenchWalk")
    if os.environ.get("BENCH_COMMAND"):
        extra.append("-PbenchCommand=" + os.environ["BENCH_COMMAND"])
    repeat = int(os.environ.get("BENCH_REPEAT", "1"))
    if repeat < 1:
        sys.exit("BENCH_REPEAT must be positive")
    settings = dict(line.split(":", 1) for line in Path(OPTIONS).read_text().splitlines() if ":" in line)
    saved = {key: settings[key] for key in ("enableVsync", "fullscreen", "pauseOnLostFocus", "preferredGraphicsBackend")}
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))  # run the finally block when stopped
    try:
        set_options(enableVsync="false", fullscreen="true", pauseOnLostFocus="false")
        if os.environ.get("BENCH_PREWARM") == "1":
            metrics(apis[0], run_client(apis[0], os.path.join(PROJECT, "build", f"bench-{tag}-prewarm.log"), extra))
            print("prewarm done", flush=True)
        # An api may be listed more than once to set a balanced order (e.g. "default vulkan opengl opengl vulkan default").
        # BENCH_COOLDOWN seconds of idle before every run keep heat build-up (fanless Macs) from favouring early runs.
        cooldown = float(os.environ.get("BENCH_COOLDOWN", "0"))
        results = {api: [] for api in apis}
        multi = repeat > 1 or len(set(apis)) < len(apis)
        run = 0
        for i in range(repeat):
            for api in apis:
                run += 1
                if cooldown > 0:
                    time.sleep(cooldown)
                name = f"bench-{tag}-{api}-{run}.log" if multi else f"bench-{tag}-{api}.log"
                log = os.path.join(PROJECT, "build", name)
                lines = run_client(api, log, extra)
                try:
                    results[api].append(metrics(api, lines))
                except ValueError as error:
                    sys.exit(f"Invalid benchmark in {log}: {error}")
                print(api, "->", " || ".join(lines), flush=True)
        if multi:
            print("SUMMARY", flush=True)
            for api, runs in results.items():
                med = [statistics.median(r[k] for r in runs) for k in range(3)]
                print(f"{api} median avgFps={med[0]:.2f} p98Ms={med[1]:.2f} p99.5Ms={med[2]:.2f} runs={len(runs)} "
                      f"avgFps per run={', '.join(f'{r[0]:.2f}' for r in runs)}", flush=True)
    finally:
        set_options(**saved)


if __name__ == "__main__":
    main()
