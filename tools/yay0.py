#!/usr/bin/env python3
"""yay0.py IN OUT -- decode a Yay0 blob dumped from word-native RDRAM (IN)
and compare with the native decoder's output (OUT, word-native too)."""
import sys
def unswz(b):                       # word-native -> big-endian byte order
    b = b[:len(b) // 4 * 4]
    return bytes(b[i ^ 3] for i in range(len(b)))
src = unswz(open(sys.argv[1], 'rb').read())
raw = open(sys.argv[2], 'rb').read()
be = lambda o: int.from_bytes(src[o:o + 4], 'big')
assert src[:4] == b'Yay0', src[:4]
size, lo, co = be(4), be(8), be(12)
out = bytearray(); mo = 16; bits = 0; mask = 0
while len(out) < size:
    if bits == 0:
        mask = be(mo); mo += 4; bits = 32
    if mask & 0x80000000:
        out.append(src[co]); co += 1
    else:
        l = int.from_bytes(src[lo:lo + 2], 'big'); lo += 2
        n = l >> 12; p = len(out) - (l & 0xFFF) - 1
        if n == 0:
            n = src[co] + 18; co += 1
        else:
            n += 2
        for _ in range(n):
            out.append(out[p]); p += 1
    mask = (mask << 1) & 0xFFFFFFFF; bits -= 1
off = int(sys.argv[3], 0) & 3 if len(sys.argv) > 3 else 0
nat = unswz(raw)[off:off + size]
bad = sum(1 for a, b in zip(out, nat) if a != b) + abs(len(out[:size]) - len(nat))
print(f'size {size:#x}: {"OK" if bad == 0 else f"{bad} bytes differ"}')
