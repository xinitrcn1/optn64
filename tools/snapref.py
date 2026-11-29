#!/usr/bin/env python3
"""Extract snapper64 reference images from its ROM.

snapper64 (github.com/HailToDodongo/snapper64) keeps one hardware dump per
assertion in rom:/tests.pack (each a libdragon asset, Shrinkler-compressed,
level 3) indexed by rom:/tests.pack.idx.  This decodes them on the host so
the LLE RDP can be compared pixel by pixel without trusting the emulated
CPU.  The decoder follows libdragon src/compress/shrinkler_dec.c
(Shrinkler by Aske Simon Christensen; libdragon port).

usage: snapref.py ROM GROUP_TEST_NN OUT.bin     (e.g. 271F815C_67DD7053_01)
       snapref.py ROM --list
"""
import struct, sys

def shrinkler(data, size):
    ctx = [0x8000] * (1 + 4 * 256)
    pos = 0
    def rd32():
        nonlocal pos
        v = 0
        for _ in range(4):
            v = (v << 8) | (data[pos] if pos < len(data) else 0)
            pos += 1
        return v
    st = {'size': 0x8000, 'val': rd32() << 31, 'left': 1}
    M64 = (1 << 64) - 1
    def bit(ci):
        while st['size'] < 0x8000:
            if st['left'] == 0:
                st['val'] |= rd32()
                st['left'] = 32
            st['left'] -= 1
            st['size'] <<= 1
            st['val'] = (st['val'] << 1) & M64
        p = ctx[ci]
        v = st['val'] >> 48
        th = (st['size'] * p) >> 16
        if v >= th:
            st['val'] -= th << 48
            st['size'] -= th
            ctx[ci] = p - (p >> 4)
            return 0
        st['size'] = th
        ctx[ci] = p + (0xFFFF >> 4) - (p >> 4)
        return 1
    def lz(c):
        return bit(1 + c)
    def number(group):
        base = 1 + (group << 8)
        i = 0
        while bit(base + i * 2 + 2):
            i += 1
        n = 1
        while i >= 0:
            n = (n << 1) | bit(base + i * 2 + 1)
            i -= 1
        return n
    out = bytearray()
    ref = False
    prev_ref = False
    off = 0
    while len(out) < size:
        if not ref:
            par = len(out) & 1
            c = 1
            for _ in range(8):
                c = (c << 1) | lz((par << 8) | c)
            out.append(c & 0xFF)
            prev_ref = False
        else:
            rep = False
            if not prev_ref:
                rep = lz(-1)
            if not rep:
                off = number(2) - 2
                if off == 0:
                    break
            n = number(3)
            for _ in range(n):
                out.append(out[-off])
            prev_ref = True
        ref = lz((len(out) & 1) << 8)
    return bytes(out[:size])

def asset(rom, at):
    assert rom[at:at + 3] == b'DCA', hex(at)
    algo, flags, cmp_size, orig, margin = struct.unpack('>HHIII', rom[at + 4:at + 20])
    body = rom[at + 20:at + 20 + cmp_size]
    if algo == 0:
        return body[:orig]
    assert algo == 3, algo
    return shrinkler(body, orig)

def dfs_file(rom, name):
    i = rom.find(name.encode() + b'\0')
    assert i >= 0, name
    j = rom.find(b'DCA3', i)
    return j

def main():
    rom = open(sys.argv[1], 'rb').read()
    idx_at = dfs_file(rom, 'tests.pack.idx')
    idx = asset(rom, idx_at)
    n = struct.unpack('>I', idx[:4])[0]
    ents = [struct.unpack('>III', idx[4 + 12 * k:16 + 12 * k]) for k in range(n)]
    pack_at = dfs_file(rom, 'tests.pack')
    if sys.argv[2] == '--list':
        for g, t, o in ents[:50]:
            print('%08X_%08X %08x' % (g, t, o))
        print(n, 'entries, pack at', hex(pack_at))
        return
    g, t, a = sys.argv[2].split('_')
    g, t, a = int(g, 16), int(t, 16), int(a)
    k = next(k for k, e in enumerate(ents) if e[0] == g and e[1] == t) + a - 1
    off = ents[k][2] & 0x7FFFFFFF
    data = asset(rom, pack_at + off)
    open(sys.argv[3], 'wb').write(data)
    print('wrote', len(data), 'bytes')

if __name__ == '__main__':
    main()

def index(rom):
    idx = asset(rom, dfs_file(rom, 'tests.pack.idx'))
    n = struct.unpack('>I', idx[:4])[0]
    return [struct.unpack('>III', idx[4 + 12 * k:16 + 12 * k]) for k in range(n)], dfs_file(rom, 'tests.pack')
