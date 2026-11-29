#!/usr/bin/env python3
"""pathlen.py RDRAM.bin ENTRY [BRANCH=t|n ...] -- guest instructions the
recompiler charges for one path through a leaf routine: every word from
ENTRY to its jr $ra, a branch and its delay slot counted together (a
likely branch's skipped slot too, as the unit compiler charges it).
Branches not listed: 'beq/b $0,$0' and j are taken, others an error."""
import struct, sys
r = open(sys.argv[1], 'rb').read()
w = lambda a: struct.unpack_from('<I', r, a & 0x7FFFFF)[0]
pc = int(sys.argv[2], 16)
out = {int(k, 16): v == 't' for k, v in (x.split('=') for x in sys.argv[3:])}
n = 0; seen = []
while True:
    x = w(pc); op = x >> 26
    br = None
    if x == 0x03E00008:
        n += 2; break
    if op == 2:
        br = True; tgt = (pc & 0xF0000000) | ((x & 0x03FFFFFF) << 2)
    elif op in (4, 5, 6, 7, 0x14, 0x15, 0x16, 0x17) or (op == 0x11 and (x >> 21) & 31 == 8) or op == 1:
        tgt = pc + 4 + ((x & 0xFFFF) ^ 0x8000) - 0x8000 << 0
        tgt = pc + 4 + 4 * (((x & 0xFFFF) ^ 0x8000) - 0x8000)
        if op == 4 and (x >> 16) & 0x3FF == 0:   # beq $0, $0
            br = True
        elif pc in out:
            br = out[pc]
        else:
            sys.exit(f'branch at {pc:08x} ({x:08x}): outcome needed')
    if br is None:
        n += 1; pc += 4; continue
    n += 2; seen.append(f'{pc:08x}{"T" if br else "N"}')
    pc = tgt if br else pc + 8
print(n, ' '.join(seen))
