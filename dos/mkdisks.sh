#!/bin/sh
# dos/mkdisks.sh OUT CORE ROM FRAMES -- the disks of one DOS run; what is
# big is shared between runs (and worktrees) in $O64_CACHE
# (default ~/.cache/optn64-dos):
#   boot2.img FreeDOS 1.4 Lite ($FREEDOS_ZIP) without its packages, free
#             space zeroed, built once: FDAUTO runs C:\RUN\RUN.BAT, then
#             powers off (unless X.COM ended 86Box first)
#   roms3.img FAT32 (CHS partition type: old BIOSes have no LBA), every ROM
#             used so far once (R<hash>.N64, by path), added on first use
#             under a lock; guests only read it
#   OUT/boot.img  the run's copy of boot2.img (a few MiB on a compressing
#             file system): C:\RUN holds O64.COM X.COM CORE.ELF RUN.BAT and
#             the results the run writes (RESULT.TXT TIMES.BIN FRAME.RAW ...)
# Two disks (old BIOSes see no more): C: the run's boot disk, D: the ROMs.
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

# the boot disk, once
B=$C/boot2.img
if [ ! -f $B ]; then
	t=$C/boot.$$
	rm -rf $t && mkdir -p $t
	unzip -o -q -d $t "$FREEDOS_ZIP" FD14LITE.img
	I=$t/FD14LITE.img@@32256
	mdeltree -i $I ::/PACKAGES
	mdel -i $I ::/SETUP.BAT
	printf '@echo off\r\nSET DOSDIR=\\FREEDOS\r\nSET PATH=%%DOSDIR%%\\BIN\r\nC:\r\nCD \\RUN\r\nCALL RUN.BAT\r\nC:\r\nFDAPM POWEROFF\r\n' > $t/fdauto.bat
	mcopy -o -i $I $t/fdauto.bat ::/FDAUTO.BAT
	free=$(mdir -i $I ::/ | sed -n 's/ *bytes free.*//p' | tr -d ' ')
	dd if=/dev/zero of=$t/zero bs=65536 count=$((free / 65536 - 1)) 2>/dev/null
	mcopy -i $I $t/zero ::/ZERO.BIN
	mdel -i $I ::/ZERO.BIN
	mv $t/FD14LITE.img $B.new && mv $B.new $B
	rm -rf $t
fi

# the ROM disk (1000/16/63, ~492 MiB, sparse), the ROM in it once
N=$((1000 * 16 * 63))		# (under 1024 cylinders: old BIOSes)
R=$C/roms3.img
rname=R$(printf '%s' "$(realpath "$rom")" | md5 | cut -c1-7 | tr a-f A-F).N64
lockf -k $C/roms3.lock sh -c "
	set -e
	if [ ! -f $R ]; then
		truncate -s $((N * 512)) $R.new
		python3 dos/mbr.py $R.new $N 0x0B
		mformat -i $R.new@@1048576 -F -T $((N - 2048)) -H 2048 -h 16 -s 63 -v ROMS ::
		mv $R.new $R
	fi
	mdir -b -i $R@@1048576 ::/$rname >/dev/null 2>&1 ||
		mcopy -i $R@@1048576 '$rom' ::/$rname"

# the run's own boot disk: a copy, the run's files in C:\RUN
cp $B $d/boot.img
I=$d/boot.img@@32256
nasm -f bin ${NASMFLAGS:-} -o $d/O64.COM dos/o64.asm
nasm -f bin -o $d/X.COM dos/x.asm
mmd -i $I ::/RUN
mcopy -i $I $d/O64.COM ::/RUN/O64.COM
mcopy -i $I $d/X.COM ::/RUN/X.COM
mcopy -i $I "$core" ::/RUN/CORE.ELF
: > $d/run.bat
IFS=';'; for e in ${DOSENV:-}; do printf 'SET %s\r\n' "$e" >> $d/run.bat; done; unset IFS
printf 'O64 CORE.ELF D:\\%s %s > RESULT.TXT\r\nX\r\n' "$rname" "$frames" >> $d/run.bat
mcopy -i $I $d/run.bat ::/RUN/RUN.BAT
echo "$C" > $d/cache
