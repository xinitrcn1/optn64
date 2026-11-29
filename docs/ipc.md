# Shim ↔ core link

The layout has one source, `tools/layout.def`. `tools/genlayout.py` makes
`layout.h` for the shim and `layout.inc` for the core at build time.

## Startup

1. The shim makes an anonymous shared memory object (`SHM_SIZE`, 4 MiB),
   writes `H_MAGIC`/`H_VERSION`, and creates a `socketpair`.
2. It `posix_spawn`s `optn64-core <game>` with the mapping on fd 3 and its
   socket end on fd 4.
3. The core maps fd 3, checks the magic and loads the ROM. If anything
   fails it sends `Q <code>` and exits.

## Mapping

| Offset | Contents |
|---|---|
| `0x000000` | header (fields `H_*`) |
| `FB_OFF0` | framebuffer 0, XRGB8888, up to 640×480 |
| `FB_OFF1` | framebuffer 1 |
| `AUD_OFF` | audio ring, s16 stereo, `H_AUD_HEAD` (core) / `H_AUD_TAIL` (shim) |

The shim writes input words (`H_BUTTONS`, `H_STICK_X/Y`) every loop pass.
The core reads them when the game polls the PIF.

## Messages (one byte, some with a one-byte payload)

| Byte | Direction | Meaning |
|---|---|---|
| `F i` | core → shim | buffer *i* holds frame `H_FRAME`, size `H_FB_W`×`H_FB_H` |
| `A` | shim → core | frame shown, its buffer can be reused |
| `Q c` | core → shim | core is exiting with code *c* |
| `X` | shim → core | window closed, exit now |

The core draws into one buffer while the shim shows the other. Before
publishing the next frame it blocks until the `A` for the previous one
arrives. The shim sends `A` only after waiting out the frame time at
`H_VI_HZ`, so the core is paced by the shim.

Core exit codes: 2 bad arguments, 3 ROM could not be loaded, 4 not
started by the shim.
