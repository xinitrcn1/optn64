# Architecture

## Two processes

```
 optn64 (amd64, C23, SDL3)                optn64-core (i386, GNU as, no libc)
 ┌────────────────────────┐   fd 3: shm   ┌──────────────────────────────┐
 │ window / texture        │◀────────────▶│ VR4300 dynarec               │
 │ audio stream            │  framebuffers │ RCP: MI VI AI PI SI SP DP RI │
 │ keyboard / gamepad      │  audio ring   │ RSP HLE: F3DEX2, audio       │
 │ pacing to VI rate       │  input words  │ software rasterizer          │
 └────────────────────────┘   fd 4: socket └──────────────────────────────┘
```

The host has no 32-bit SDL3, so the shim is a native amd64 program. It
spawns the core, gives it a shared mapping (fd 3) and a socketpair (fd 4),
and does only I/O. The core is a static i386 FreeBSD ELF that makes its own
`int $0x80` system calls. Details: [ipc.md](ipc.md).

## Core components (planned, see [roadmap.md](roadmap.md))

| Part | What it does |
|---|---|
| `rom.s` | loads the cartridge, normalises byte order to word-native |
| memory | RDRAM/ROM/SP memories as word-native images; a 4 KiB page table maps guest virtual pages to host pointers, `NULL` means I/O slow path |
| CPU | VR4300 dynamic recompiler. Per-instruction x86 is not hand-written into the emitter: `tools/genrec.py` assembles AT&T templates from a spec, finds the operand holes and emits copy-and-patch tables |
| OS HLE | UltraHLE-style: signatures of libultra functions are matched in RDRAM and their entry replaced by native routines |
| RSP HLE | OSTask inspection on SP start; graphics (F3DEX2) and audio tasks run natively |
| rasterizer | software, SSE2 fixed/float, writes the game's own colour image in RDRAM so framebuffer effects keep working |
| VI | converts the current RDRAM colour image to XRGB8888 for the shim |

## Memory representation

All guest memory images are stored word-native: each big-endian 32-bit
word is one little-endian x86 dword at the same offset. Word accesses are
plain moves; a guest byte at `a` lives at host `a ^ 3`, a halfword at
`a ^ 2`. 64-bit accesses load two dwords and swap halves.
