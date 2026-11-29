#!/usr/bin/env python3
"""Run PeterLemon's N64 test ROMs (github.com/PeterLemon/N64) on the LLE core
and compare each final screen with the reference screenshot beside it.

usage: kromrun.py DIR [FRAMES] [FILTER]   (DIR e.g. ~/ref/peterlemon/CPUTest)
Writes work/krom/<name>.ppm and prints one line per ROM: the share of
pixels matching the reference and the count of "red" (failure-text) pixels.
"""
import os, struct, subprocess, sys, zlib

HERE = os.path.dirname(os.path.abspath(__file__))
EMU = os.path.join(HERE, '..', 'build', 'debug', 'optn64-lle')
OUT = os.path.join(HERE, '..', 'work', 'krom')

def png(path):
    d = open(path, 'rb').read()
    assert d[:8] == b'\x89PNG\r\n\x1a\n'
    pos, idat, w = 8, b'', 0
    while pos < len(d):
        n, t = struct.unpack('>I4s', d[pos:pos + 8])
        c = d[pos + 8:pos + 8 + n]
        if t == b'IHDR':
            w, h, depth, ctype = struct.unpack('>IIBB', c[:10])
        elif t == b'IDAT':
            idat += c
        elif t == b'PLTE':
            pal = [c[i:i + 3] for i in range(0, len(c), 3)]
        pos += 12 + n
    raw = zlib.decompress(idat)
    bpp = {2: 3, 6: 4, 0: 1, 3: 1, 4: 2}[ctype]
    stride = w * bpp
    rows, prev, p = [], bytearray(stride), 0
    for y in range(h):
        f = raw[p]; line = bytearray(raw[p + 1:p + 1 + stride]); p += 1 + stride
        for i in range(stride):
            a = line[i - bpp] if i >= bpp else 0
            b = prev[i]; c = prev[i - bpp] if i >= bpp else 0
            if f == 1: line[i] = (line[i] + a) & 255
            elif f == 2: line[i] = (line[i] + b) & 255
            elif f == 3: line[i] = (line[i] + ((a + b) >> 1)) & 255
            elif f == 4:
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                pr = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                line[i] = (line[i] + pr) & 255
        rows.append(bytes(line)); prev = line
    px = []
    for r in rows:
        for x in range(w):
            if ctype == 3:
                px.append(tuple(pal[r[x]]))
            elif ctype == 0:
                px.append((r[x],) * 3)
            else:
                px.append(tuple(r[x * bpp:x * bpp + 3]))
    return w, h, px

def ppm(path):
    d = open(path, 'rb').read()
    parts = d.split(b'\n', 3)
    w, h = map(int, parts[1].split())
    b = parts[3]
    return w, h, [tuple(b[i:i + 3]) for i in range(0, w * h * 3, 3)]

def run(rom, frames, shot):
    home = os.path.join(OUT, 'h')
    os.makedirs(home, exist_ok=True)
    for f in os.listdir(home):
        p = os.path.join(home, f)
        if os.path.isfile(p): os.remove(p)
    ctl = 'run %d\nshot %s\nquit\n' % (frames, shot)
    subprocess.run([EMU, '--headless', '--nopace', '--ctl', rom], input=ctl.encode(),
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                   env=dict(os.environ, HOME=home), timeout=240)

def fails(w, h, px):
    # red (FAIL) label pixels in the result column, below the header row
    n = 0
    for y in range(16, h):
        for x in range(int(w * 0.8), w):
            r, g, b = px[y * w + x]
            if r > 160 and g < 80 and b < 80: n += 1
    return n

def main():
    root = os.path.expanduser(sys.argv[1])
    frames = int(sys.argv[2]) if len(sys.argv) > 2 else 120
    filt = sys.argv[3] if len(sys.argv) > 3 else ''
    os.makedirs(OUT, exist_ok=True)
    good = 0; n = 0
    for dp, dn, fn in sorted(os.walk(root)):
        for f in sorted(fn):
            if not f.upper().endswith('.N64') or filt not in f: continue
            name = f[:-4]
            ref = os.path.join(dp, name + '.png')
            shot = os.path.join(OUT, name + '.ppm')
            try:
                run(os.path.join(dp, f), frames, shot)
                w, h, got = ppm(shot)
            except Exception as e:
                print('%-28s no picture (%s)' % (name, type(e).__name__)); n += 1; continue
            n += 1
            line = '%-28s' % name
            fo = fails(w, h, got)
            if os.path.exists(ref):
                rw, rh, rp = png(ref)
                fr = fails(rw, rh, rp)
                line += ' FAIL px ours %5d ref %5d %s' % (fo, fr, 'SAME' if (fo == 0) == (fr == 0) else 'DIFF')
                if rw == w:			# compare the rows both have
                    m = min(rh, h) * w
                    same = sum(1 for a, b in zip(got[:m], rp[:m]) if a == b)
                    line += '  match %6.2f%%' % (100.0 * same / m)
                    if rh != h: line += ' (%d vs %d rows)' % (h, rh)
                    if same == m: good += 1
                else:
                    line += '  ref %dx%d vs %dx%d' % (rw, rh, w, h)
            print(line, flush=True)
    print('exact matches: %d of %d' % (good, n))

if __name__ == '__main__':
    main()
