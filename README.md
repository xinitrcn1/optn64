# optn64

A high-level-emulation Nintendo 64 emulator: an i686 assembly core (AT&T
syntax, Pentium Pro baseline, three OS calls, no libc) driven by a small
SDL3 shim in C23.

    make && build/release/optn64 game.n64

## Documentation

- [Architecture](docs/architecture.md) — processes, components, data flow
- [Building and running](docs/build.md) — toolchain, make targets, debug options
- [Core ABI](docs/abi.md) — calling convention and register use inside the core
- [CPU](docs/cpu.md) — VR4300 dynarec, memory tables, timing, x87 FPU
- [Shim ↔ core link](docs/ipc.md) — shared memory layout and messages
- [Controls](docs/controls.md) — keyboard and gamepad mapping
- [Roadmap](docs/roadmap.md) — milestones and current state
- [References](docs/references.md) — papers and hardware documentation
