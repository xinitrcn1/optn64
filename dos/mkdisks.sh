#!/bin/sh
# dos/mkdisks.sh OUT CORE ROM FRAMES -- boot + data disks for one DOS run
#   OUT/boot.img  FreeDOS ($FREEDOS_ZIP); FDAUTO runs D:\RUN.BAT, powers off
#   OUT/data.img  FAT32: O64.COM CORE.ELF GAME.N64 RUN.BAT
set -e
cd "$(dirname "$0")/.."
d=$1; core=$2; rom=$3; frames=$4
mkdir -p $d
FREEDOS_ZIP=${FREEDOS_ZIP:-$HOME/mb/FD14-LiteUSB.zip}
export MTOOLS_SKIP_CHECK=1
nasm -f bin ${NASMFLAGS:-} -o $d/O64.COM dos/o64.asm
if [ ! -f $d/boot.img ]; then
	unzip -o -q -d $d "$FREEDOS_ZIP" FD14LITE.img
	mv $d/FD14LITE.img $d/boot.img
	printf '@echo off\r\nSET DOSDIR=\\FREEDOS\r\nSET PATH=%%DOSDIR%%\\BIN\r\nD:\r\nCALL RUN.BAT\r\nC:\r\nFDAPM POWEROFF\r\n' > $d/fdauto.bat
	mcopy -o -i $d/boot.img@@32256 $d/fdauto.bat ::/FDAUTO.BAT
fi
# data disk: 1040/16/63 (~512 MiB), one FAT32 (LBA) partition from 2048
N=$((1040 * 16 * 63))
rm -f $d/data.img
truncate -s $((N * 512)) $d/data.img
python3 - $d/data.img $N <<'EOF'
import struct, sys
n = int(sys.argv[2])
def chs(l):			# 16 heads, 63 sectors
    c, r = divmod(l, 16 * 63); h, sc = divmod(r, 63)
    return bytes([h, ((c >> 2) & 0xC0) | (sc + 1), c & 0xFF])
e = b'\0' + chs(2048) + b'\x0c' + chs(n - 1) + struct.pack('<II', 2048, n - 2048)
with open(sys.argv[1], 'r+b') as f:
    f.seek(446); f.write(e)
    f.seek(510); f.write(b'\x55\xaa')
EOF
mformat -i $d/data.img@@1048576 -F -T $((N - 2048)) -H 2048 -h 16 -s 63 -v DATA ::
mcopy -i $d/data.img@@1048576 $d/O64.COM ::/O64.COM
mcopy -i $d/data.img@@1048576 "$core" ::/CORE.ELF
mcopy -i $d/data.img@@1048576 "$rom" ::/GAME.N64
# $DOSENV: environment for the run, ';'-separated (BLASTER=A220 I5 D1 H5;...)
: > $d/run.bat
IFS=';'; for e in ${DOSENV:-}; do printf 'SET %s\r\n' "$e" >> $d/run.bat; done; unset IFS
printf 'O64 CORE.ELF GAME.N64 %s > RESULT.TXT\r\n' "$frames" >> $d/run.bat
mcopy -i $d/data.img@@1048576 $d/run.bat ::/RUN.BAT
