# Roadmap

Target: `papermario.n64` (NMQP, PAL, v64 byte order, CIC-6103, entry
`0x80125C00`).

| # | Milestone | State |
|---|---|---|
| M0 | Scaffold: bmake, shim, 3-call platform layer, message link, ROM intake | done |
| M1 | Memory map, PIF/IPL3 HLE boot, RCP registers, PI/SI/SP DMA, PIF joybus | done |
| M2 | `tools/genrec.py` + spec; dynarec for the integer ISA, COP0, TLB, exceptions, interrupts, count/compare | done — Paper Mario boots and streams data |
| M3 | COP1 on x87 (done in M2), lazy-FPU CpU trap; verify against tests | x87 + CpU done; tests pending |
| M4 | VI scan-out of the RDRAM colour image | done (integer, 16/32 bpp) |
| M5 | RSP HLE task dispatch; F3DEX2 + RDP command subset, software rasterizer | done — intro logos and prologue render |
| M6 | Paper Mario title screen | done — prologue, title, file select |
| M7 | libultra signature matching and native replacements (UltraHLE-style) | |
| M8 | Audio HLE → SDL3 audio stream | done — naudio ABI, 32 kHz stereo |
| M8b | Optional SSE template variants selected by CPUID | |
| M9 | FlashRAM saves; in game, playable | saves done; in game (Mario's house) |

## Speed

Debug build, headless, i5-9400: ~112 VI fields/s in game (PAL needs 50).
