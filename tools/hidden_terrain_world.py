# Turns a saved world into the block grid read by hidden_terrain_prototype.c: python3 hidden_terrain_world.py WORLD grid.bin (65x65 chunks around 0,0).
# Classes: 0 air, 1 water, 2 opaque full block, 3 leaves, 4 other (plants, slabs, ...).
import collections
import glob
import gzip
import os
import re
import struct
import sys
import zlib
from multiprocessing import Pool

import numpy as np

R = 32
N = 2 * R + 1
FIXED = {1: ('>b', 1), 2: ('>h', 2), 3: ('>i', 4), 4: ('>q', 8), 5: ('>f', 4), 6: ('>d', 8)}
ARRAYS = {7: ('>i1', 1), 11: ('>i4', 4), 12: ('>u8', 8)}


def parse(b):
    p = 0

    def text():
        nonlocal p
        n = struct.unpack_from('>H', b, p)[0]
        p += 2 + n
        return b[p - n:p].decode('utf8', 'replace')

    def value(t):
        nonlocal p
        if t in FIXED:
            f, n = FIXED[t]
            x = struct.unpack_from(f, b, p)[0]
            p += n
            return x
        if t == 8:
            return text()
        if t in ARRAYS:
            d, size = ARRAYS[t]
            n = struct.unpack_from('>i', b, p)[0]
            p += 4
            a = np.frombuffer(b, d, n, p)
            p += n * size
            return a
        if t == 9:
            e = b[p]
            n = struct.unpack_from('>i', b, p + 1)[0]
            p += 5
            return [value(e) for _ in range(n)]
        if t == 10:
            o = {}
            while True:
                e = b[p]
                p += 1
                if e == 0:
                    return o
                k = text()
                o[k] = value(e)
        raise ValueError(t)

    t = b[0]
    p = 1
    text()
    return value(t)


OPAQUE = re.compile(r'(stone|dirt|grass_block|sand|ore|gravel|clay|deepslate|granite|diorite|andesite|tuff|log|_wood|planks|snow_block'
                    r'|terracotta|podzol|mud|bedrock|calcite|basalt|obsidian|mycelium|magma_block|concrete|moss_block|pumpkin|melon'
                    r'|amethyst_block|bricks|wool|cobblestone|mushroom_block|mushroom_stem|bone_block|hay_block|sculk$)')
SHAPED = re.compile(r'(slab|stairs|wall|fence|button|pressure|door|pointed|torch|sign|redstone_wire|lever|carpet|roots$|stonecutter|grindstone)')


def classify(n):
    n = n.split(':')[-1]
    if n in ('air', 'cave_air', 'void_air'):
        return 0
    if n in ('water', 'bubble_column', 'kelp', 'kelp_plant', 'seagrass', 'tall_seagrass'):
        return 1
    if n in ('packed_ice', 'blue_ice', 'raw_iron_block', 'raw_copper_block', 'netherrack', 'prismarine', 'dark_prismarine', 'waxed_copper_block', 'gold_block'):
        return 2
    if n in ('ice', 'brittle_ice', 'lava'):
        return 1
    if n.endswith('leaves'):
        return 3
    if OPAQUE.search(n) and not SHAPED.search(n):
        return 2
    return 4


def region(f):
    rx, rz = map(int, os.path.basename(f).split('.')[1:3])
    with open(f, 'rb') as h:
        d = h.read()
    out = []
    other = collections.Counter()
    if len(d) < 8192:
        return out, other
    for i in range(1024):
        cx, cz = rx * 32 + i % 32, rz * 32 + i // 32
        if abs(cx) > R or abs(cz) > R:
            continue
        off = (struct.unpack_from('>I', d, i * 4)[0] >> 8) * 4096
        if not off:
            continue
        n, c = struct.unpack_from('>IB', d, off)
        raw = d[off + 5:off + 4 + n]
        if c not in (1, 2, 3):
            other['compression %d' % c] += 1
            continue
        t = parse(gzip.decompress(raw) if c == 1 else zlib.decompress(raw) if c == 2 else raw)
        if 'full' not in str(t.get('status', t.get('Status'))):
            continue
        g = np.zeros((24, 16, 16, 16), np.uint8)
        for q in t.get('sections', []):
            y = q.get('y', q.get('Y')) + 4
            if not 0 <= y < 24 or 'block_states' not in q:
                continue
            bs = q['block_states']
            names = [e.get('Name', e.get('name', 'minecraft:air')) if isinstance(e, dict) else str(e) for e in bs['palette']]
            lut = np.array([classify(x) for x in names], np.uint8)
            for x, k in zip(names, lut):
                if k == 4:
                    other[x] += 1
            if 'data' not in bs:
                g[y] = lut[0]
                continue
            w = bs['data'].astype(np.uint64)
            b = max(4, (len(names) - 1).bit_length())
            per = 64 // b
            shifts = np.arange(per, dtype=np.uint64) * np.uint64(b)
            a = ((w[:, None] >> shifts) & np.uint64((1 << b) - 1)).reshape(-1)[:4096]
            g[y] = lut[a.astype(int)].reshape(16, 16, 16)
        out.append((cx, cz, g))
    return out, other


if __name__ == '__main__':
    files = [f for f in glob.glob(sys.argv[1] + '/**/region/r.*.mca', recursive=True) if 'the_nether' not in f and 'the_end' not in f]
    grid = np.zeros((384, N * 16, N * 16), np.uint8)
    other = collections.Counter()
    count = 0
    with Pool(4) as pool:
        for out, o in pool.imap_unordered(region, files):
            other += o
            for cx, cz, g in out:
                count += 1
                z, x = (cz + R) * 16, (cx + R) * 16
                grid[:, z:z + 16, x:x + 16] = g.reshape(384, 16, 16)
    grid.tofile(sys.argv[2])
    print('chunks', count, 'of', N * N, 'classes', np.bincount(grid.ravel(), minlength=5))
    print('other:', [k for k, _ in other.most_common(70)])
