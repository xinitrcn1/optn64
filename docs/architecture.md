# Architecture

## Two processes

```
 optn64 (amd64, C23, SDL3)                optn64-core (i386, GNU as, no libc)
 ┌────────────────────────┐  fd 3 socket  ┌──────────────────────────────┐
 │ window / texture        │──── ROM ────▶│ VR4300 dynarec               │
 │ audio stream            │◀── frames ───│ RCP: MI VI AI PI SI SP DP RI │
 │ keyboard / gamepad      │◀── audio ────│ RSP HLE: F3DEX2, audio       │
 │ pacing to VI rate       │─── input ───▶│ software rasterizer          │
 └────────────────────────┘               └──────────────────────────────┘
```

The host has no 32-bit SDL3, so the shim is a native amd64 program. It
spawns the core, hands it one socket (fd 3), and does all I/O. The core is
a static i386 ELF whose only OS contact is three calls (read, write, exit)
in `core/common/plat.s`, so it can later be hosted by an MS-DOS 32-bit loader by
replacing that one file. All core memory, including the dynarec code
cache, is static `.bss`. Details: [ipc.md](ipc.md).

## Core components (planned, see [roadmap.md](roadmap.md))

| Part | What it does |
|---|---|
| `plat.s` | the three OS calls; nothing else touches the OS |
| `link.s` | message framing, frame publishing, input |
| `rom.s` | receives the cartridge, normalises byte order to word-native |
| memory | RDRAM/ROM/SP memories as word-native images; a 4 KiB page table maps guest virtual pages to host pointers, `NULL` means I/O slow path |
| CPU | VR4300 dynamic recompiler. Per-instruction x86 is not hand-written into the emitter: `tools/genrec.py` assembles AT&T templates from a spec, finds the operand holes and emits copy-and-patch tables. See [cpu.md](cpu.md) |
| OS HLE | UltraHLE-style: signatures of libultra functions are matched in RDRAM and their entry replaced by native routines |
| RSP HLE | OSTask inspection on SP start; graphics (F3DEX2 and S2DEX backgrounds, switched by `G_LOAD_UCODE`, `gfx.s`), audio (naudio and nead ABIs, `audio.s`) and JPEG (`jpeg.s`) tasks run natively |
| audio out | each AI buffer goes to the shim as `MSG_AUDIO`; the shim feeds an SDL3 audio stream at VI clock / (DACRATE+1) |
| rasterizer | software, integer/x87 (Pentium Pro), writes the game's own colour image in RDRAM so framebuffer effects keep working |
| raster kernel | what draws: `gfx.s`/`rdp.s`/`rcp.s` call `rk_tri`, `rk_texrect`, `rk_fillrect`, `rk_tload` (before a TMEM load) and `rk_present` (VI field) through a table in `raster.s`; the CPU kernel is the default, the DOS core may switch to its 3dfx Voodoo kernel ([platforms.md](platforms.md)). Dispatch per primitive / load / field, never per pixel |
| VI | converts the current RDRAM colour image to XRGB8888 for the shim |

## Memory representation

All guest memory images are stored word-native: each big-endian 32-bit
word is one little-endian x86 dword at the same offset. Word accesses are
plain moves; a guest byte at `a` lives at host `a ^ 3`, a halfword at
`a ^ 2`. 64-bit accesses load two dwords and swap halves.

## Cores: HLE and LLE

The core comes in two flavours, both i386 assembly for a Pentium Pro:

| | HLE (`optn64` / `optn64-core`) | LLE (`optn64-lle` / `optn64-core-lle`) |
|---|---|---|
| goal | speed: the only one fast on a Pentium Pro | accuracy |
| RSP | tasks recognised and run natively (`core/hle/rsp.s`, `gfx.s`, `audio.s`, `jpeg.s`) | the game's microcode, interpreted (`core/lle/rsp.s`; in progress) |
| RDP | approximate rasteriser (`core/hle/rdp.s`, `raster.s`) | per the hardware spec (planned; borrows the HLE one meanwhile) |
| timing | frame-paced, no per-instruction cycle counting (planned) | cycle counting |

`core/common` holds only host glue both cores share: the platform layer
and shim link (`plat.s`, `link.s`), entry (`main.s`), ROM intake (`rom.s`)
and audio output to the shim (`ai.s`). Every emulation piece belongs to a
core. The HLE core (`core/hle`) has the CPU (template block recompiler and
dispatcher `cpu.s`, function units `unit.s`, optimizing code generator
`opt.s`, compiled-code tracking `codetrack.s`, helpers `ops.s`), memory map
and TLB (`mem.s`), RCP registers (`rcp.s`), PIF/IPL3 boot (`boot.s`), save
chips (`flash.s`, `eeprom.s`) and the task HLE. Until the LLE core has its
own, its Makefile borrows the HLE emulation files (`LLE_BORROW`), assembled
with `LLE=1`: no function units, no idle-loop skipping. Each core assembles the common sources itself with
`--defsym HLE=1` or `LLE=1`, and has its own generated recompiler.
