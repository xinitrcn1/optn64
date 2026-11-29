#!/usr/bin/env python3
"""hlesig.py RDRAM.bin ADDR -- masked HLE signature of the function at ADDR
(up to its jr $ra and delay slot), as .long lines for core/hle/oshle.s;
with --count DUMP..., how many functions match it in each RDRAM dump.
Masked: j/jal targets, lui/addiu/ori immediates, load/store offsets (the
words a link moves); core/hle/unit.s rmask must agree."""
import struct, sys
def mask(x):
    op = x >> 26
    if op in (2, 3): return x & 0xFC000000
    if op in (0x09, 0x0D, 0x0F) or op >= 0x20: return x & 0xFFFF0000
    return x
def words(path):
    r = open(path, 'rb').read()
    return struct.unpack('<%dI' % (len(r) // 4), r)
def fn(w, i):
    j = i
    while w[j] != 0x03E00008: j += 1
    return [mask(x) for x in w[i:j + 2]]
args = sys.argv[1:]
w = words(args[0]); a = int(args[1], 16)
sig = fn(w, (a & 0x7FFFFF) // 4)
if '--count' in args:
    for p in args[args.index('--count') + 1:]:
        v = words(p); n = len(sig); hits = []
        for i in range(len(v) - n):
            if mask(v[i]) == sig[0] and [mask(x) for x in v[i:i + n]] == sig:
                hits.append('%08x' % (0x80000000 + 4 * i))
        print(p.split('/')[2], hits)
else:
    print('\t.long %d\t# words' % len(sig))
    for k in range(0, len(sig), 5):
        print('\t.long ' + ', '.join('0x%08x' % x for x in sig[k:k + 5]))
