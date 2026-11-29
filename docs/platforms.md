# Platforms and targets

optn64 runs on **FreeBSD/i386** (32-bit) and on **MS-DOS** (FreeDOS) through
its own DPMI32-style loader, `dos/O64.COM`.

| Core | Host | Target machine | Baseline |
|---|---|---|---|
| HLE (`optn64-core`, `optn64-core-dos`) | FreeBSD/32, DOS | i486DX (or SX + 487), 16 MiB | `-march=i486+387`: no TSC, CPUID, CMOV, FCOMI/FUCOMI, MMX or SSE unless checked at run time |
| LLE (`optn64-core-lle`) | FreeBSD/32 | Core 2 Duo, 512 MiB, with drivers | `-march=i686` |

Only the HLE core is meant for DOS and the small machines (speed is still
a Pentium's business: 16 MiB and a 486 are what it *runs* on). The
Makefile assembles `core/common`, `core/hle` and `core/dos` with `AS_hle`
(`as --32 -march=i486+387`), so a Pentium-only instruction there fails to
assemble. Code the compiler *emits* is not checked by the assembler, so
take care there (it emits nothing past the 486).

On the 486:

- `cpu_detect` (`_start`) sets `cpu_tsc` from CPUID, if EFLAGS.ID toggles
  (early 486s have no CPUID). TSC reads are the `RDTSC` macro (the bytes)
  behind it: the debug compile-time stats. `TSCPROF` and `PHASES` need a
  TSC.
- The DOS core's clock is `dos_clock` (`core/dos/dos.s`): the TSC, or the
  loader's IRQ0 tick count plus PIT channel 0 (1193182 Hz).
- The loader uses 4 KiB pages only (no PSE), never touches CR4, and runs
  IRQ0 for the clock when there is no TSC.

## Downgrades for the Pentium baseline

These were P6 (Pentium Pro) code until the HLE target became the Pentium
(and then the 486, which needed no further changes to emitted code):

| Where | Was | Now | Cost |
|---|---|---|---|
| `tools/mips.spec` `GETHI` (64-bit high word from the tag) | `cmove` | `jne` over a `mov` | a branch per 64-bit read in templates |
| `tools/mips.spec` `C.cond.S/D` | `fucomip` | `fucomp` + `fnstsw %ax` + `sahf` | 2 more instructions, `%ax` clobbered (scratch) |
| `core/hle/opt.s` emitted 64-bit store (`sd` of a 32-bit value) | emitted `cmove` | emitted `jne +6` / `movl m32` | a branch |
| `core/hle/opt.s` native `c.cond.s` | emitted `fucomip` | emitted `fucomp` / `fnstsw %ax` / `sahf` | 2 more instructions |
| `core/hle/raster.s` `cc_eval` clamp to 0..255 | 2 × `cmov` | `sar`/`sbb` masks (branchless) | ~8 more instructions per channel |
| `core/hle/raster.s` `wrap` upper clamp | `cmovg` | a branch | a branch per wrapped coordinate |
| `core/hle/raster.s` fill mode, 16 bpp half-word by x parity | `cmovz` | `hi ^ ((hi ^ lo) & -(x & 1))` | 3 more instructions per pixel |

All of these kept bit-identical output (frames and audio) on the corpus.
The ZF/PF/CF that `fnstsw`/`sahf` give after `fucomp` are the ones
`fucomip` set (C3→ZF, C2→PF, C0→CF), so the `setcc` sequences after a
compare are unchanged.

Also to keep in mind on a P5:

- No out-of-order execution: instruction order and U/V pairing matter, and
  partial-register writes followed by full reads stall (P6 too).
- `fxch` pairs with FP instructions on the P5 (cheap); `fnstsw` stalls.
- 8 KiB L1 data cache (P54C): table sizes in the rasterizer and the
  recompiler's hot data should stay small.

## The DOS loader: `dos/O64.COM`

    O64 CORE ROM FRAMES

`dos/o64.asm` (nasm, `-f bin`) runs the i386 ELF core, normally
`optn64-core-dos`, from an i486 with an FPU and 16 MiB up. It needs FreeDOS
with HIMEMX and **no** EMM386/JEMM (the CPU must be in real mode, not
V86).

1. Real mode: CPU check (a 486: EFLAGS.AC toggles; an FPU; CPUID and the
   TSC if there), XMS 3 (HIMEMX) allocates and locks the largest block.
2. Demand paging with 4 KiB pages. The page directory maps itself at
   PD[1023] (page tables at `0xFFC00000`), the low 4 MiB are identity
   (the loader, the DMA buffer, BIOS data; user-readable). A region table
   (newest first) says what a page gets on its first touch: zeros, a
   32-bit pattern (`O64_REGION`), or file contents: the core's ELF
   segments, and the ROM (`O64_MAPROM`), word-native with its byte order
   converted per page. File pages are read in 32 KiB clusters by dropping
   to real mode for DOS (`rm_call`: BIOS interrupts and the PIC's real
   mapping back meanwhile) and returning. Frames come from the XMS block,
   a free list (`O64_DISCARD`), or by evicting ROM pages (FIFO with a
   second chance on the Accessed bit); a page that cannot get a frame
   ends the run (`reason` 6).
3. The core's layout: `0x00400000` code/data/JIT, `0x7FFF0000` RDRAM,
   `0xA4000000` SP memory; the loader adds `0xD0000000` (frame capture,
   fd 2 log, per-frame times), `0xE0000000` (the core's stack),
   `0xF0000000+` (`O64_MAPPHYS` windows, 4 KiB uncached pages).
4. The clock: the TSC (calibrated against 18 BIOS ticks), or the PIT
   (IRQ0 ticks x 65536 + channel 0; the master PIC moved to 0x20 in
   protected mode, ticks spent in real mode added from the BIOS count).
5. 32-bit protected mode, paging on; the core runs flat in **ring 3** with
   IOPL 3 (port I/O, `cli`/`sti` for drivers). Every interrupt and
   exception switches to the loader's stack (TSS), so a page fault on the
   core's stack, or below a guest `$sp` the recompiled code pushes under,
   is an ordinary page-in. Interrupts are off unless the clock needs IRQ0.

The core's three OS calls (`core/common/plat.s`, FreeBSD `int $0x80`) are
served by the loader in place of the shim (docs/ipc.md):

- `read(3)`: the `R` header, the ROM streamed from the file (a core that
  takes it with `O64_MAPROM` skips that), then one `I` message (controller
  word 0) per request.
- `write(3)`: the message stream is parsed; every `F` header is
  timestamped, frame FRAMES' payload is kept, then the run ends.
  `write(2)` (debug cores) goes to a log.
- `exit`: ends the run.

Private calls for drivers (`core/dos/dos.inc`, `o64_call` in `dos.s`):

| eax | Arguments | Returns |
|---|---|---|
| `O64_MAPPHYS` 0x6F360001 | phys, len | virtual address of the range, uncached (PCD/PWT) 4 MiB pages |
| `O64_DMABUF` 0x6F360002 | – | 64 KiB buffer, 64 KiB aligned, below 1 MiB, physical = virtual (ISA DMA, 8/16 bit); 0 if none |
| `O64_TSCHZ` 0x6F360003 | – | TSC rate in Hz (0: no TSC) |
| `O64_CLOCK` 0x6F360004 | – | address of the u64 IRQ0 tick count (no TSC: PIT, 65536 units per tick) |
| `O64_MAPROM` 0x6F360005 | virt, max | ROM size; the ROM file is paged in at `virt`, word-native (z64 / v64 converted), its pages evictable; the `R` payload is skipped |
| `O64_REGION` 0x6F360006 | virt, len, pattern | 0; pages there read as the 32-bit pattern until written (present ones are dropped first) |
| `O64_DISCARD` 0x6F360007 | virt, len | 0; whole pages in the range are dropped and their frames freed: the next touch gets the region's contents again (zeros, pattern, file) |
| `O64_MEMINFO` 0x6F360008 | – | 4 KiB frames free or evictable |
| `O64_TRAP` 0x6F360009 | virt, len | 0; touching those pages ends the run (exception report with the EIP): memory that must stay untouched |
| `O64_ATEXIT` 0x6F360010 | fn | 0; `fn` (flat, near `ret`, core segments, on the loader's 4 KiB stack: it is always mapped) is called once when the run ends, before the loader leaves protected mode: drivers stop their DMA |
| `O64_DUMP` 0x6F360011 | virt, lenp | 0; at the end the loader writes `DUMP.BIN` = `[virt, virt + *lenp)` (debug captures) |
| `O64_ENV` 0x6F360012 | – | linear (= virtual) address of the DOS environment block (`NAME=value` strings, NUL each, an empty one last): `BLASTER`, `ULTRASND`, ... |
| `O64_VBESET` 0x6F360020 | w, h | address (below 1 MiB, mapped 1:1) of `{LFB physical or 0, pitch, w, h, bpp, mode, window physical, granularity, window size}` (dwords) after setting a VBE mode w×h, direct colour, 16 bpp (else 15), with a linear framebuffer (VBE 2.0) or else a writable 64 KiB window A (VBE 1.2); 0 if none |
| `O64_VBEBANK` 0x6F360021 | bank | VBE status; window A to `bank` (granularity units, int 10h 4F05) |

The video calls (range 0x6F360020–2F; 0x6F360010–1F is sound's) need real
mode: the loader leaves the core's protected mode for them (paging off,
real-mode IDT, the DOS stack), runs the BIOS call and comes back to the
core's stack frame (`rm_call`); about 10 µs-class on hardware, so a bank
switch per 64 KiB is cheap.  After `O64_VBESET` the loader restores text
mode (int 10h AX=3) when the run ends.  86Box's S3 and Cirrus BIOSes are
VBE 1.2 (no linear framebuffer), hence the window path.

Port I/O is direct (ring 3, IOPL 3). Device IRQs stay masked while the
core runs, so drivers poll (DMA counters, status ports).

On exit (frame captured, `Q`, `exit`, or a CPU exception) the loader goes
back to real mode and writes `RESULT.TXT` (stdout: reason, frame count,
clock calibration and start/end, exception vector/error/EIP/CR2, paging
counters: pages used, faults, file pages, zero pages, evictions; `tsc`),
`TIMES.BIN` (u64 clock per frame), `FRAME.RAW` (`F` payload: u16 w, u16 h,
XRGB8888), `LOG.TXT` and `DUMP.BIN` (`O64_DUMP`, if set).

Memory: only touched pages take frames. The DOS core (`dos_early`, before
the ROM and the boot code) sizes itself to `O64_MEMINFO`: below 24 MiB the
machine has 4 MiB of RDRAM (`rdram_eff`: no Expansion Pak). Telling the
game (`osMemSize`) is not enough, since libultra probes memory: every
address path follows `rdram_eff` (the KSEG0/KSEG1 map, the TLB path,
`phys_ptr`, the recompiler's direct-access guards, unit discovery, the
libdragon boot), above it is open bus (reads 0, writes dropped), and the
loader traps it (`O64_TRAP`). That also bounds `blk_tab` (a code pointer
per RDRAM word with code). Of what remains after RDRAM and ~3 MiB of tables, half goes to
the code caches (3/4 main, 1/4 cold; `jit_lim_*` / `cold_lim_res`, from
512 KiB up to the full 16 + 16 MiB) and the rest is left to the ROM's
page cache. The software TLB tables are pattern regions (`VSLOW`), and a
code-cache flush discards `blk_tab` and the used cache pages instead of
clearing them. The loader's report lists resident pages per region (RDRAM
per MiB, the core's data as runs, to map onto symbols).

On a 486 (86Box i486DX2-66, 16 MiB, no TSC, VESA on a Cirrus GD5430;
release core, 600 frames, `dos/bench.sh -m 486`):

| | ms/frame 1–600 | second half | in use | ROM pages evicted |
|---|---|---|---|---|
| Paper Mario | 253 | 212 | 14.0 MiB | 0 |
| Mario Party 3 | 552 | 602 | 9.1 MiB | 0 |
| Ocarina of Time (PAL) | 1408 | 2114 | 14.8 MiB (all) | 640 |
| Smash Bros. | 1670 | 2065 | 14.8 MiB (all) | 71 |

OoT and Smash use every frame; their second halves are slower, most
likely from recompiling after code-cache flushes (the caches get what is
left after RDRAM and ~4.5 MiB).

### Slow machines: shortcuts

Mario Party 3 in these 600 frames is its language screen: a 320x240
frame every two fields (two graphics tasks), ~150k pixels of texture
rectangles (a full-screen CI8 background in 40 strips, text panels
blended over it, CI4 sprites), two full-screen fills, and ~32 audio voices
per audio task.  Before: TSCPROF on the P5, raster 87, present 24, audio
17, CPU and the rest ~4 of 127 ms/field; on the 486 the audio's
multiplies weigh more (86Box charges a 32-bit `imul` 30 cycles, a real 486 13-42).  After (486, debug
TSCPROF core, audio on): raster 60, audio 56, display lists 10, present
7, CPU ~25 of 158 ms/field.  What changed, exact unless said otherwise
(`work/check.sh` unchanged):

- Texture rectangles whose pixels need no per-pixel pipeline take row
  loops in `raster_texrect` (`tf_check`): 1 cycle, no depth, the combiner
  TEXEL0 as it is, or a constant colour with TEXEL0's alpha (times a
  constant), an alpha compare, and a blender that gives its input back or
  blends over memory (IN·A + MEM·(1−A)).  CI texels go through a packed
  palette (`pal16`: alpha << 24 | RGBA5551, four CI8 indices per TMEM
  word, CI4 pairs from one byte, two pixels per image word); a constant
  colour blended over memory is three lookups in per-alpha tables of the
  5-bit memory channels (`tfb_t`); 4/8-bit I/IA texels there map straight
  to an alpha (`tfa`).  The state the slow path leaves (COMB, TEXEL0) is
  set at the end.  The 3-point filter at a sample with no fraction is that
  texel (point sampling).
- 16-bit fill mode writes words (`rep stosl`); our own depth buffer's clear
  (the fill of the depth image) waits for a primitive that uses depth
  (`zc_flush`): MP3 fills the depth image every frame and never tests it.
  The decoded palette is rebuilt only after loads that may reach the TLUT
  (`tlut_gen`), not after every TMEM load.
- VESA (`vesa.s`): 16-bit rows are compared, as words, with a shadow of
  what the screen shows; only the span from the first to the last changed
  word is converted (two pixels per step) and written.
- Audio: zero samples skip their multiplies (mixer, resample taps, envelope
  mixer, ADPCM predictors); the envelope mixer recomputes its gains only
  when a volume changes and mixes with fixed gains once both ramps are
  done; ADPCM sums the residual products from per-codebook tables
  (`ad_pt`: a residual is n << k); CLEAR / DMEMMOVE / ADPCM output by words.

Switches (DOS environment; the defaults follow the machine, `quality_init`
in `core/dos/dos.s`):

| | default | effect |
|---|---|---|
| `O64NEAR=0/1` | on with 4 MiB RDRAM or no TSC | filtered tiles sampled nearest (`ras_nearest`, per prepared tile: the texel whose centre is nearest); visible: blockier magnified textures and edges of filtered sprites (OoT's title, Smash's stage objects); no change on MP3's screens, whose filtered rectangles sample whole texels |
| `O64AUDIO=1` | audio tasks not run when there is no sound card (`au_mute`) | run them anyway |
| `O64SKIP=n` | off | frame skipping (`ras_skip_n`): of every n+1 frames (a frame starts when drawing moves to another screen image) only the first is rasterized; the VESA presenter keeps the screen while the VI shows a dropped frame's image; a game that reads its screen image back sees stale contents |

`TSCPROF` builds time the phases with `dos_clock` in the DOS core, so they
work on the 486 too (the PIT: `work/tscsplit.py CON.TXT 1.193182`).

On the 486 (release core, 600 frames; "exact" = `O64AUDIO=1 O64NEAR=0`,
the same work as before; "default" = no card, so muted, and nearest):

| | before | exact | default | default + `O64SKIP=1` |
|---|---|---|---|---|
| Mario Party 3 | 552 / 602 | 154.0 / 151.6 | 93.4 / 79.4 | 66.9 / 51.7 |
| Paper Mario | 253 / 212 | 125.7 / 76.8 | 123.6 / 74.6 | |
| Ocarina of Time (PAL) | 1408 / 2114 | 1287 / 2021 | 1038 / 1565 | |
| Smash Bros. | 1670 / 2065 | 1559 / 1954 | 1134 / 1333 | |

(ms/frame, frames 1–600 / second half.)  Mario Party 3 on the P5
(TC430HX, P54C 200): 124.3 → 32.9 (exact) → 21.4 (muted), second half
17.5, about the N64's own 16.7 ms per field.  OoT's frames 300–500 load
a scene and depend on the ROM page cache: builds up to "CI8 rows ... four
indices per TMEM word" ran OoT exact at 1016 / 1478, reading half as many
file pages (36.5k vs 75.7k); frames 1–300 and 500–600 take the same time
in both.  The next commit's new path disabled, or 4 KiB of padding in its
place, still gives 1287, so the loading phase moves with the core's
layout, not with the rasterizer's work (not understood yet).

These were measured without a card (`O64AUDIO=1` synthesizing anyway):
until 23c1a14 every sound run rebooted the machine at its end (the
loader ran the drivers' `O64_ATEXIT` on an unmapped page of the core's
stack: a ring-0 page fault on its own stack). With a Sound Blaster 16
on the 486 board, Mario Party 3 frames 1–600 run at 156.8 ms/frame
(second half 154.7); without a card (audio muted, nearest texturing)
at 93.3 / 79.1.

## The DOS core: `optn64-core-dos`

The HLE sources assembled again with `--defsym DOS=1`, plus every
`core/dos/*.s` (picked up by wildcard). `_start` calls `dos_init` before
emulation. Drivers (sound, video) live in `core/dos/`.

### Sound (`core/dos/snd.s`, `sb16.s`, `gus.s`, `gusmax.s`, `dma.s`)

The core writes the audio into the sound card's DMA itself: `audio_out`
(`core/common/ai.s`, DOS core only) hands every AI buffer, converted to
host-order s16 L,R, to `snd_play`. The ring is the loader's 64 KiB DMA
buffer: 16384 stereo frames. Interrupts are off, so the play position is
polled (8237 current address, GF1 voice position).

- `P` counts frames the card has played, `W` frames written; `W - P` is
  the lead (how far the newest sample is ahead of the speaker).
- **Pacing**: before writing a buffer of `n` frames, `snd_play` waits
  until `W + n - P <= 2n` (at least 256): one buffer playing, one
  queued, like the AI's own two-entry FIFO. The audio clock then paces
  emulation; a machine slower than real time never waits.
- **Running dry** plays silence, never stale audio: the SB16 / codec
  ring is zeroed behind the card (what `P` passed); the GUS voices stop
  at the end of the uploaded data and restart there. When the data wraps
  the GUS ring, the voices loop only if the data ahead outlasts two
  recent poll gaps (then the stale DRAM past it is zeroed too), else they
  stop at the ring's end and the next poll restarts them at 0.
- **Polls**: besides every buffer, `snd_tick` (DOS core only: each
  display-list command in `gfx.s`, each slice end in `cpu.s`) polls every
  20 ms by the TSC. On the P5 a frame can take longer than the ring lasts
  (Smash: 0.85 s vs 0.51 s); without it the card would lap the ring and
  replay the last buffer before the next poll zeroed it. The TSC still
  resolves rings missed between two polls (`laps` in the header).

| Card | How | Rate |
|---|---|---|
| Sound Blaster 16 (`sb16.s`) | DSP `B6h` 16-bit stereo auto-init over the ring; 16-bit DMA (or the 8-bit channel) | DSP `41h`, exact (1000..44100) |
| GUS (`gus.s`) | two 16-bit voices panned hard L/R loop over two DRAM rings (00000h, 10000h); 8237 single transfers upload each buffer, asynchronously, 32-byte aligned | GF1 mixes at 617400/voices (14..32 voices, the largest count still at or above the AI rate); the voices' FC (1/512 steps) gives the AI rate (31995 -> 31986.6 Hz) |
| GUS MAX (`gusmax.s`) | the CS4231 codec plays the ring like the SB16 (single DMA, auto-init) | nearest crystal rate (31995 -> 32000) |

Card choice: `O64SND=off|gusmax|gus|sb16` in the DOS environment, else
the first found (GUS MAX codec, GUS, SB16). `BLASTER` (A, H, D) and
`ULTRASND` (base, DMA) give settings; else DSP resets at 220h-280h (DMA
from mixer 81h) and GF1 DRAM probes at 210h-260h (DMA 1). `O64RATE=hz`
makes the card play at another rate than the AI (pacing tests);
`O64LEAD=frames` sets the lead cap to `n + frames` (default `n`). At the
end (`O64_ATEXIT`) the card is stopped.

`DUMP.BIN` (`O64_DUMP`): a 128-byte header (driver, base, DMA, rates,
buffers, waits and TSC ticks waited, underruns, lead min/max/sum, `P`,
`W`, TSC at start/end), then in debug cores the frames the card played,
silence included (SB16/codec: the ring before it is zeroed; GUS: DRAM
read back by PIO). `work/sndcmp.py`-style check: with all-zero frames
dropped from both, the capture equals a prefix of the shim's `A` stream.

Measured (86Box P54C 200, Mario Party 3, frames 1-120):

| | ms/frame (release) | played = shim | rate by the TSC |
|---|---|---|---|
| no card | 143.1 | | |
| SB16 220h DMA 5 | 143.4 | 28149 nonzero frames, all equal | 31994.9 Hz (31995) |
| GUS 220h DMA 1 / 240h DMA 5 | 143.4 | 28542, all equal | 1017.4 Hz (1017, forced) |
| GUS MAX codec | 143.4 | 28531, all equal | 32000.0 Hz (32000) |
| Smash Bros., 300 frames (530 ms/frame), SB16 / GUS | | 10656 (capture full) / 66407, all equal | 32006.0 Hz (32006) |

The P5 runs this game slower than real time, so every buffer finds the
card dry (lead 0-32 frames before a write) and plays it at once. With the
card forced to 1000 Hz (`O64RATE`, emulation now faster than the card)
pacing holds the emulator to the audio clock: 386 / 380 ms per frame
(SB16 / GUS) = the audio's length, no underruns, lead before a write at
most one buffer (920 frames here).

86Box's own output can be recorded through OpenAL Soft's wave backend:
`ALSOFT_DRIVERS=wave ALSOFT_CONF=conf` with `[wave] file = out.wav` in
`conf` (48 kHz float). Against the debug capture, 1 s windows of the SB16's
recording correlate at 0.75-0.99 at offsets that advance in real time;
the GUS's at up to 0.9997 (86Box mixes GF1 16-bit voices from their high
bytes only, and falls behind real time with 32 voices, so the recording's
clock is not the card's).

Display: with the CPU raster kernel, `core/dos/vesa.s` shows the VI's
image on a VESA 640×480 16 (or 15) bpp mode: each RDRAM row is converted
once into a line buffer and copied (doubled for 320×240) to the linear
framebuffer or through the 64 KiB window.  It replaces the kernel's
presenter (`rk_present`, raster.s), and the `F` message then carries no
pixels (w = h = 0): the loader still timestamps it, `FRAME.RAW` is empty.
Without VBE the core runs as before (frames only to the loader).

### The 3dfx kernel (`core/dos/voodoo.s`, `core/dos/vd_kernel.s`)

`dos_init` looks for a 3dfx Voodoo Graphics (121A:0001) or Voodoo 2
(121A:0002) on PCI bus 0; when there is one it is set up by hand (no
Glide: reset, 640×480 60 Hz timing and dot-clock PLL, 20 tiles, three
16-bit buffers 150 pages apart, a linear gamma CLUT, VGA pass-through)
and becomes the raster kernel and the display; else VESA is used.  86Box:
`CFG_VIDEO="voodoo = 1"` (add a `[3Dfx Voodoo Graphics]` section with
`type = voodoo_2` in `CFG_EXTRA` for a Voodoo 2).

What the Voodoo draws: primitives whose colour image is a *screen*
image: 16/32 bpp, 256–640 wide, as wide as the VI's WIDTH when that is
set, not the depth image.  Images up to 320 wide are drawn at 2× into
the 640×480 buffers.  Everything else (render-to-texture, odd buffers)
goes to the CPU kernel, in RDRAM, unchanged.

| N64 | Voodoo |
|---|---|
| triangles, texture/fill rectangles | float triangle setup (plane equations from the vertices, guard-band clipping), `ftriangleCMD` |
| fill mode | `fastfillCMD` (colour; depth when the colour image is the depth image) |
| combiner (1/2 cycles) | searched: the CPU kernel's `cc_eval` and 86Box's colour/alpha combine equations agree on four pseudo-random input sets, over every colour-path setting and every placement of PRIM/ENV/white in color0/color1, also with shade pre-multiplied by PRIM or ENV per vertex; cached by the combine words |
| combiner parts with no shade | baked: run on every texel by the CPU into the texture (first cycle, or both) |
| textures | the CPU kernel's `texel()` for one wrap period (mirror: two) or the clamp range, power of two up to 256 (8:1 aspect), AI88 / ARGB1555 / ARGB4444 by content; hash of the TMEM bytes read; ring in texture memory; clamped rectangles wider than 128 texels in 120-texel strips |
| blender | `IN·a + MEM·(1−a)`-style modes → alpha blending; 2-cycle fog blend → fog unit with the shade alpha as factor; alpha compare → alpha test; alpha as coverage → test ≥ 8 + blend |
| depth | 16-bit, ≤; decal as a −0x200 depth bias; primitive depth as a flat Z |

Fallbacks to the CPU, and their rules:

- not a screen image (above): the CPU kernel, in RDRAM;
- a combiner nothing matches, even with the unmappable constants (prim
  LOD fraction, K4/K5, keys, noise) taken as 0: drawn as texel × shade
  (counted: debug cores print native / baked / approximated counts);
- framebuffer reads: before a TMEM load from the image the Voodoo is
  drawing (once per batch of drawing) or showing, it is read back through
  the LFB into RDRAM (downscaled, 565 → 5551/8888); reads of the image by
  the game's CPU code are not seen;
- display: at a VI field the Voodoo swaps when the VI shows the image it
  drew; shows nothing new if that is in front; else copies the RDRAM image
  (drawn by the CPU) to the front buffer.  A new screen image while a
  drawn one is unshown swaps first.  The first images the Voodoo draws
  after RDRAM-shown frames start from their RDRAM contents (borders the
  game cleared with its CPU).

Not done: TEXEL1 is taken as TEXEL0 (one TMU; a Voodoo 2's second TMU is
unused), so detail/LOD multi-texturing (OoT's terrain) shows the first
tile only; no mipmaps; blend precision differs by about one 5-bit step;
the DAC PLL is programmed the ICS5342 way 86Box models (other boards'
DACs differ); no FIFO wrap-around/command FIFO (direct register writes,
PCI FIFO polled).

## Measuring on an emulated PC: 86Box

    dos/bench.sh [-m p5|ppro|486] [-o OUT] CORE ROM FRAMES

- `p5`: Intel TC430HX, Pentium P54C 200; `ppro`: Intel AP440FX, Pentium
  Pro 200; `486`: Intel Classic/PCI (i420TX), i486DX2-66 with a Cirrus
  GD5430 PCI, 16 MiB. `MEM` (KiB) overrides; `GFXCARD`, `CFG_VIDEO`,
  `CFG_SOUND`, `CFG_EXTRA` add hardware; `DOSENV` sets DOS variables.
- Disks (`dos/mkdisks.sh`): the FreeDOS boot disk and a ROM disk (every
  ROM used, once, `R<hash>.N64`) are built once and shared by all runs
  and worktrees in `$O64_CACHE` (default `~/.cache/optn64-dos`); each run
  gets only `OUT/out.img` (32 MiB, sparse: `O64.COM`, `X.COM`, the core,
  `RUN.BAT`, then the results). Guest drives: C: boot, D: ROMs, E: run.
- `dos/run86.py` runs 86Box (Qt offscreen) as its manager socket's
  server: screenshots (`SHOTS=s`), CPU state into the console every
  `REGS=s` seconds, scancodes.
- 86Box needs `dos/86box.patch`: FreeBSD build fixes, the `screenshot` /
  `key XX` / `regs` socket commands, and a debug device enabled from the
  environment: `O64_DEBUGCON=file` (port 0xE9 writes go there) and
  `O64_EXITPORT=1` (a byte to port 0xEA saves the NVRAM and ends 86Box
  with it as the exit code). With `O64CON=1` the loader mirrors its
  messages, the report and the core's fd 2 to port 0xE9 (`OUT/vm/con.txt`);
  `RUN.BAT` ends with `X.COM` (0 to port 0xEA) once DOS has closed the
  result files. A machine's NVRAM is kept in the cache after its first
  run (a blank one stops the BIOS at a prompt). Build: `cmake -S . -B
  build -G Ninja -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_C_FLAGS=-I/usr/local/include
  -DCMAKE_EXE_LINKER_FLAGS="-L/usr/local/lib -liconv"`.

The loader's output was checked against the FreeBSD shim: Paper Mario's
600th frame under DOS is byte-identical to the shim's dump; Mario Party
3's 30th on an emulated 486 with 16 MiB (QEMU) too.
