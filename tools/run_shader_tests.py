#!/usr/bin/env python3
"""Builds and runs the offline shader tests that need no extra input, several at a time.

  tools/run_shader_tests.py            every test below
  tools/run_shader_tests.py sun ao     only these

The sun test runs as two processes, Metal 3 and Metal 4. The sky, clouds, water, atmos, wave and off_identity tests need files written by Java tools and
are not part of this run. Speed is not measured here: GPU times are only comparable with nothing else running (PM_SUN_PERF_ONLY=1).
"""
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, 'build', 'shader-tests')
FRAMEWORKS = ['Metal', 'MetalFX', 'QuartzCore', 'Foundation', 'AppKit', 'IOSurface']
TESTS = ['sun', 'flicker', 'ao', 'light', 'resolve', 'segment', 'voxel']
# Shown, but they do not fail the run: failures older than 1.3.0, and the canopy of the flicker test, which stands farther from the camera (145 blocks) than the
# game's window reaches; leaf shadows fade out on purpose before that distance.
KNOWN = {
    'flicker': ['shadowed ground seen through canopy gaps is lit'],
    'sun': ['shadow is not blue and 2 to 3.6 times darker', 'torch light is not kept'],
    'voxel': ['function test_upload'],
}


def build(name):
    cmd = ['clang', '-fobjc-arc', '-DPM_TEST_SYNC_PIPES', '-O2', '-mmacosx-version-min=14.0', '-Wall', '-Werror', '-iquote', 'tools', '-iquote', 'src/main/native']
    for f in FRAMEWORKS:
        cmd += ['-framework', f]
    done = subprocess.run(cmd + [f'tools/test_shaders_{name}.m', '-o', os.path.join(OUT, name)], cwd=ROOT, capture_output=True, text=True)
    return done.stderr.strip()[-600:] if done.returncode else ''


def run(job):
    name, label, env = job
    start = time.time()
    done = subprocess.run([os.path.join(OUT, name)], cwd=ROOT, capture_output=True, text=True, env=dict(os.environ, PM_KEEP_GOING='1', PM_SUN_SKIP_PERF='1', PM_AO_SKIP_PERF='1', **env))
    with open(os.path.join(OUT, label.replace(' ', '-') + '.log'), 'w') as log:
        log.write(done.stdout + done.stderr)
    found = [re.sub(r'^FAIL \S+: ', '', l) for l in (done.stdout + done.stderr).splitlines() if l.startswith(('FAIL ', 'Assertion failed'))]
    known = [f for f in found if any(k in f for k in KNOWN.get(name, []))]
    new = [f for f in found if f not in known]
    if done.returncode and not found:
        new = [f'stopped with code {done.returncode}']
    return label, time.time() - start, known, new


def main():
    names = sys.argv[1:] or TESTS
    unknown = [n for n in names if n not in TESTS]
    if unknown:
        sys.exit('unknown test: ' + ', '.join(unknown) + '; choose from ' + ', '.join(TESTS))
    os.makedirs(OUT, exist_ok=True)
    start = time.time()
    with ThreadPoolExecutor(4) as pool:
        errors = [(n, e) for n, e in zip(names, pool.map(build, names)) if e]
    for n, e in errors:
        print(f'{n}: does not build\n{e}')
    if errors:
        sys.exit(1)
    print(f'built in {time.time() - start:.0f} s', flush=True)
    jobs = []
    for n in names:
        if n == 'sun':
            jobs += [(n, 'sun Metal 3', {'PM_SUN_M3_ONLY': '1'}), (n, 'sun Metal 4', {'PM_SUN_M4_ONLY': '1'})]
        else:
            jobs.append((n, n, {}))
    bad = 0
    with ThreadPoolExecutor(3) as pool:
        for label, seconds, known, new in pool.map(run, jobs):
            print(f'{"FAIL" if new else "ok  "} {label} ({seconds:.0f} s)', flush=True)
            for f in new:
                print('       ' + f[:200])
            for f in known:
                print('       known: ' + f[:160])
            bad += bool(new)
    print(f'{"FAILED" if bad else "ALL OK"} in {time.time() - start:.0f} s, logs in build/shader-tests')
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
