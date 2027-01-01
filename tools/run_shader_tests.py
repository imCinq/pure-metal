#!/usr/bin/env python3
"""Builds and runs the offline shader tests that need no extra input, several at a time.

  tools/run_shader_tests.py            every test below
  tools/run_shader_tests.py sun ao     only these

The sun test runs as five parts (PM_SUN_PART) for each of Metal 3 and Metal 4. The sky, clouds, water, atmos, wave and off_identity tests need files written by Java tools and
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


def build(name):
    cmd = ['clang', '-fobjc-arc', '-DPM_TEST_SYNC_PIPES', '-O2', '-mmacosx-version-min=14.0', '-Wall', '-Werror', '-iquote', 'tools', '-iquote', 'src/main/native']
    for f in FRAMEWORKS:
        cmd += ['-framework', f]
    done = subprocess.run(cmd + [f'tools/test_shaders_{name}.m', '-o', os.path.join(OUT, name)], cwd=ROOT, capture_output=True, text=True)
    if done.returncode:
        return done.stderr.strip()[-600:] or f'clang exited with code {done.returncode}'


def run(job):
    name, version, part = job
    label = f'sun Metal {version} part {part}' if version else name
    env = {f'PM_SUN_M{version}_ONLY': '1', 'PM_SUN_PART': str(part)} if version else {}
    start = time.time()
    done = subprocess.run([os.path.join(OUT, name)], cwd=ROOT, capture_output=True, text=True, env=dict(os.environ, PM_KEEP_GOING='1', PM_SUN_SKIP_PERF='1', PM_AO_SKIP_PERF='1', **env))
    with open(os.path.join(OUT, label.replace(' ', '-') + '.log'), 'w') as log:
        log.write(done.stdout + done.stderr)
    found = [re.sub(r'^FAIL \S+: ', '', l) for l in (done.stdout + done.stderr).splitlines() if l.startswith(('FAIL ', 'Assertion failed'))]
    output = done.stdout.splitlines()
    versions = [version] if version else [3, 4]
    for i in versions:
        marker = f'shaders {name} (Metal {i})'
        if any(line.startswith('FAILED ' + marker) for line in output) and found:
            continue  # it ran to the end; what failed is listed above
        if not any(line.startswith('PASS ' + marker) for line in output):
            found.append(next((line for line in output if line.startswith(f'SKIP Metal {i}')),
                            f'Metal {i} did not finish'))
    if done.returncode:
        found.append(f'stopped with code {done.returncode}')
    return label, time.time() - start, found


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
            jobs += [(n, version, part) for part in (5, 4, 3, 2, 1) for version in (3, 4)]  # the longest first
        else:
            jobs.append((n, None, None))
    bad = 0
    with ThreadPoolExecutor(4) as pool:
        for label, seconds, found in pool.map(run, jobs):
            status = 'FAIL' if found else 'ok'
            print(f'{status:5} {label} ({seconds:.0f} s)', flush=True)
            for f in found:
                print('       ' + f[:200])
            bad += bool(found)
    result = 'FAILED' if bad else 'ALL OK'
    print(f'{result} in {time.time() - start:.0f} s, logs in build/shader-tests')
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
