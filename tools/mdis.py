#!/usr/bin/env python3
"""mdis.py RDRAM.bin START END -- list MIPS words with op names (jitprof decoder)"""
import os, struct, sys
here = os.path.dirname(os.path.abspath(__file__))
src = open(os.path.join(here, 'jitprof.py')).read().replace('\nmain()\n', '\n')
g = {'__file__': os.path.join(here, 'jitprof.py'), '__name__': 'jp'}
argv, sys.argv = sys.argv, ['jitprof']
exec(compile(src, 'jitprof.py', 'exec'), g)
sys.argv = argv
r = open(sys.argv[1], 'rb').read()
a, e = int(sys.argv[2], 16), int(sys.argv[3], 16)
while a < e:
    w = struct.unpack_from('<I', r, a & 0x7FFFFF)[0]
    print(f'{a:08x}  {w:08x}  {g["dis"](w)}')
    a += 4
