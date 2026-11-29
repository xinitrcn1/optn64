# optn64 core: debug-only output to fd 2.  Assembled into debug builds only.

	.include "defs.inc"

	.text

# dbg_puts(eax=zstr)
	.globl dbg_puts
dbg_puts:
	movl %eax, %edx
	xorl %ecx, %ecx
1:	cmpb $0, (%edx,%ecx)
	je 2f
	incl %ecx
	jmp 1b
2:	movl $2, %eax
	jmp plat_write

# dbg_hex(eax=value) -- 8 hex digits
	.globl dbg_hex
dbg_hex:
	subl $8, %esp
	movl $8, %ecx
1:	movl %eax, %edx
	andl $15, %edx
	movb hexdig(%edx), %dl
	movb %dl, -1(%esp,%ecx)
	shrl $4, %eax
	decl %ecx
	jnz 1b
	movl %esp, %edx
	movl $8, %ecx
	movl $2, %eax
	call plat_write
	addl $8, %esp
	ret

	.section .rodata
hexdig:	.ascii "0123456789abcdef"
