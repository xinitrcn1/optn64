#!/usr/bin/env python3
"""
gfxreplay.py -- re-run one captured graphics task and save the result.

  build/debug/optn64 --headless ... --dump DIR --gfx-at N game.n64
  tools/gfxreplay.py DIR/sNNNNNN_gfxB_ OUT.png [FLAGS]

PREFIX names a capture (PREFIXrdram.bin + PREFIXspmem.bin; gfxA is the
first task after frame N, gfxB the second).  FLAGS (hex) switch parts of
the pipeline off: 1 alpha-coverage discard, 2 culling, 4 depth test,
8 blending.  Needs build/debug/optn64-gfxreplay and pnmtopng.
"""
import os
import struct
import subprocess
import sys

here = os.path.dirname(os.path.abspath(__file__))
exe = os.path.join(here, '..', 'build', 'debug', 'optn64-gfxreplay')
prefix, out = sys.argv[1], sys.argv[2]
flags = int(sys.argv[3], 16) if len(sys.argv) > 3 else 0
data = (open(prefix + 'rdram.bin', 'rb').read() + open(prefix + 'spmem.bin', 'rb').read()
        + struct.pack('<I', flags))
r = subprocess.run([exe], input=data, capture_output=True)
if r.returncode:
    sys.exit(f'gfxreplay failed ({r.returncode}): {r.stderr.decode(errors="replace")}')
w, h, size, addr = struct.unpack_from('<4I', r.stdout, 0)
px = r.stdout[16:]
rgb = bytearray()
for i in range(w * h):
    if size == 3:
        R, G, B = px[4 * i], px[4 * i + 1], px[4 * i + 2]
    else:
        v = px[2 * i] << 8 | px[2 * i + 1]
        R, G, B = [((v >> s) & 31) * 255 // 31 for s in (11, 6, 1)]
    rgb += bytes((R, G, B))
ppm = b'P6\n%d %d\n255\n' % (w, h) + bytes(rgb)
png = subprocess.run(['pnmtopng'], input=ppm, capture_output=True).stdout
open(out, 'wb').write(png)
print(f'{out}: {w}x{h} {"32" if size == 3 else "16"} bpp image at {addr:#x}, flags {flags:#x}')
