# optn64 core: shared definitions.  AT&T syntax, GNU as --32.
#
# Core calling convention (docs/abi.md):
#   args      %eax, %edx, %ecx      (more: by convention per routine)
#   return    %eax  (64-bit: %edx:%eax)
#   clobbered %eax %ecx %edx %xmm0-%xmm7 flags
#   preserved %ebx %esi %edi %ebp %esp
#
# The core's only OS contact is core/plat.s: plat_read, plat_write,
# plat_exit.  All memory is static (.bss / .jit).

	.include "layout.inc"

# Debug-only diagnostics to fd 2.  In release builds these expand to nothing.
# DMSG "text"     -- write text, all registers and flags preserved
# DHEX reg/mem    -- write a 32-bit value as 8 hex digits, preserved
# Time: the scheduler counts ticks of CPI CPU cycles, and every guest
# instruction costs one tick.  A VR4300 running game code averages well
# over one cycle per instruction (cache misses, RDRAM latency, multiply and
# divide stalls); charging 1 made game code finish too early relative to
# the RSP, DMA and VI (OoT's pause raced its own display list).  With
# CPI = 2 a tick is also exactly one COP0 Count tick.
	.set CPI,		2
	.set TICK_HZ,		93750000 / CPI

	.macro DMSG s
	.ifdef DEBUG
	.pushsection .rodata.dbg, "a"
9001:	.asciz "\s"
	.popsection
	pushfl
	pushal
	movl $9001b, %eax
	call dbg_puts
	popal
	popfl
	.endif
	.endm

	.macro DHEX v
	.ifdef DEBUG
	pushfl
	pushal
	movl \v, %eax
	call dbg_hex
	popal
	popfl
	.endif
	.endm

	.macro DNL
	DMSG "\n"
	.endm

# host-instruction accounting of the block being compiled (profile ratio):
# c_host total, c_cat[0..3] by kind: template, cache moves, edges, opt code
	.macro HPUSH
	pushl c_host
	pushl c_cat
	pushl c_cat+4
	pushl c_cat+8
	pushl c_cat+12
	.endm
	.macro HPOP
	popl c_cat+12
	popl c_cat+8
	popl c_cat+4
	popl c_cat
	popl c_host
	.endm
	.macro HZERO
	movl $0, c_host
	movl $0, c_cat
	movl $0, c_cat+4
	movl $0, c_cat+8
	movl $0, c_cat+12
	.endm

# RDTSC -- the instruction as bytes: the HLE core assembles for the i486,
# so every use is behind cpu_tsc (or TSCPROF, which needs a TSC)
	.macro RDTSC
	.byte 0x0F, 0x31
	.endm

# TSCPROF (OPTDEFS): cumulative rdtsc time of a phase, for machines without a
# profiler (the DOS bench); never read by emulation.  The DOS core reads
# dos_clock (the TSC, or the PIT on a 486: 1193182 Hz).
	.macro TSCP_CLK
	.ifdef DOS
	call dos_clock
	.else
	RDTSC
	.endif
	.endm
	.macro TSCP_BEGIN
	.ifdef TSCPROF
	pushl %eax
	pushl %edx
	TSCP_CLK
	movl %eax, tscp_t0
	movl %edx, tscp_t0+4
	popl %edx
	popl %eax
	.endif
	.endm
	.macro TSCP_END cnt
	.ifdef TSCPROF
	pushl %eax
	pushl %edx
	TSCP_CLK
	subl tscp_t0, %eax
	sbbl tscp_t0+4, %edx
	addl %eax, \cnt
	adcl %edx, \cnt+4
	popl %edx
	popl %eax
	.endif
	.endm
	.macro TSCP_BEGIN1
	.ifdef TSCPROF
	pushl %eax
	pushl %edx
	TSCP_CLK
	movl %eax, tscp_t1
	movl %edx, tscp_t1+4
	popl %edx
	popl %eax
	.endif
	.endm
	.macro TSCP_END1 cnt
	.ifdef TSCPROF
	pushl %eax
	pushl %edx
	TSCP_CLK
	subl tscp_t1, %eax
	sbbl tscp_t1+4, %edx
	addl %eax, \cnt
	adcl %edx, \cnt+4
	popl %edx
	popl %eax
	.endif
	.endm

	.ifdef DOS
	.include "dos.inc"		# the loader's calls (core/dos)
	.ifndef NO_REGION
	.set DOS_REGION, 1
	.endif
	.endif
