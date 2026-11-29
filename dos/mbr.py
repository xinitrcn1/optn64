#!/usr/bin/env python3
"""mbr.py IMG SECTORS TYPE -- one partition of TYPE (0x0B FAT32 CHS, 0x06
FAT16, 0x0C FAT32 LBA) from sector 2048 to the end, CHS for 16 heads and
63 sectors (dos/mkdisks.sh)"""
import struct, sys
n, typ = int(sys.argv[2]), int(sys.argv[3], 0)
def chs(l):
    c, r = divmod(l, 16 * 63); h, s = divmod(r, 63)
    return bytes([h, ((c >> 2) & 0xC0) | (s + 1), c & 0xFF])
e = b'\0' + chs(2048) + bytes([typ]) + chs(n - 1) + struct.pack('<II', 2048, n - 2048)
with open(sys.argv[1], 'r+b') as f:
    f.seek(446); f.write(e)
    f.seek(510); f.write(b'\x55\xaa')
