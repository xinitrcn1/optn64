#!/usr/bin/env python3
"""
f3dlog.py -- decode a display-list trace from `optn64 --dl-at N` (debug).

  f3dlog.py LOG [--all]

Reads lines "dl ADDR W0 W1" and prints F3DEX2 / RDP commands with their
fields.  Vertex and triangle commands are summarised unless --all.
"""
import sys

CC_A = ['COMB', 'TEX0', 'TEX1', 'PRIM', 'SHADE', 'ENV', '1', 'NOISE'] + ['0'] * 8
CC_B = ['COMB', 'TEX0', 'TEX1', 'PRIM', 'SHADE', 'ENV', 'KEYC', 'K4'] + ['0'] * 8
CC_C = ['COMB', 'TEX0', 'TEX1', 'PRIM', 'SHADE', 'ENV', 'KEYS', 'COMB_A',
        'TEX0_A', 'TEX1_A', 'PRIM_A', 'SHADE_A', 'ENV_A', 'LODF', 'PLODF', 'K5'] + ['0'] * 16
CC_D = ['COMB', 'TEX0', 'TEX1', 'PRIM', 'SHADE', 'ENV', '1', '0']
AC_ABD = ['COMB', 'TEX0', 'TEX1', 'PRIM', 'SHADE', 'ENV', '1', '0']
AC_C = ['LODF', 'TEX0', 'TEX1', 'PRIM', 'SHADE', 'ENV', 'PLODF', '0']
FMT = ['RGBA', 'YUV', 'CI', 'IA', 'I', '?5', '?6', '?7']
SIZ = ['4b', '8b', '16b', '32b']
CYC = ['1CYC', '2CYC', 'COPY', 'FILL']
BLP = ['IN', 'MEM', 'BLEND', 'FOG']
BLA = ['IN_A', 'FOG_A', 'SHADE_A', '0']
BLB = ['1-A', 'MEM_A', '1', '0']


def combine(w0, w1):
    f = lambda w, s, m: (w >> s) & m
    c0 = f'({CC_A[f(w0,20,15)]}-{CC_B[f(w1,28,15)]})*{CC_C[f(w0,15,31)]}+{CC_D[f(w1,15,7)]}'
    a0 = f'({AC_ABD[f(w0,12,7)]}-{AC_ABD[f(w1,12,7)]})*{AC_C[f(w0,9,7)]}+{AC_ABD[f(w1,9,7)]}'
    c1 = f'({CC_A[f(w0,5,15)]}-{CC_B[f(w1,24,15)]})*{CC_C[f(w0,0,31)]}+{CC_D[f(w1,6,7)]}'
    a1 = f'({AC_ABD[f(w1,21,7)]}-{AC_ABD[f(w1,3,7)]})*{AC_C[f(w1,18,7)]}+{AC_ABD[f(w1,0,7)]}'
    return f'c0 {c0} a0 {a0} | c1 {c1} a1 {a1}'


def othermode_l(v):
    bits = [(0x1, 'ACMP'), (0x2, 'DITHA'), (0x4, 'ZSRC_PRIM'), (0x8, 'AA'),
            (0x10, 'ZCMP'), (0x20, 'ZUPD'), (0x40, 'IMRD'), (0x80, 'CLRONCVG'),
            (0x1000, 'CVGxA'), (0x2000, 'ACVGSEL'), (0x4000, 'FORCEBL')]
    s = ' '.join(n for b, n in bits if v & b)
    zm = (v >> 10) & 3
    cyc = []
    for c in (0, 1):
        p = BLP[(v >> (30 - 2 * c)) & 3]
        a = BLA[(v >> (26 - 2 * c)) & 3]
        m = BLP[(v >> (22 - 2 * c)) & 3]
        b = BLB[(v >> (18 - 2 * c)) & 3]
        cyc.append(f'{p}*{a}+{m}*{b}')
    return f'{s} zmode{zm} bl0[{cyc[0]}] bl1[{cyc[1]}]'


def othermode_h(v):
    return (f'cyc {CYC[(v >> 20) & 3]} persp {(v >> 19) & 1} filt {(v >> 12) & 3} '
            f'tlut {(v >> 14) & 3} lod {(v >> 16) & 1}')


def main():
    om_l = om_h = 0
    show_all = '--all' in sys.argv
    tris = 0
    for line in open(sys.argv[1]):
        if line.startswith('dl end'):
            print('---- end of task')
            continue
        if not line.startswith('dl '):
            continue
        _, a, w0, w1 = line.split()
        w0, w1 = int(w0, 16), int(w1, 16)
        op = w0 >> 24
        if op in (0x05, 0x06, 0x07, 0x01) and not show_all:
            if op == 0x01:
                if tris:
                    print(f'      ... {tris} triangle commands')
                    tris = 0
                print(f'{a} VTX n={(w0 >> 12) & 0xFF} end={(w0 >> 1) & 0x7F} @{w1:08x}')
            else:
                tris += 1
            continue
        if tris:
            print(f'      ... {tris} triangle commands')
            tris = 0
        name = {0xDE: 'DL', 0xDF: 'ENDDL', 0xDA: 'MTX', 0xD8: 'POPMTX', 0xD9: 'GEOM',
                0xDB: 'MOVEWORD', 0xDC: 'MOVEMEM', 0xD7: 'TEXTURE', 0xE1: 'HALF1',
                0xF1: 'HALF2', 0xE4: 'TEXRECT', 0xE5: 'TEXRECTFLIP', 0xE6: 'LOADSYNC',
                0xE7: 'PIPESYNC', 0xE8: 'TILESYNC', 0xE9: 'FULLSYNC', 0xED: 'SCISSOR',
                0xEE: 'PRIMDEPTH', 0xEF: 'OTHERMODE', 0xF0: 'LOADTLUT', 0xF2: 'TILESIZE',
                0xF3: 'LOADBLOCK', 0xF4: 'LOADTILE', 0xF5: 'SETTILE', 0xF6: 'FILLRECT',
                0xF7: 'FILLCOLOR', 0xF8: 'FOGCOLOR', 0xF9: 'BLENDCOLOR', 0xFA: 'PRIMCOLOR',
                0xFB: 'ENVCOLOR', 0xFC: 'COMBINE', 0xFD: 'SETTIMG', 0xFE: 'SETZIMG',
                0xFF: 'SETCIMG', 0xE2: 'OTHERMODE_L', 0xE3: 'OTHERMODE_H'}.get(op, f'op{op:02x}')
        extra = ''
        if op == 0xFC:
            extra = combine(w0 & 0xFFFFFF, w1)
        elif op in (0xE2, 0xE3):
            ln = (w0 & 0xFF) + 1
            sh = 32 - ((w0 >> 8) & 0xFF) - ln
            mask = ((1 << ln) - 1) << sh
            if op == 0xE2:
                om_l = (om_l & ~mask) | (w1 & mask)
                extra = othermode_l(om_l)
            else:
                om_h = (om_h & ~mask) | (w1 & mask)
                extra = othermode_h(om_h)
        elif op == 0xEF:
            om_h, om_l = w0 & 0xFFFFFF, w1
            extra = othermode_h(om_h) + ' / ' + othermode_l(om_l)
        elif op in (0xFD, 0xFF):
            extra = f'{FMT[(w0 >> 21) & 7]} {SIZ[(w0 >> 19) & 3]} w={(w0 & 0xFFF) + 1} @{w1:08x}'
        elif op == 0xF5:
            extra = (f'tile{(w1 >> 24) & 7} {FMT[(w0 >> 21) & 7]} {SIZ[(w0 >> 19) & 3]} '
                     f'line={(w0 >> 9) & 0x1FF} tmem={w0 & 0x1FF:#x} pal={(w1 >> 20) & 15} '
                     f'cmt={(w1 >> 18) & 3} maskt={(w1 >> 14) & 15} shiftt={(w1 >> 10) & 15} '
                     f'cms={(w1 >> 8) & 3} masks={(w1 >> 4) & 15} shifts={w1 & 15}')
        elif op in (0xF2, 0xF4, 0xF3, 0xF0):
            extra = (f'tile{(w1 >> 24) & 7} uls={(w0 >> 12) & 0xFFF} ult={w0 & 0xFFF} '
                     f'lrs={(w1 >> 12) & 0xFFF} lrt/dxt={w1 & 0xFFF}')
        elif op in (0xE4, 0xE5):
            extra = (f'tile{(w1 >> 24) & 7} ({((w1 >> 12) & 0xFFF) / 4},{(w1 & 0xFFF) / 4})-'
                     f'({((w0 >> 12) & 0xFFF) / 4},{(w0 & 0xFFF) / 4})')
        elif op == 0xF6:
            extra = (f'({((w1 >> 12) & 0xFFF) / 4},{(w1 & 0xFFF) / 4})-'
                     f'({((w0 >> 12) & 0xFFF) / 4},{(w0 & 0xFFF) / 4})')
        elif op == 0xD7:
            extra = f'tile{(w0 >> 8) & 7} on={(w0 >> 1) & 0x7F} s={w1 >> 16:#x} t={w1 & 0xFFFF:#x}'
        print(f'{a} {name:11} {w0:08x} {w1:08x} {extra}')
    if tris:
        print(f'      ... {tris} triangle commands')


main()
