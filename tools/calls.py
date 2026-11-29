#!/usr/bin/env python3
"""calls.py DUMPDIR/sB_ DUMPDIR/sA_ [N] -- most called guest functions
(profile build): executions of jal by target between dumps A and B, with
the target's entry block executions (every way in: jal, jalr, hooks'
callers), its size (to its first jr $ra) and first words.  A hooked
routine's entry record charges its native's guest count, so jals in the
guest code after a hooked entry count as executed: 'entries' is the
reliable figure."""
import glob, struct, sys, collections
def load(pre):
    p = b''.join(open(f, 'rb').read() for f in sorted(glob.glob(pre + 'prof??.bin')))
    return [struct.unpack_from('<IIIIi', p, k) for k in range(0, len(p), 32)]
a, b = load(sys.argv[1]), load(sys.argv[2])
n = int(sys.argv[3]) if len(sys.argv) > 3 else 30
r = open(sys.argv[1] + 'rdram.bin', 'rb').read()
w = struct.unpack('<%dI' % (len(r) // 4), r)
def word(va): return w[(va & 0x7FFFFF) // 4]
def ctl(v):                 # a branch or jump (its delay slot follows)
    op = v >> 26
    return op in (1, 2, 3, 4, 5, 6, 7, 0x14, 0x15, 0x16, 0x17) or \
        (op == 0 and (v & 0x3E) == 8) or (op == 0x11 and (v >> 21) & 31 == 8)
def span(x):                # words of the block (a hooked entry charges more)
    for k in range(x[2]):
        if ctl(word(x[1] + 4 * k)): return min(k + 2, x[2])
    return x[2]
C = collections.Counter(); E = collections.Counter(); G = 0
for i, x in enumerate(a):
    c = x[0] - (b[i][0] if i < len(b) and b[i][1] == x[1] else 0)
    if c <= 0 or not (0x80000000 <= x[1] < 0x80800000):
        continue
    G += c * x[2]
    if x[2]: E[x[1]] += c                 # (x[2] = 0: jr cache misses)
    for k in range(span(x)):              # a jal in the block's own words
        v = word(x[1] + 4 * k)
        if v >> 26 == 3:
            t = (x[1] & 0xF0000000) | ((v & 0x03FFFFFF) << 2)
            C[t] += c
for t, c in C.most_common(n):
    i = (t & 0x7FFFFF) // 4; j = i
    while j < len(w) - 1 and w[j] != 0x03E00008: j += 1
    print(f'{t:08x}  calls {c:8d}  entries {E[t]:8d}  size {j - i + 2:4d}  ' +
          ' '.join(f'{x:08x}' for x in w[i:i + 4]))
print('guest', G)
