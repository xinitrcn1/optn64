# Roadmap

Targets, tested in parallel:

- `papermario.n64` — Paper Mario (NMQP, PAL, v64, CIC-6103, entry
  `0x80125C00`): F3DEX2, naudio, FlashRAM.
- `marioparty.n64` — Mario Party 3 (NMVP, PAL, v64, CIC-6102, entry
  `0x80000400`): F3DEX2 (also ships S2DEX/L3DEX; S2DEX backgrounds `BG_COPY`/`BG_1CYC` are implemented, sprites are not),
  naudio, 16 Kbit EEPROM. Boots through the intro to the title.

| # | Milestone | State |
|---|---|---|
| M0 | Scaffold: bmake, shim, 3-call platform layer, message link, ROM intake | done |
| M1 | Memory map, PIF/IPL3 HLE boot, RCP registers, PI/SI/SP DMA, PIF joybus | done |
| M2 | `tools/genrec.py` + spec; dynarec for the integer ISA, COP0, TLB, exceptions, interrupts, count/compare | done — Paper Mario boots and streams data |
| M3 | COP1 on x87 (done in M2), lazy-FPU CpU trap; verify against tests | x87 + CpU done; tests pending |
| M4 | VI scan-out of the RDRAM colour image | done (integer, 16/32 bpp) |
| M5 | RSP HLE task dispatch; F3DEX2 + RDP command subset, software rasterizer | done — intro logos and prologue render |
| M6 | Paper Mario title screen | done — prologue, title, file select |
| M2b | Function units, chained exits, $sp/$fp in host registers, lazy high words, specialised templates | done |
| M7 | libultra signature matching and native replacements (UltraHLE-style) | |
| M8 | Audio HLE → SDL3 audio stream | done — naudio ABI, 32 kHz stereo |
| M8b | Optional SSE template variants selected by CPUID | |
| M9 | FlashRAM + EEPROM saves; in game, playable | PM in game (Peach's castle); MP3 intro |

## Speed

Debug build, headless, i5-9400: 13,000 fields from boot into Peach's castle
(prologue, file select, house, castle) in 108 s, ~120 fields/s (PAL needs
50); ~500 dispatcher entries per field.
