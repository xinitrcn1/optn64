# CPU: VR4300 dynamic recompiler

## Target baseline

Generated and hand-written code runs on a **Pentium Pro (i686)**: integer
ops, CMOV, x87 with FCOMI/FUCOMI. Every core file is assembled with
`as --32 -march=i686`, so any MMX/SSE instruction is a build error.

## Memory layout and registers

`core/common/core.ld` links RDRAM at host `0x80000000` and SP memory at
`0xA4000000`, the same addresses as their KSEG0 / KSEG1 guest views. Guest
memory is word-native (see [architecture.md](architecture.md)), so an
aligned guest word at a KSEG0 address is the host dword at that address.

While compiled code runs:

| Guest | Host |
|---|---|
| `$sp` (r29) | `%esp` |
| `$fp` (r30) | `%ebp` |
| other GPRs, HI/LO, FPRs, COP0 | memory (`gpr`, `r_hi`, `fpr`, `cop0`) |

Because `$sp` is a valid host pointer, loads and stores with base `$sp` are
single host moves with no page-table lookup (byte/halfword offsets are
`imm^3` / `imm^2`, valid because `$sp` is 8-aligned). The stack never holds
code, so these stores skip write tracking.

Core helpers (slow paths, COP0, unaligned accesses...) are reached through
generated **thunks**: a thunk pops its return address, spills `$sp`/`$fp`
to `gpr[]`, runs the helper on the host stack (`host_sp`), and reloads the
two registers. Helpers and exceptions therefore always see the guest
registers in `gpr[]`, and nothing but one transient return address is ever
written below the guest stack pointer. `enter_code` loads `$sp`/`$fp`; the
`EXIT` sequence spills them and returns to the dispatcher.

Consequences for a host port: interrupts or signals delivered on the user
stack while guest code runs would land below guest `$sp` in RDRAM (the core
installs no signal handlers), and linear memory must exist at the two fixed
addresses.

## Lazy high words

The VR4300 has 64-bit GPRs, but Paper Mario's code is 32-bit (o32, 32-bit
GPR ABI). 32-bit operations write only the low word. 64-bit producers
(`ld`, `dsll`, `daddu`, `mfhi`, `lwu`...) write the low word, the high word
and a **tag** equal to the low word. A 64-bit consumer uses the stored high
word only while the tag still equals the low word, else the sign extension
of the low word (`GETHI`, branch-free with `cmove`). Comparisons, branches
and 32-bit ops read the low word only, which is exact for sign-extended
values; the only inexact case is a 32-bit consumer of a genuinely 64-bit
value. Hand-written helpers call `gpr_canon` before reading a high word.

## Templates

Per-instruction x86 comes from `tools/mips.spec` through `tools/genrec.py`,
using copy-and-patch (Xu & Kjolstad, OOPSLA 2021). Templates are AT&T
assembly whose operands are undefined *hole* symbols:

| Hole | Value patched in |
|---|---|
| `RS RT RD` | low word of GPR n: memory, or `%esp`/`%ebp` by variant |
| `RSH RTH RDH`, `RST RTT RDT` | stored high word, tag |
| `FS FT FD` / `FSD FTD FDD` | FPR address, 32/64-bit view, per Status.FR |
| `SIMM SIMMHI SIMMB SIMMH UIMM SA LUI` | immediates |
| `PC LINK TARGET EPC INSN CYC ARG0 ARG1` | addresses and counts |
| `J0 J1` | PC-relative jump targets inside a unit |

GNU as emits a relocation for every hole. The generator turns those into
patch entries `{offset, kind, size}`; relocations against core symbols stay
link-time constants; `call helper` becomes a call to the helper's thunk.

The generator builds, for every template that names `RS`/`RT`/`RD`, up to
27 variants (each field bound to memory, `%esp` or `%ebp`). `alt` templates
specialise ops by operand pattern (`rs=rt`, `rt=0`, `rs=sp`, ...):
`addiu $sp,$sp,-32` is `addl $-32,%esp`, `addiu rt,rt,imm` is one
read-modify-write `addl`, `lw rt,off($sp)` is `movl off(%esp)` plus the
store to `rt`, moves and `li` are one or two moves. `select_tpl` picks the
first matching alternate, then the variant for the instruction's binding.

## Fused sequences

Before decoding an instruction the unit compiler tries `try_fuse`
(`core/common/unit.s`), which maps common multi-instruction patterns onto single
x86 instructions:

| MIPS | x86 |
|---|---|
| `addiu $sp,$sp,-N` + run of `sw rX,off($sp)` (contiguous slots) | `subl` / `pushl gpr[x]` per register (memory to memory; `$fp` pushes `%ebp`, `$zero` pushes `$0`) / `subl` |
| run of `lw rX,off($sp)` + `addiu $sp,$sp,N` (directly, or in the delay slot of `jr $ra`) | `addl` / `popl gpr[x]` per register / `addl`; the `jr` then has its delay slot done |
| `lui r,hi` + `addiu`/`ori r,r,lo` | `movl $imm32, gpr[r]` |
| `lui r,hi` + `lw/lh/lhu/lb/lbu rt,lo(r)` at a constant KSEG0 RDRAM address | one absolute host load (identity-mapped) |
| `lui r,hi` + `sw/sh/sb rt,lo(r)` likewise | one absolute store guarded by one constant page-table test (code-write tracking) |

The loads of an epilogue only read the frame and write distinct
registers, so popping them in slot order is equivalent. A fused group never
crosses a block leader and is charged its full instruction count. In 3000
frames Paper Mario fuses ~540 prologues, ~650 epilogues (2300 pops), ~2600
constant loads and ~1900 absolute accesses; Mario Party 3 similar.

## Function units

`cpu_run` is the dispatcher. On a miss at a KSEG0 RDRAM address it calls
`unit_entry` (`core/common/unit.s`):

1. **Discovery.** A worklist walk from the entry collects block leaders:
   branch targets and fall-throughs, return points after `jal`/`jalr`, the
   instruction after MTC0-like ops, and `j` targets inside a ±64 KiB window.
   `jal` targets go to an ahead-of-time queue.
2. **Emission.** Leaders are emitted in address order. Each block is
   preceded by a header word (its address) and registered in `blk_tab`, so
   the dispatcher, returns (`jr $ra`) and other units can enter anywhere.
   Edges: `U_GOTO` (direct jump inside the unit), `U_FAR` (constant target
   outside: inline `blk_tab` lookup, then `jmp`), `U_JR` (register target,
   inline lookup), `U_IFNOT` (conditional split, delay slots inline; likely
   branches skip the slot when not taken). Each edge charges the block's
   instruction count to `cyc_left` and yields to the dispatcher only when
   the slice is over. Jumps to blocks emitted later are fixed up at the end.
3. **Ahead of time.** Up to 64 queued call targets are compiled right
   after the unit, so a freshly DMA'd overlay is compiled as a whole the
   first time it is entered.

Only cold misses, slice ends, MTC0/TLB/ERET/SYSCALL (which may change
interrupt state) and code outside RDRAM return to the dispatcher; Paper
Mario takes about 500 dispatcher entries per frame in game. Code outside
KSEG0 RDRAM (TLB-mapped) is compiled one block at a time (`rec_block`).

`beq $0,$0,.` with a nop delay slot compiles to an idle exit that ends the
time slice.

## Overlays and self-modifying code

Compiled code is tracked per 256-byte line of RDRAM (`line_code`), pages
with such lines have no `vtlb_w` entry. A store into such a page takes the
slow path; if the line holds code, every unit overlapping the line is
killed (its `blk_tab` entries cleared), the line is unmarked, and the page
is made fast-write again once none of its lines hold code. PI, SI, SP and
audio DMA into RDRAM do the same for their range. Killed code stays in the
cache until it fills (16 MiB), so a unit that overwrites its own code still
returns safely.

## Time and interrupts

The clock counts guest instructions (1 instruction = 1 cycle at 93.75 MHz).
`Count` runs at half of it. Events (VI field, Count=Compare, AI buffer end,
RSP task end) shorten the current slice. Raising an MI interrupt cuts the
slice to zero (`slice_cut`, time unchanged), so chained code yields at its
next edge and the dispatcher takes the interrupt.

## FPU (x87)

The x87 control word keeps 53-bit precision, with rounding mirroring
`FCR31.RM` (`fpu_cw`, updated by CTC1). Single-precision ops are computed at
double precision and rounded again on store; for + − × ÷ √ that double
rounding is innocuous (Figueroa, SIGNUM 1995). ROUND/TRUNC/CEIL/FLOOR load a
fixed control word around `fistp`. ABS/NEG/MOV are integer bit operations.
Compares use `fucomip`. Before a block's first COP1-class instruction a
check of `Status.CU1` raises Coprocessor Unusable, which libultra uses to
save FPU state lazily per thread.

## Not modelled

ADD/ADDI/SUB/DADD overflow traps, LL/SC link bit, address-error exceptions,
cache instructions (write tracking covers them), trap instructions
(logged in debug builds and otherwise ignored), and 32-bit consumers of
genuinely 64-bit register values.
