#!/usr/bin/env python3
"""ppmdiff.py DIR_A DIR_B -- per frame dump (fNNNNNN.ppm) of two runs: the
frames that differ, pixels differing, max channel difference; then the
first differing audio sample (s16 stereo) of audio.s16."""
import glob, os, sys
def ppm(p):
    d = open(p, 'rb').read()
    f = d.split(maxsplit=4)              # P6 w h max data
    return int(f[1]), int(f[2]), f[4]
a, b = sys.argv[1], sys.argv[2]
nd = 0; frames = sorted(os.path.basename(p) for p in glob.glob(a + '/f*.ppm'))
for f in frames:
    pb = os.path.join(b, f)
    if not os.path.exists(pb):
        print(f, 'missing in', b); continue
    wa, ha, da = ppm(os.path.join(a, f)); wb, hb, db = ppm(pb)
    if (wa, ha) != (wb, hb):
        print(f, 'size', wa, ha, wb, hb); nd += 1; continue
    if da == db: continue
    nd += 1
    px = sum(1 for i in range(0, len(da), 3) if da[i:i + 3] != db[i:i + 3])
    mx = max(abs(x - y) for x, y in zip(da, db))
    print(f'{f}  pixels {px:6d} of {wa * ha}  max {mx}')
print(f'{nd} of {len(frames)} frames differ')
sa = open(a + '/audio.s16', 'rb').read(); sb = open(b + '/audio.s16', 'rb').read()
n = min(len(sa), len(sb)); i = next((k for k in range(0, n, 4) if sa[k:k + 4] != sb[k:k + 4]), None)
print('audio', len(sa), len(sb), 'identical' if i is None and len(sa) == len(sb) else f'first difference at stereo sample {i // 4 if i is not None else n // 4}')
