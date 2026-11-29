#!/bin/sh
# dos/bench.sh [-m p5|ppro|486] [-o OUT] CORE ROM FRAMES -- run the core under
# FreeDOS in 86Box (O64.COM loader) and summarise the per-frame rdtsc times.
#   p5:   Intel TC430HX, Pentium P54C 200 MHz (the HLE target class)
#   ppro: Intel AP440FX, Pentium Pro 200 MHz
#   486:  Intel Classic/PCI (i420TX), i486DX2-66 (no TSC), 16 MiB by default
# Memory: $MEM KiB (default 262144; the target is 65536).  Hardware:
# $CFG_VIDEO (lines added to [Video], e.g. "voodoo = 1"), $CFG_SOUND (lines
# of a [Sound] section, e.g. "sndcard = sb16"), $CFG_EXTRA (raw sections
# appended, e.g. a device's own settings), $DOSENV (SET lines for RUN.BAT,
# ';'-separated, e.g. "BLASTER=A220 I5 D1 H5 T6").  Needs 86Box with
# dos/86box.patch (screenshot / key / regs commands, the 0xE9 console and
# 0xEA exit ports) at $BOX, ROMs at $ROMS.  The boot and ROM disks are
# shared (dos/mkdisks.sh, $O64_CACHE); OUT keeps out.img (the run's disk),
# vm/con.txt (the loader's console: messages, report, the core's fd 2),
# and the result files.  $REGS: CPU state into con.txt every so many s.
set -e
cd "$(dirname "$0")/.."
m=p5; out=work/dos
while getopts m:o: o; do case $o in m) m=$OPTARG;; o) out=$OPTARG;; esac; done
shift $((OPTIND - 1))
core=$1; rom=$2; frames=$3
DOSENV="O64CON=1${DOSENV:+;$DOSENV}" dos/mkdisks.sh $out "$core" "$rom" $frames
C=$(cat $out/cache)
rm -f $out/vm/con.txt
mkdir -p $out/vm
case $m in
p5)	machine=tc430hx; family=pentium_p54c; speed=200000000; multi=3 ;;
ppro)	machine=ap440fx; family=pentiumpro; speed=200000000; multi=3 ;;
486)	machine=alfredo; family=i486dx2; speed=66666666; multi=2; MEM=${MEM:-16384}
	GFXCARD=${GFXCARD:-cl_gd5430_pci} ;;	# (the board has no video of its own)
esac
MEM=${MEM:-262144}
abs=$(cd $out && pwd)
cat > $out/vm/86box.cfg <<CFG
[General]
confirm_exit = 0
confirm_reset = 0
confirm_save = 0
vid_renderer = qt_software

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
gfxcard = internal
${CFG_VIDEO}

[Sound]
${CFG_SOUND}

[Storage controllers]
hdc = internal

[Hard disks]
hdd_01_parameters = 63, 16, 65, 0, ide
hdd_01_fn = $C/boot.img
hdd_01_ide_channel = 0:0
hdd_02_parameters = 63, 16, 1040, 0, ide
hdd_02_fn = $C/roms.img
hdd_02_ide_channel = 0:1
hdd_03_parameters = 63, 16, 65, 0, ide
hdd_03_fn = $abs/out.img
hdd_03_ide_channel = 1:0

${CFG_EXTRA}
CFG
rm -rf $out/vm/screenshots
# the machine's NVRAM from the cache (86Box saves it at the 0xEA exit; a
# blank one stops the BIOS at a prompt: ESC every 4 s for a minute then)
mkdir -p $out/vm/nvr
[ -d $C/nvr-$m ] && cp $C/nvr-$m/* $out/vm/nvr/ 2>/dev/null || true
keys=""; for t in 4 8 12 16 20 24 28 32 36 40 44 48 52 56 60; do keys="$keys --key $t:01"; done
[ -d $C/nvr-$m ] && keys=""
python3 dos/run86.py $out/vm --timeout ${TIMEOUT:-3600} --shots ${SHOTS:-0} --regs ${REGS:-0} $keys --done $out/out.img:LOG.TXT || true
if [ ! -d $C/nvr-$m ] && [ -s $out/vm/con.txt ]; then
	mkdir -p $C/nvr-$m.new && cp $out/vm/nvr/* $C/nvr-$m.new/ && mv $C/nvr-$m.new $C/nvr-$m || true
fi
export MTOOLS_SKIP_CHECK=1
[ -s $out/vm/con.txt ] && tail -n ${CONLINES:-4} $out/vm/con.txt
for f in RESULT.TXT TIMES.BIN FRAME.RAW LOG.TXT DUMP.BIN; do
	mcopy -o -i $out/out.img@@1048576 ::/$f $out/$f 2>/dev/null || rm -f $out/$f
done
python3 - $out <<'PY'
import struct, sys, os
d = sys.argv[1]
r = {}
for l in open(os.path.join(d, 'RESULT.TXT'), errors='replace'):
    if '=' in l:
        k, v = l.strip().split('=', 1); r[k] = int(v, 16)
hz = (r['cal1'] - r['cal0']) / (18 * 65536 / 1193182)
t = open(os.path.join(d, 'TIMES.BIN'), 'rb').read()
ts = struct.unpack('<%dQ' % (len(t) // 8), t)
reasons = {1: 'done', 2: 'quit', 3: 'exception', 4: 'syscall', 5: 'exit', 6: 'out of memory'}
print('reason %s  code %d  frames %d  cpu %.1f MHz' % (reasons.get(r['reason'], '?'), r['code'], r['frames'], hz / 1e6))
if r['reason'] in (3, 6):
    print('exception %d err %x eip %08x cr2 %08x' % (r['vec'], r['err'], r['eip'], r['cr2']))
if len(ts) > 1:
    n = len(ts) - 1
    span = ts[-1] - ts[0]
    print('frames 1..%d: %.1f ms/frame  (%.1f fps)' % (len(ts), span / n / hz * 1e3, n * hz / span))
    h = len(ts) // 2
    if len(ts) - h > 1:
        s2 = ts[-1] - ts[h]
        print('second half: %.1f ms/frame' % (s2 / (len(ts) - 1 - h) / hz * 1e3))
PY
