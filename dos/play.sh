#!/bin/sh
# dos/play.sh [-m 486|p5] [-o DIR] [-n] [ROM ...] -- an 86Box machine to
# play on, with its window: FreeDOS boots to C:\RUN, which has a .BAT per
# game (the first 8 letters of the ROM's file name) and the release DOS
# core; the ROMs are on D: (the shared ROM disk, dos/mkdisks.sh).  The
# keyboard is the controller (docs/controls.md: arrows stick, X A, C B,
# Z Z, Enter Start, Q/E L/R, IJKL C, TFGH D-pad); F10 ends a game.
#   -m  machine: 486 (i486DX2-66, 16 MiB, Cirrus GD5430: the target,
#       default) or p5 (Pentium 200, 64 MiB, S3 ViRGE/DX)
#   -o  the machine's directory (default ~/optn64-play/MACHINE, in the
#       home of whoever runs it)
#   -n  write the machine only; do not start 86Box
#   ROMs: default the four of the corpus in /home/invoice/mb
# Other users can run it from here with read/execute access only: every
# path into the tree is absolute, nothing is built (the release DOS core
# must exist), and the disks are their own (built once from the FreeDOS
# zip into their ~/.cache/optn64-dos, $O64_CACHE).
# $VOODOO=1 adds a 3dfx Voodoo (the core then draws with it), $SOUND=sb16
# (default), gus or none.  $MEM KiB overrides the memory.  86Box at $BOX,
# its ROMs at $ROMS (default the ones under /home/invoice).  It needs a display: run it in an X session on this
# machine (or ssh -X / DISPLAY=...).  The machine keeps its NVRAM, so the
# BIOS' "NVRAM checksum" prompt (press Esc or F1) comes only the first time.
set -e
T=/home/invoice/optn64			# the tree (read only)
m=486; out=""; start=1
while getopts m:o:n o; do case $o in m) m=$OPTARG;; o) out=$OPTARG;; n) start=0;; esac; done
shift $((OPTIND - 1))
MB=/home/invoice/mb
[ $# -gt 0 ] || set -- $MB/papermario.n64 $MB/marioparty.n64 $MB/oot.n64 $MB/smash.n64
out=${out:-$HOME/optn64-play/$m}
mkdir -p "$out"
out=$(cd "$out" && pwd)			# (mkdisks.sh works from the tree)
BOX=${BOX:-/home/invoice/86Box/build/src/86Box}
ROMS=${ROMS:-/home/invoice/86Box-roms}
export FREEDOS_ZIP=${FREEDOS_ZIP:-$MB/FD14-LiteUSB.zip}
export O64_CACHE=${O64_CACHE:-$HOME/.cache/optn64-dos}
core=$T/build/release/optn64-core-dos
[ -r $core ] || { echo "play.sh: no $core (make in $T)" >&2; exit 1; }
SOUND=${SOUND:-sb16}
case $SOUND in
sb16)	env="BLASTER=A220 I5 D1 H5 T6"; snd="sndcard = sb16" ;;
gus)	env="ULTRASND=240,1,1,11,7"; snd="sndcard = gus" ;;
*)	env=""; snd="" ;;
esac

# the disks: mkdisks once per ROM (each adds its ROM to the shared disk);
# the boot disk of the last one is kept, and gets one .BAT per game
export MTOOLS_SKIP_CHECK=1
bats=""
for rom; do
	rom=$(realpath "$rom")
	DOSENV="$env" $T/dos/mkdisks.sh $out "$core" "$rom" 99999999
	rname=$(sed -n 's/^O64 CORE.ELF D:\\\([^ ]*\) .*/\1/p' $out/run.bat | tr -d '\r')
	name=$(basename "$rom" | sed 's/\.[^.]*$//' | tr -cd 'A-Za-z0-9' | cut -c1-8 | tr a-z A-Z)
	{ grep '^SET ' $out/run.bat || true
	  printf 'O64 CORE.ELF D:\\%s 99999999\r\n' "$rname"; } > $out/$name.BAT
	bats="$bats $name"
done
I=$out/boot.img@@32256
{ printf '@echo off\r\necho.\r\necho optn64 on FreeDOS. Games:\r\n'
  for b in $bats; do printf 'echo   %s\r\n' "$b"; done
  printf 'echo Keys: arrows stick, X A, C B, Z Z, Enter Start, Q/E L/R,\r\n'
  printf 'echo       IJKL C buttons, TFGH D-pad, F10 ends the game.\r\n'
  printf 'echo EXIT powers the machine off (the 486 board has no APM: close\r\n'
  printf 'echo the window instead).\r\necho.\r\nCOMMAND\r\n'; } > $out/run.bat
mcopy -o -i $I $out/run.bat ::/RUN/RUN.BAT
for b in $bats; do mcopy -o -i $I $out/$b.BAT ::/RUN/$b.BAT; done
C=$(cat $out/cache)

case $m in
p5)	machine=tc430hx; family=pentium_p54c; speed=200000000; multi=3; MEM=${MEM:-65536}
	gfx=internal ;;
486)	machine=alfredo; family=i486dx2; speed=66666666; multi=2; MEM=${MEM:-16384}
	gfx=cl_gd5430_pci ;;
*)	echo "play.sh: -m 486 or p5" >&2; exit 1 ;;
esac
abs=$out
mkdir -p $out/vm
cat > $out/vm/86box.cfg <<CFG
[General]
confirm_exit = 0
confirm_reset = 0
confirm_save = 0

[Machine]
machine = $machine
cpu_family = $family
cpu_speed = $speed
cpu_multi = $multi
cpu_use_dynarec = 1
fpu_type = internal
mem_size = $MEM
time_sync = disabled

[Video]
gfxcard = $gfx
$( [ "${VOODOO:-0}" = 1 ] && echo "voodoo = 1" )

[Sound]
$snd

[Storage controllers]
hdc = internal

[Hard disks]
hdd_01_parameters = 63, 16, 65, 0, ide
hdd_01_fn = $abs/boot.img
hdd_01_ide_channel = 0:0
hdd_02_parameters = 63, 16, 1000, 0, ide
hdd_02_fn = $C/roms3.img
hdd_02_ide_channel = 0:1
CFG
echo "machine in $out (games:$bats)"
[ $start = 1 ] || { echo "start: $BOX -P $abs/vm -R $ROMS"; exit 0; }
exec "$BOX" -P "$abs/vm" -R "$ROMS"
