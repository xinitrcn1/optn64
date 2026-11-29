# Shim ↔ core link

The core must run later under an MS-DOS 32-bit loader, so its contact
with any OS is kept to three calls in one file, `core/common/plat.s`:

| Call | Use |
|---|---|
| `plat_read(fd, buf, len)` | receive messages on `LINK_FD` (3) |
| `plat_write(fd, buf, len)` | send messages; debug text on fd 2 (debug builds only) |
| `plat_exit(code)` | terminate |

There is no `open`, `mmap`, clock or shared memory: the ROM, frames,
audio and input all travel as messages, and every buffer is static
`.bss`. A port replaces `core/common/plat.s` only.

Protocol constants come from `tools/layout.def`. `tools/genlayout.py`
makes `layout.h` (shim) and `layout.inc` (core) at build time.

## Framing

Every message is an 8-byte header `{ u8 tag; u8 pad[3]; u32 len }`
(little-endian) and `len` payload bytes.

| Tag | Direction | Payload |
|---|---|---|
| `R` | shim → core | cartridge image, any byte order (z64/v64/n64), ≤ 64 MiB |
| `I` | shim → core | u32 controller word `buttons<<16 \| x<<8 \| y` (PIF format) |
| `X` | shim → core | none: window closed, exit now |
| `L` | both | 128 KiB FlashRAM image (save data) |
| `E` | both | 2 KiB EEPROM image (save data) |
| `d` | shim → core | debug builds: u32 request (1 state dump, 2 trace graphics tasks) |
| `D` | core → shim | debug builds: `char name[16]` + data, written under `--dump` |
| `S` | core → shim | u32 audio rate Hz, u32 VI rate Hz |
| `F` | core → shim | u16 w, u16 h, w·h XRGB8888 pixels |
| `A` | core → shim | s16 stereo audio frames |
| `Q` | core → shim | u32 exit code |

## Sequence and pacing

1. The shim spawns `optn64-core` with its end of a socketpair on fd 3,
   then sends `R` and, if a save exists, `L`.
2. The core normalises the ROM, sends `S`, and waits for the first `I`.
3. On each VI field the core sends `F` and blocks until the next `I`.
   The shim shows the frame, waits out the field time at the VI rate, and
   only then replies with `I` holding the current input. The shim paces
   the core, and the core needs no clock.

Core exit codes (`EXIT_*`): 0 ok, 2 link lost, 3 unusable ROM,
4 unhandled guest condition.

## Save data

The core never touches files. The shim reads
`$HOME/.optn64/<rom file name>.fla` (128 KiB FlashRAM) and `.eep` (EEPROM)
at start and sends them as `L` / `E`. The core sends them back after every
FlashRAM erase/program or EEPROM block write, and the shim writes them
atomically (`.tmp` + `rename`). EEPROM size (4 or 16 Kbit) comes from a
small game-code table in `core/common/eeprom.s`.
