# CPU: VR4300 dynamic recompiler

## Target baseline

Generated and hand-written code runs on a **Pentium Pro (i686)**: integer
ops, CMOV, x87 with FCOMI/FUCOMI. Every core file is assembled with
`as --32 -march=i686`, so any MMX/SSE instruction is a build error. SSE
paths may be added later as optional variants chosen at run time.

## Guest state (`core/cpu.s`)

The core is static and not position-independent. Guest registers sit at
absolute addresses: `gpr` (32 × 8 bytes, low word first), `r_hi`, `r_lo`,
`fpr` (32 × 8), `fcr31`, `cop0` (32 × 4), `pc`. Generated code addresses
them directly, so no register is reserved.

## Translation

`cpu_run` is the dispatcher. It translates `pc` through `vtlb_r`, looks
the RDRAM physical address up in `blk_tab` (one entry per word; a block
records its virtual address in the word before its code), compiles on a
miss, and `call`s the block. A block runs until:

- a branch or jump plus its delay slot,
- a block-ending op (MTC0, TLB writes, ERET, SYSCALL...),
- the end of its 4 KiB page, or 128 instructions.

The block subtracts its length from `cyc_left`, sets `pc` and returns.
`beq r0,r0,.` with a nop delay slot compiles to an idle exit that ends
the time slice.

Per-instruction x86 comes from `tools/mips.spec` through
`tools/genrec.py`, using copy-and-patch (Xu & Kjolstad, OOPSLA 2021).
Each template is AT&T assembly whose operands are undefined *hole*
symbols:

| Hole | Value patched in |
|---|---|
| `RS RT RD` (`+4` for the high word) | `&gpr[n]` |
| `FS FT FD` / `FSD FTD FDD` | FPR address, 32/64-bit view, per Status.FR |
| `SIMM SIMMHI UIMM SA LUI LUIHI` | immediates |
| `PC LINK TARGET EPC INSN CYC ARG0` | addresses and counts |

GNU as emits a relocation for every hole. The generator turns those into
patch entries `{offset, kind, size}`. Relocations against core symbols
stay link-time constants, and `call helper` becomes a run-time rel32
patch. At run time, `emit_tpl` copies the bytes and adds `fv[kind]` to
each hole. Ops the spec marks `hop` are a template calling a helper with
`eax = insn`, `edx = epc`.

Writes whose destination is `r0` are not emitted. Delay slots are emitted
inline. `EPC` for a delay-slot instruction is the branch address | 1,
which `cpu_exception` turns into `Cause.BD`.

## Memory

See [architecture.md](architecture.md#memory-representation) for the
word-native layout. `vtlb_r`/`vtlb_w` (one entry per 4 KiB virtual page)
hold `host_page - guest_page`. Templates do one table load and one test
before the access. A zero entry takes the slow path (`mem_r*`/`mem_w*`
in `core/mem.s`), which translates through KSEG0/1 or the 32-entry TLB
and dispatches to RDRAM, SP memory, ROM, PIF RAM or the RCP registers.
TLB pages are installed into the tables lazily and dropped on any TLB or
ASID change.

## Self-modifying code

When a block is compiled, its RDRAM page is marked in `page_code` and the
page's `vtlb_w` entries are cleared. The first store to the page then
takes the slow path, which forgets the page's blocks (`code_invalidate`)
and restores fast writes. PI, SI and SP DMA into RDRAM invalidate their
range directly. Old code stays in the cache until it fills (16 MiB), so a
block that overwrites its own page still returns safely.

## Time

The clock counts guest instructions (1 instruction = 1 cycle at
93.75 MHz). `Count` runs at half of it. Events (VI field, Count=Compare,
AI buffer end, RSP task end) shorten the current slice. The dispatcher
runs due events when `cyc_left` reaches zero, and checks interrupts when
`irq_check` is set.

## FPU (x87)

The x87 control word keeps 53-bit precision, with rounding mirroring
`FCR31.RM` (`fpu_cw`, updated by CTC1). Single-precision ops are computed
at double precision and rounded again on store. For + − × ÷ √ that double
rounding is innocuous (Figueroa, SIGNUM 1995). ROUND/TRUNC/CEIL/FLOOR
load a fixed control word around `fistp`. ABS/NEG/MOV are integer bit
operations. Compares use `fucomip`, whose flags match the MIPS
unordered/equal/less predicates.

## Not modelled

ADD/ADDI/SUB/DADD overflow traps, LL/SC link bit, address-error
exceptions, cache instructions (write tracking covers them), and
trap instructions (logged in debug builds and otherwise ignored).
