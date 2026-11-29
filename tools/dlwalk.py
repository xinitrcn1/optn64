#!/usr/bin/env python3
"""
dlwalk.py -- walk the F3DEX2 display list of a graphics capture.

  dlwalk.py DIR/sNNNNNN_gfxB_ | f3dlog.py /dev/stdin [--all]

Reads PREFIXrdram.bin / PREFIXspmem.bin (host word-native dumps from
--gfx-at or the ctl `gfx` command), follows G_DL / G_ENDDL / G_BRANCH_Z
and segment moves, and prints "dl ADDR W0 W1" lines like --dl-at.
"""
import struct
import sys

prefix = sys.argv[1]
ram = open(prefix + 'rdram.bin', 'rb').read()
sp = open(prefix + 'spmem.bin', 'rb').read()
rd = lambda b, a: struct.unpack_from('<I', b, a & ~3)[0]
seg = [0] * 16
half = 0


def phys(a):
    return (seg[(a >> 24) & 15] + (a & 0xFFFFFF)) & 0x7FFFFF


pc = phys(rd(sp, 0xFC0 + 0x30))
stack = []
n = 0
while n < 200000:
    w0, w1 = rd(ram, pc), rd(ram, pc + 4)
    print(f'dl {pc:08x} {w0:08x} {w1:08x}')
    n += 1
    op = w0 >> 24
    pc += 8
    if op == 0xDB and (w0 >> 16) & 0xFF == 6:      # G_MOVEWORD G_MW_SEGMENT
        seg[((w0 & 0xFFFF) >> 2) & 15] = w1 & 0xFFFFFF
    elif op == 0xDE:                                 # G_DL
        if not (w0 >> 16) & 0xFF:
            stack.append(pc)
        pc = phys(w1)
    elif op == 0xE1:                                 # G_RDPHALF_1 (branch target)
        half = w1
    elif op == 0x04:                                 # G_BRANCH_Z: taken, as in gfx.s
        pc = phys(half)
    elif op == 0xDF:                                 # G_ENDDL
        if not stack:
            break
        pc = stack.pop()
