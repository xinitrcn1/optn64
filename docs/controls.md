# Controls

| N64 | Keyboard | Gamepad |
|---|---|---|
| Stick | arrow keys (full tilt) | left stick |
| A | X | south (A/Cross) |
| B | C | west (X/Square) |
| Z | Z | left trigger |
| Start | Enter | Start |
| L / R | Q / E | shoulders |
| C ↑ ↓ ← → | I K J L | right stick |
| D-pad ↑ ↓ ← → | T G F H | d-pad |

The map is in `shim/shim.c` (`keymap`, `poll_input`).

Debug builds only: **Tab** toggles an uncapped frame rate (the shim stops
pacing the core to the VI rate; the window title shows "uncapped").
