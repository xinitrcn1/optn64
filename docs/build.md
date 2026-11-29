# Building and running

Needs on FreeBSD (amd64 with i386 compat): `as` from binutils (GNU as,
AT&T syntax), `ld.lld`, `cc` (clang with C23), `pkg-config`, `sdl3`,
`python3` (build-time generators only).

    make              # build/release/optn64 + optn64-core
    make DEBUG=1      # build/debug/...
    make clean

Release takes exactly one argument:

    build/release/optn64 ~/mb/papermario.n64

The shim runs `optn64-core` from its own directory.

## Debug builds

Debug builds add stderr diagnostics in the core (`DMSG`/`DHEX` macros in
`core/defs.inc`, empty in release) and these shim options:

| Option | Meaning |
|---|---|
| `--headless` | SDL dummy video driver, no window, no pacing |
| `--frames N` | stop after N frames |
| `--dump DIR` | write each frame as `DIR/fNNNNNN.ppm`, and all audio as `DIR/audio.s16` (s16le stereo) |
| `--every N` | dump only every Nth frame |
| `--nopace` | do not throttle to the VI rate (also toggled at run time with **Tab**) |
| `--state-at N` | after frame N the core sends RDRAM, CPU (gpr, hi, lo, fpr, cop0, pc) and SP memory; written as `sNNNNNN_rdram.bin` etc. into the `--dump` directory; repeatable; read with `tools/n64state.py` |
| `--dl-at N` | the next two graphics tasks after frame N log every display-list command (`dl ADDR W0 W1`) to stderr; decode with `tools/f3dlog.py` |
| `--press F:HEX[:N]` | hold controller word `HEX` (`BTN_*<<16`, PIF format) for N frames from frame F; repeatable |

Keep dumps and logs under `work/` (gitignored), e.g.

    build/debug/optn64 --headless --frames 300 --every 50 --dump work/f game.n64
