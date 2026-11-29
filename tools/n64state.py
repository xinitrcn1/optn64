#!/usr/bin/env python3
"""
n64state.py -- inspect a debug state dump (build/debug ... --state-at N).

DIR/PREFIX names one dump, e.g. work/hang/s002050_ (files PREFIXrdram.bin ...).

  n64state.py DIR regs               GPRs, COP0, pc
  n64state.py DIR dis ADDR [N]       disassemble N words at a KSEG0 address
  n64state.py DIR words ADDR [N]     hex words
  n64state.py DIR find HEXWORD       addresses holding a word
  n64state.py DIR trace [N]          last N dispatched block addresses

The dump stores RDRAM word-native (little-endian dwords); this tool turns
it back into big-endian guest order.  Disassembly uses llvm-objdump with
the MIPS target (ports llvm).
"""
import os
import struct
import subprocess
import sys
import tempfile

OBJDUMP = os.environ.get('OBJDUMP', 'llvm-objdump19')
GPR = ['r0', 'at', 'v0', 'v1', 'a0', 'a1', 'a2', 'a3', 't0', 't1', 't2', 't3',
       't4', 't5', 't6', 't7', 's0', 's1', 's2', 's3', 's4', 's5', 's6', 's7',
       't8', 't9', 'k0', 'k1', 'gp', 'sp', 's8', 'ra']
C0 = {8: 'BadVAddr', 9: 'Count', 11: 'Compare', 12: 'Status', 13: 'Cause',
      14: 'EPC', 30: 'ErrorEPC'}


def rdram(d):
    raw = open(d + 'rdram.bin', 'rb').read()
    n = len(raw) // 4
    return struct.pack('>%dI' % n, *struct.unpack('<%dI' % n, raw))


def phys(a):
    return a & 0x1FFFFFFF


def main():
    d, cmd = sys.argv[1], sys.argv[2]
    if cmd == 'regs':
        c = open(d + 'cpu.bin', 'rb').read()
        g = struct.unpack_from('<64I', c, 0)
        for i in range(32):
            print(f'{GPR[i]:>3} {g[2*i+1]:08x}{g[2*i]:08x}', end='\n' if i % 4 == 3 else '  ')
        hi = struct.unpack_from('<2I', c, 256)
        lo = struct.unpack_from('<2I', c, 264)
        print(f'hi {hi[1]:08x}{hi[0]:08x}  lo {lo[1]:08x}{lo[0]:08x}')
        c0 = struct.unpack_from('<32I', c, 272 + 256)
        print('  '.join(f'{v}={c0[k]:08x}' for k, v in C0.items()))
        pc, = struct.unpack_from('<I', c, 272 + 256 + 128)
        print(f'pc {pc:08x}')
        return
    if cmd == 'trace':
        t = open(d + 'trace.bin', 'rb').read()
        ring = struct.unpack_from('<65536I', t, 0)
        pos, = struct.unpack_from('<I', t, 65536 * 4)
        n = int(sys.argv[3]) if len(sys.argv) > 3 else 64
        seq = [ring[(pos - n + i) & 0xFFFF] for i in range(n)]
        for i in range(0, n, 8):
            print(' '.join(f'{x:08x}' for x in seq[i:i + 8]))
        return
    mem = rdram(d)
    if cmd in ('dis', 'words'):
        a = int(sys.argv[3], 16)
        n = int(sys.argv[4]) if len(sys.argv) > 4 else 32
        blob = mem[phys(a):phys(a) + 4 * n]
        if cmd == 'words':
            for i in range(0, len(blob), 16):
                ws = struct.unpack_from('>%dI' % (min(16, len(blob) - i) // 4), blob, i)
                print(f'{a + i:08x}: ' + ' '.join(f'{w:08x}' for w in ws))
            return
        with tempfile.NamedTemporaryFile(suffix='.bin') as f:
            f.write(blob)
            f.flush()
            elf = f.name + '.o'
            subprocess.run(['llvm-objcopy', '-I', 'binary', '-O', 'elf32-tradbigmips',
                            '--rename-section', '.data=.text,code', f.name, elf], check=True)
            out = subprocess.run([OBJDUMP, '-d', '--triple=mips64', '--mcpu=mips3',
                                  f'--adjust-vma={a:#x}', '--no-show-raw-insn', elf],
                                 capture_output=True, text=True).stdout
            os.unlink(elf)
        import re
        for line in out.splitlines():
            m = re.match(r'\s*([0-9a-f]+):\s*(.*)$', line)
            if not m:
                continue
            off = int(m.group(1), 16)
            text = re.sub(r'\s*<_binary[^>]*>', '', m.group(2))
            # absolute targets print as offsets from the blob for branches
            text = re.sub(r'\b0x([0-9a-f]+)\b(?=$)', lambda t: t.group(0), text)
            w, = struct.unpack_from('>I', blob, off)
            print(f'{a + off:08x}: {w:08x}  {text}')
        return
    if cmd == 'find':
        w = struct.pack('>I', int(sys.argv[3], 16))
        i = mem.find(w)
        while i >= 0:
            if i % 4 == 0:
                print(f'{0x80000000 | i:08x}')
            i = mem.find(w, i + 1)
        return
    sys.exit(__doc__)


main()
