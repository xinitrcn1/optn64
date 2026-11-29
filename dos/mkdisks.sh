#!/bin/sh
# dos/mkdisks.sh OUT CORE ROM FRAMES -- the disks of one DOS run; the big
# ones are shared between runs (and worktrees) in $O64_CACHE
# (default ~/.cache/optn64-dos):
#   boot.img  FreeDOS 1.4 Lite ($FREEDOS_ZIP), built once: FDAUTO runs
#             E:\RUN.BAT, then powers off (unless X.COM ended 86Box first)
#   roms.img  FAT32, every ROM used so far once (R<hash>.N64, by path),
#             added on first use under a lock; guests only read it
#   OUT/out.img  32 MiB, per run: O64.COM X.COM CORE.ELF RUN.BAT, and the
#             results the run writes (RESULT.TXT TIMES.BIN FRAME.RAW ...)
# Drives in the guest: C: boot, D: ROMs, E: the run.
#   $DOSENV: environment for the run, ';'-separated (BLASTER=A220 I5 D1 H5;...)
#   $NASMFLAGS: for the loader (-DO64DBG -DWATCHDOG -DRING0)
set -e
cd "$(dirname "$0")/.."
d=$1; core=$2; rom=$3; frames=$4
mkdir -p $d
FREEDOS_ZIP=${FREEDOS_ZIP:-$HOME/mb/FD14-LiteUSB.zip}
C=${O64_CACHE:-$HOME/.cache/optn64-dos}
mkdir -p $C
export MTOOLS_SKIP_CHECK=1

# mbr IMG SECTORS -- one FAT (LBA) partition from sector 2048, CHS 16/63
mbr() {
	python3 - "$1" "$2" <<'EOF'
import struct, sys
n = int(sys.argv[2])
def chs(l):
    c, r = divmod(l, 16 * 63); h, sc = divmod(r, 63)
    return bytes([h, ((c >> 2) & 0xC0) | (sc + 1), c & 0xFF])
e = b'\0' + chs(2048) + b'\x0c' + chs(n - 1) + struct.pack('<II', 2048, n - 2048)
with open(sys.argv[1], 'r+b') as f:
    f.seek(446); f.write(e)
    f.seek(510); f.write(b'\x55\xaa')
EOF
}

# the boot disk, once
if [ ! -f $C/boot.img ]; then
	t=$C/boot.img.$$
	rm -rf $t.d && mkdir -p $t.d
	unzip -o -q -d $t.d "$FREEDOS_ZIP" FD14LITE.img
	printf '@echo off\r\nSET DOSDIR=\\FREEDOS\r\nSET PATH=%%DOSDIR%%\\BIN\r\nE:\r\nCALL RUN.BAT\r\nC:\r\nFDAPM POWEROFF\r\n' > $t.d/fdauto.bat
	mcopy -o -i $t.d/FD14LITE.img@@32256 $t.d/fdauto.bat ::/FDAUTO.BAT
	mv $t.d/FD14LITE.img $C/boot.img.new && mv $C/boot.img.new $C/boot.img
	rm -rf $t.d
fi

# the ROM, once in the shared image (1040/16/63, ~512 MiB, sparse)
N=$((1040 * 16 * 63))
rname=R$(printf '%s' "$(realpath "$rom")" | md5 | cut -c1-7 | tr a-f A-F).N64
if [ ! -f $C/roms.img ]; then
	lockf -k $C/roms.lock sh -c "[ -f $C/roms.img ] || {
		truncate -s $((N * 512)) $C/roms.img.new &&
		python3 - $C/roms.img.new $N <<'EOF'
import struct, sys
n = int(sys.argv[2])
def chs(l):
    c, r = divmod(l, 16 * 63); h, sc = divmod(r, 63)
    return bytes([h, ((c >> 2) & 0xC0) | (sc + 1), c & 0xFF])
e = b'\0' + chs(2048) + b'\x0c' + chs(n - 1) + struct.pack('<II', 2048, n - 2048)
with open(sys.argv[1], 'r+b') as f:
    f.seek(446); f.write(e)
    f.seek(510); f.write(b'\x55\xaa')
EOF
		mformat -i $C/roms.img.new@@1048576 -F -T $((N - 2048)) -H 2048 -h 16 -s 63 -v ROMS :: &&
		mv $C/roms.img.new $C/roms.img; }"
fi
lockf -k $C/roms.lock sh -c "mdir -b -i $C/roms.img@@1048576 ::/$rname >/dev/null 2>&1 ||
	mcopy -i $C/roms.img@@1048576 '$rom' ::/$rname"

# the run's own disk (65/16/63, ~32 MiB)
M=$((65 * 16 * 63))
rm -f $d/out.img
truncate -s $((M * 512)) $d/out.img
mbr $d/out.img $M
mformat -i $d/out.img@@1048576 -T $((M - 2048)) -H 2048 -h 16 -s 63 -v RUN ::
nasm -f bin ${NASMFLAGS:-} -o $d/O64.COM dos/o64.asm
nasm -f bin -o $d/X.COM dos/x.asm
mcopy -i $d/out.img@@1048576 $d/O64.COM ::/O64.COM
mcopy -i $d/out.img@@1048576 $d/X.COM ::/X.COM
mcopy -i $d/out.img@@1048576 "$core" ::/CORE.ELF
: > $d/run.bat
IFS=';'; for e in ${DOSENV:-}; do printf 'SET %s\r\n' "$e" >> $d/run.bat; done; unset IFS
printf 'O64 CORE.ELF D:\\%s %s > RESULT.TXT\r\nX\r\n' "$rname" "$frames" >> $d/run.bat
mcopy -i $d/out.img@@1048576 $d/run.bat ::/RUN.BAT
echo "$C" > $d/cache
