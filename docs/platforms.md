# Platforms and targets

optn64 runs on **FreeBSD/i386** (32-bit) and on **MS-DOS** (FreeDOS) through
its own DPMI32-style loader, `dos/O64.COM`.

| Core | Host | Target machine | Baseline |
|---|---|---|---|
| HLE (`optn64-core`, `optn64-core-dos`) | FreeBSD/32, DOS | Pentium (P5), 64 MiB | `-march=i586`: no CMOV, FCOMI/FUCOMI, MMX or SSE |
| LLE (`optn64-core-lle`) | FreeBSD/32 | Core 2 Duo, 512 MiB, with drivers | `-march=i686` |

Only the HLE core is meant for DOS and the Pentium. The Makefile assembles
`core/common` and `core/hle` with `AS_hle` (`as --32 -march=i586`), so a
P6-only instruction in the HLE core fails to assemble. Code the compiler
*emits* is not checked by the assembler, so take care there (see below).

## Downgrades for the Pentium baseline

These were P6 (Pentium Pro) code until the HLE target became the Pentium:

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

`dos/o64.asm` (nasm, `-f bin`) runs the unmodified i386 ELF core, normally
`optn64-core-dos`. It needs FreeDOS with HIMEMX and **no** EMM386/JEMM (the
CPU must be in real mode, not V86).

1. Real mode: XMS 3 (HIMEMX) allocates and locks the largest block (its
   physical address); unreal mode fills it.
2. Page tables with 4 MiB pages (PSE) give the core its link-time layout:
   `0x00400000` code/data/JIT, `0x7FFF0000` RDRAM, `0xA4000000` SP memory;
   the loader adds `0xC0000000` (the `R` message: header + ROM),
   `0xD0000000` (frame capture, fd 2 log, per-frame times), `0xE0000000`
   (the core's stack), `0xF0000000+` (`O64_MAPPHYS` windows). 0–4 MiB is
   identity-mapped (the loader, the DMA buffer, BIOS data).
3. The TSC is calibrated against 18 BIOS ticks.
4. 32-bit protected mode, paging on, interrupts off (PIC masked), ring 0,
   and a jump to the ELF entry.

The core's three OS calls (`core/common/plat.s`, FreeBSD `int $0x80`) are
served by the loader in place of the shim (docs/ipc.md):

- `read(3)`: the `R` message (ROM), then one `I` message (controller word
  0) per request.
- `write(3)`: the message stream is parsed; every `F` header is
  timestamped (`rdtsc`), frame FRAMES' payload is kept, then the run ends.
  `write(2)` (debug cores) goes to a log.
- `exit`: ends the run.

Private calls for drivers (`core/dos/dos.inc`, `o64_call` in `dos.s`):

| eax | Arguments | Returns |
|---|---|---|
| `O64_MAPPHYS` 0x6F360001 | phys, len | virtual address of the range, uncached (PCD/PWT) 4 MiB pages |
| `O64_DMABUF` 0x6F360002 | – | 64 KiB buffer, 64 KiB aligned, below 1 MiB, physical = virtual (ISA DMA, 8/16 bit); 0 if none |
| `O64_TSCHZ` 0x6F360003 | – | TSC rate in Hz |
| `O64_ATEXIT` 0x6F360010 | fn | 0; `fn` (flat, near `ret`, core segments, on the bottom of the core's stack) is called once when the run ends, before the loader leaves protected mode: drivers stop their DMA |
| `O64_DUMP` 0x6F360011 | virt, lenp | 0; at the end the loader writes `DUMP.BIN` = `[virt, virt + *lenp)` (debug captures) |
| `O64_ENV` 0x6F360012 | – | linear (= virtual) address of the DOS environment block (`NAME=value` strings, NUL each, an empty one last): `BLASTER`, `ULTRASND`, ... |

Port I/O is direct (ring 0). IRQs stay masked while the core runs, so
drivers poll (DMA counters, status ports).

On exit (frame captured, `Q`, `exit`, or a CPU exception) the loader goes
back to real mode and writes `RESULT.TXT` (stdout: reason, frame count,
TSC calibration and start/end, exception vector/error/EIP/CR2),
`TIMES.BIN` (u64 TSC per frame), `FRAME.RAW` (`F` payload: u16 w, u16 h,
XRGB8888), `LOG.TXT` and `DUMP.BIN` (`O64_DUMP`, if set).

Memory today: the core's `.bss` holds a 64 MiB ROM buffer and 48 MiB of
JIT/cold code, and the loader keeps its own ROM copy, so a run needs about
180 MiB. Fitting the 64 MiB target (demand paging, ROM pages from disk,
smaller code caches) is the next step.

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

## Measuring on an emulated PC: 86Box

    dos/bench.sh [-m p5|ppro] [-o OUT] CORE ROM FRAMES

- `dos/mkdisks.sh` builds `OUT/boot.img` (FreeDOS 1.4 Lite from
  `$FREEDOS_ZIP`; `FDAUTO.BAT` runs `D:\RUN.BAT` and powers off) and
  `OUT/data.img` (FAT32: `O64.COM`, `CORE.ELF`, `GAME.N64`, `RUN.BAT`).
- `dos/run86.py` runs 86Box (Qt, offscreen) as its manager socket's
  server: screenshots (`SHOTS=s`), scancodes (ESC past the fresh-NVRAM
  prompt), and the end of the run when `LOG.TXT` appears.
- `p5`: Intel TC430HX, Pentium P54C 200 MHz; `ppro`: Intel AP440FX,
  Pentium Pro 200. `MEM` (KiB, default 262144).
- 86Box needs `dos/86box.patch`: FreeBSD build fixes and the `screenshot` /
  `key XX` manager-socket commands. Build: `cmake -S . -B build -G Ninja
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS=-I/usr/local/include
  -DCMAKE_EXE_LINKER_FLAGS="-L/usr/local/lib -liconv"`.

The loader's output was checked against the FreeBSD shim: Paper Mario's
600th frame under DOS is byte-identical to the shim's dump.

First numbers (release core, Pentium P54C 200, 256 MiB): Mario Party 3,
frames 1–120: 143 ms/frame; frames 60–120: 253 ms/frame.
