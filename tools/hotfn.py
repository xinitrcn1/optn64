#!/usr/bin/env python3
"""hotfn.py DUMPDIR/sB_ DUMPDIR/sA_ [N] -- hottest functions (profile build):
guest instructions per function, a function being the code from a jr $ra
(or nop padding) up to the next one, located in the B dump's RDRAM."""
import glob, struct, sys, collections
def load(pre):
    p = b''.join(open(f, 'rb').read() for f in sorted(glob.glob(pre + 'prof??.bin')))
    return [struct.unpack_from('<IIIIi', p, k) for k in range(0, len(p), 32)]
a, b = load(sys.argv[1]), load(sys.argv[2])
n = int(sys.argv[3]) if len(sys.argv) > 3 else 20
r = open(sys.argv[1] + 'rdram.bin', 'rb').read()
w = struct.unpack('<%dI' % (len(r) // 4), r)
def start(va):              # walk back to after the previous jr $ra + delay slot
    i = (va & 0x7FFFFF) // 4
    while i > 2 and w[i - 2] != 0x03E00008:
        i -= 1
    while w[i] == 0:
        i += 1
    return 0x80000000 + 4 * i
G = 0; F = collections.Counter(); H = collections.Counter()
for i, x in enumerate(a):
    c = x[0] - (b[i][0] if i < len(b) else 0)
    if c <= 0 or not (0x80000000 <= x[1] < 0x80800000):
        continue
    G += c * x[2]
    f = start(x[1]); F[f] += c * x[2]; H[f] += c * x[3]
for f, v in F.most_common(n):
    print(f'{f:08x}  {100 * v / G:5.2f}%  ratio {H[f] / v:5.2f}  first {w[(f & 0x7FFFFF) // 4]:08x}')
