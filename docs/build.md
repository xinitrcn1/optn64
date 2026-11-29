# Building and running

Needs on FreeBSD (amd64 with i386 compat): `as` from binutils (GNU as,
AT&T syntax), `ld.lld`, `cc` (clang with C23), `pkg-config`, `sdl3`,
`python3` (build-time generators only).

    make              # build/release/: optn64 + optn64-core (HLE)
                      #                 optn64-lle + optn64-core-lle (LLE)
    make DEBUG=1      # build/debug/...
    make clean

Release takes exactly one argument:

    build/release/optn64 ~/mb/papermario.n64

Two emulators share one shim: `optn64` runs the HLE core `optn64-core`,
`optn64-lle` runs the LLE core `optn64-core-lle`, each from its own
directory. Both take only the game path in release builds.

## Debug builds

Debug builds add stderr diagnostics in the core (`DMSG`/`DHEX` macros in
`core/defs.inc`, empty in release) and these shim options:

| Option | Meaning |
|---|---|
| `--headless` | SDL dummy video driver, no window, no pacing |
| `--frames N` | stop after N frames |
| `--dump DIR` | output directory for captures and `DIR/audio.s16` (s16le stereo); frames are written only with `--every` |
| `--every N` | write every Nth frame as `DIR/fNNNNNN.ppm` |
| `--nopace` | do not throttle to the VI rate (also toggled at run time with **Tab**) |
| `--state-at N` | after frame N the core sends RDRAM, CPU (gpr, hi, lo, fpr, cop0, pc) and SP memory; written as `sNNNNNN_rdram.bin` etc. into the `--dump` directory; repeatable; read with `tools/n64state.py` |
| `--dl-at N` | the next two graphics tasks after frame N log every display-list command (`dl ADDR W0 W1`) to stderr; decode with `tools/f3dlog.py` |
| `--gfx-at N` | the next two graphics tasks after frame N dump RDRAM and SP memory as they see them (`sNNNNNN_gfxA_rdram.bin`, `..._gfxB_...`) for `tools/gfxreplay.py` |
| `--ctl` | interactive: between frames read `run N`, `hold HEX`, `tap HEX N`, `mash HEX LEN GAP COUNT`, `src FILE`, `poke ADDR HEXBYTES` (write guest memory), `shot FILE.ppm`, `state`, `dl`, `gfx`, `quit` on stdin (`#` comments); a command file replays a session exactly; prints `ready FRAME` when waiting |
| `--press F:HEX[:N]` | hold controller word `HEX` (`BTN_*<<16`, PIF format) for N frames from frame F; repeatable |

Keep dumps and logs under `work/` (gitignored), e.g.

    build/debug/optn64 --headless --frames 300 --every 50 --dump work/f game.n64

## Graphics replay

Debug builds also produce `build/debug/optn64-gfxreplay`: the same core
objects with another entry point. It loads a `--gfx-at` capture, runs that
one graphics task and writes the colour image. Iterating on the
rasterizer then takes seconds instead of replaying the game:

    build/debug/optn64 --headless --frames N+2 --dump work/x --gfx-at N ... game.n64
    tools/gfxreplay.py work/x/sNNNNNN_gfxB_ out.png [FLAGS]

FLAGS (hex) turn pipeline stages off to bisect a problem: 1 alpha-coverage
discard, 2 culling, 4 depth test, 8 blending.
