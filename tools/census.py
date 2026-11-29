#!/usr/bin/env python3
"""census.py [N] -- library census over work/prof/<game>/: every called
function (profile build, frames 500..1500), its calls, the guest
instructions spent between its entry and its first jr $ra, and in which
other games the same masked words occur (library code).  Sorted by guest
instructions spent.  Needs work/profvar.sh "" first."""
import glob, struct, sys, collections, os
G = ['pm', 'mp', 'oot', 'sm']
def mask(x):
    op = x >> 26
    if op in (2, 3): return x & 0xFC000000
    if op in (0x09, 0x0D, 0x0F) or op >= 0x20: return x & 0xFFFF0000
    return x
def load(pre):
    p = b''.join(open(f, 'rb').read() for f in sorted(glob.glob(pre + 'prof??.bin')))
    return [struct.unpack_from('<IIIIi', p, k) for k in range(0, len(p), 32)]
n = int(sys.argv[1]) if len(sys.argv) > 1 else 40
def ctl(v):                 # a branch or jump (its delay slot follows)
    op = v >> 26
    return op in (1, 2, 3, 4, 5, 6, 7, 0x14, 0x15, 0x16, 0x17) or \
        (op == 0 and (v & 0x3E) == 8) or (op == 0x11 and (v >> 21) & 31 == 8)
def span(w, x):             # words of the block (a hooked entry charges more)
    for k in range(x[2]):
        if ctl(w[((x[1] + 4 * k) & 0x7FFFFF) // 4]): return min(k + 2, x[2])
    return x[2]
W = {}
for g in G:
    r = open(f'work/prof/{g}/s001500_rdram.bin', 'rb').read()
    W[g] = struct.unpack('<%dI' % (len(r) // 4), r)
M = {g: [mask(x) for x in W[g]] for g in G}
IDX = {}
for g in G:                                 # first two masked words -> positions
    d = collections.defaultdict(list); m = M[g]
    for i in range(len(m) - 1):
        if m[i]: d[(m[i], m[i + 1])].append(i)
    IDX[g] = d
for g in G:
    w = W[g]
    a, b = load(f'work/prof/{g}/s001500_'), load(f'work/prof/{g}/s000500_')
    calls = collections.Counter(); ex = []
    tot = 0
    for i, x in enumerate(a):
        c = x[0] - (b[i][0] if i < len(b) and b[i][1] == x[1] else 0)
        if c <= 0 or not (0x80000000 <= x[1] < 0x80800000): continue
        tot += c * x[2]; ex.append((x[1], c * x[2], c * x[3]))
        for k in range(span(w, x)):
            v = w[((x[1] + 4 * k) & 0x7FFFFF) // 4]
            if v >> 26 == 3:
                calls[(x[1] & 0xF0000000) | ((v & 0x03FFFFFF) << 2)] += c
    ex.sort()
    import bisect
    keys = [e[0] for e in ex]
    rows = []
    for t, c in calls.items():
        if c < 500: continue
        i = (t & 0x7FFFFF) // 4; j = i
        while j < len(w) - 1 and w[j] != 0x03E00008: j += 1
        end = 0x80000000 + 4 * (j + 2)
        lo = bisect.bisect_left(keys, t); hi = bisect.bisect_left(keys, end)
        gi = sum(e[1] for e in ex[lo:hi]); hh = sum(e[2] for e in ex[lo:hi])
        sig = M[g][i:j + 2]
        other = []
        if len(sig) >= 2:
            for h in G:
                if h == g: continue
                for p in IDX[h].get((sig[0], sig[1]), []):
                    if M[h][p:p + len(sig)] == sig:
                        other.append(h); break
        rows.append((gi, t, c, j - i + 2, hh, other, w[i:i + 3]))
    rows.sort(reverse=True)
    print(f'== {g}  guest {tot}')
    for gi, t, c, sz, hh, other, f in rows[:n]:
        print(f'{t:08x} {100*gi/tot:5.2f}% calls {c:7d} size {sz:4d} host/g {hh/max(gi,1):4.2f} '
              f'lib {",".join(other) or "-":12s} ' + ' '.join('%08x' % x for x in f))
