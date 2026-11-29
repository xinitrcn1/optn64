# optn64 core: shared definitions.  AT&T syntax, GNU as --32.
#
# Core calling convention (docs/abi.md):
#   args      %eax, %edx, %ecx      (more: by convention per routine)
#   return    %eax  (64-bit: %edx:%eax)
#   clobbered %eax %ecx %edx %xmm0-%xmm7 flags
#   preserved %ebx %esi %edi %ebp %esp
#   %ebp is reserved for the CPU context while emulating (CTX bias, see cpu).

	.include "layout.inc"

# FreeBSD i386 syscall numbers (sys/kern/syscalls.master)
	.set SYS_exit,		1
	.set SYS_read,		3
	.set SYS_write,		4
	.set SYS_open,		5
	.set SYS_close,		6
	.set SYS_munmap,	73
	.set SYS_mprotect,	74
	.set SYS_clock_gettime,	232
	.set SYS_mmap,		477
	.set SYS_lseek,		478

	.set O_RDONLY,		0
	.set O_WRONLY,		1
	.set O_CREAT,		0x200
	.set O_TRUNC,		0x400
	.set PROT_READ,		1
	.set PROT_WRITE,	2
	.set PROT_EXEC,		4
	.set MAP_SHARED,	0x0001
	.set MAP_PRIVATE,	0x0002
	.set MAP_ANON,		0x1000
	.set SEEK_SET,		0
	.set SEEK_END,		2

# Debug-only diagnostics.  In release builds these expand to nothing.
# DMSG "text"     -- write text to stderr, all registers and flags preserved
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
