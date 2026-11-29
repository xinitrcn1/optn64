# Roadmap

Target: `papermario.n64` (NMQP, PAL, v64 byte order, CIC-6103, entry
`0x80125C00`).

| # | Milestone | State |
|---|---|---|
| M0 | Scaffold: bmake, shim, 3-call platform layer, message link, ROM intake | done |
| M1 | Memory map, PIF/IPL3 HLE boot, RCP register stubs | |
| M2 | `tools/genrec.py` + spec; dynarec for the integer ISA, COP0, exceptions, interrupts, count/compare | |
| M3 | COP1 on SSE2, PI DMA, SI/PIF controller | |
| M4 | VI scan-out of the RDRAM colour image | |
| M5 | RSP HLE task dispatch; F3DEX2 + RDP command subset, software rasterizer | |
| M6 | Paper Mario title screen | |
| M7 | libultra signature matching and native replacements (UltraHLE-style) | |
| M8 | Audio HLE → SDL3 audio stream | |
| M9 | In game, playable | |
