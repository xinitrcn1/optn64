# optn64 core: platform layer, FreeBSD i386.
#
# This is the ONLY file that talks to an operating system, and it exports
# exactly three entry points.  Porting the core (e.g. to an MS-DOS 32-bit
# loader) means replacing this file and nothing else.
#
#   plat_read(eax=fd, edx=buf, ecx=len)  -> eax = bytes (>0), 0 EOF, <0 error
#   plat_write(eax=fd, edx=buf, ecx=len) -> eax = bytes (>0), <0 error
#   plat_exit(eax=code)                  -> never returns
#
# FreeBSD i386: int $0x80, number in eax, args on the stack above a dummy
# return address, CF set on error.

	.set SYS_exit,	1
	.set SYS_read,	3
	.set SYS_write,	4

	.text

	.globl plat_read
plat_read:
	pushl %ecx
	pushl %edx
	pushl %eax
	pushl $0
	movl $SYS_read, %eax
	int $0x80
	jnc 1f
	negl %eax
1:	addl $16, %esp
	ret

	.globl plat_write
plat_write:
	pushl %ecx
	pushl %edx
	pushl %eax
	pushl $0
	movl $SYS_write, %eax
	int $0x80
	jnc 1f
	negl %eax
1:	addl $16, %esp
	ret

	.globl plat_exit
plat_exit:
	pushl %eax
	pushl $0
	movl $SYS_exit, %eax
	int $0x80
	hlt
