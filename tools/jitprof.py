#!/usr/bin/env python3
"""
jitprof.py -- guest/host instruction ratio from a profile build dump.

    make PROFILE=1
    build/prof/optn64 --headless --nopace --frames N --state-at A --state-at B \\
        --dump DIR game.n64
    tools/jitprof.py DIR/sB_ [DIR/sA_] [--top K] [--pairs] [--blocks]

Every block exit of compiled code owns a record {count, block vaddr, guest
instructions, fast-path host instructions, plog index}: a path from the
block start to that exit.  Host instructions are those of the templates'
fast paths (genrec.py fast_count); helper calls count as one instruction
and the time spent in helpers is not included.  With a second (earlier)
dump the counts are differenced, so the result covers frames A..B.
"""
import collections
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
_argv, sys.argv = sys.argv, ['genrec']
import importlib.util
spec = importlib.util.spec_from_file_location('genrec_mod', os.path.join(
    os.path.dirname(os.path.abspath(__file__)), 'genrec.py'))
src = open(spec.origin).read().replace('\nmain()\n', '\n')
genrec = {}
exec(compile(src, spec.origin, 'exec'), genrec)
sys.argv = _argv


def load_tables():
    _, ops, _ = genrec['parse_spec'](os.path.join(
        os.path.dirname(os.path.abspath(__file__)), 'mips.spec'))
    tabs = {t: ['?'] * n for t, n in genrec['TABLES'].items()}
    for e in ops:
        if e['index'] >= 0:
            tabs[e['table']][e['index']] = e['name']
    return tabs


TABS = load_tables()


def opname(w):
    op = w >> 26
    if w == 0:
        return 'NOP'
    if op == 0:
        return TABS['special'][w & 63]
    if op == 1:
        return TABS['regimm'][(w >> 16) & 31]
    if op == 16:
        rs = (w >> 21) & 31
        return TABS['cop0co'][w & 63] if rs & 16 else TABS['cop0'][rs]
    if op == 17:
        rs = (w >> 21) & 31
        t = {8: None, 16: 'cop1S', 17: 'cop1D', 20: 'cop1W', 21: 'cop1L'}.get(rs, 'cop1')
        if rs == 8:
            return TABS['bc1'][(w >> 16) & 3]
        return TABS[t][w & 63] if t != 'cop1' else TABS['cop1'][rs]
    return TABS['primary'][op]


def dis(w):
    n = opname(w)
    rs, rt, rd = (w >> 21) & 31, (w >> 16) & 31, (w >> 11) & 31
    imm = w & 0xFFFF
    return f'{n:8} rs={rs:2} rt={rt:2} rd={rd:2} imm={imm:04x}'


def load(prefix):
    import glob
    p = b''.join(open(f, 'rb').read() for f in sorted(glob.glob(prefix + 'prof??.bin')))
    g = b''.join(open(f, 'rb').read() for f in sorted(glob.glob(prefix + 'plog??.bin')))
    recs = [struct.unpack_from('<IIIIiIII', p, k) for k in range(0, len(p), 32)]
    words = struct.unpack(f'<{len(g) // 4}I', g)
    return recs, words


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    opts = {a for a in sys.argv[1:] if a.startswith('--')}
    top = 30
    for a in sys.argv[1:]:
        if a.startswith('--top='):
            top = int(a[6:])
    recs, words = load(args[0])
    if len(args) > 1:
        old, _ = load(args[1])
        recs = [(r[0] - (old[i][0] if i < len(old) else 0),) + r[1:]
                for i, r in enumerate(recs)]
    G = H = 0
    ops = collections.Counter()
    pairs = collections.Counter()
    blocks = collections.Counter()
    bhost = collections.Counter()
    bdesc = {}
    cat = [0, 0, 0]
    for cnt, va, cyc, host, li, ct, cw, ce in recs:
        if cnt <= 0:
            continue
        G += cnt * cyc
        H += cnt * host
        cat[0] += cnt * ct
        cat[1] += cnt * cw
        cat[2] += cnt * ce
        blocks[(va, cyc)] += cnt * cyc
        bhost[(va, cyc)] += cnt * host
        bdesc[(va, cyc)] = (li, cnt)
        if li >= 0:
            ws = words[li:li + cyc]
            for k, w in enumerate(ws):
                ops[opname(w)] += cnt
                if k + 1 < len(ws):
                    pairs[(opname(w), opname(ws[k + 1]))] += cnt
    print(f'guest {G}  host {H}  host/guest {H / max(G, 1):.3f}')
    g = max(G, 1)
    print(f'per guest insn: templates {cat[0] / g:.3f}  cache moves {cat[1] / g:.3f}  '
          f'edges {cat[2] / g:.3f}  opt code {(H - sum(cat)) / g:.3f}')
    print(f'\nguest ops (dynamic share):')
    for n, c in ops.most_common(top):
        print(f'  {n:10} {100 * c / G:6.2f}%')
    if '--pairs' in opts:
        print('\nadjacent pairs:')
        for (a, b), c in pairs.most_common(top):
            print(f'  {a:8} {b:8} {100 * c / G:6.2f}%')
    if '--blocks' in opts:
        print('\nhot paths (share of guest insns, host/guest):')
        for k, c in blocks.most_common(top):
            li, cnt = bdesc[k]
            print(f'\n  {k[0]:08x} +{k[1]} insns  x{cnt}  {100 * c / G:.2f}%  '
                  f'ratio {bhost[k] / c:.2f}')
            if li >= 0:
                for j, w in enumerate(words[li:li + k[1]]):
                    print(f'      {k[0] + 4 * j:08x}  {w:08x}  {dis(w)}')


main()
