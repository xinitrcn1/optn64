# optn64

A Nintendo 64 emulator in i386 assembly (AT&T syntax, three OS calls, no
libc), with two cores:

- **HLE** — the dynarec core for slow machines: runs on an i486DX (or SX
  with a 487) with 16 MiB; speed target a Pentium.
- **LLE** — the accurate core: i686 baseline, target a Core 2 Duo with
  512 MiB.

Supported hosts:

- **FreeBSD/32** (i386): a small SDL3 shim in C23 runs either core.
- **DOS** via its own **DPMI32** loader (`dos/O64.COM`, FreeDOS + HIMEMX):
  runs the HLE core.

    make && build/release/optn64 game.n64        # FreeBSD
    O64 CORE.ELF GAME.N64 FRAMES                 # DOS (docs/platforms.md)

## Documentation

- [Platforms](docs/platforms.md) — targets, DOS loader, Pentium baseline and its downgrades
- [Architecture](docs/architecture.md) — processes, components, data flow
- [Building and running](docs/build.md) — toolchain, make targets, debug options
- [Core ABI](docs/abi.md) — calling convention and register use inside the core
- [CPU](docs/cpu.md) — VR4300 dynarec, memory tables, timing, x87 FPU
- [Shim ↔ core link](docs/ipc.md) — shared memory layout and messages
- [Controls](docs/controls.md) — keyboard and gamepad mapping
- [Roadmap](docs/roadmap.md) — milestones and current state
- [References](docs/references.md) — papers and hardware documentation
