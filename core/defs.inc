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
