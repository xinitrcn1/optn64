# optn64 core: FreeBSD i386 system call layer.
#
# The kernel takes arguments on the stack above a dummy return address and
# reports errors with CF set and errno in %eax.  These wrappers take core-ABI
# register arguments and return -errno on failure.

	.include "defs.inc"

	.text

# sys_exit(eax=code) -- never returns
	.globl sys_exit
sys_exit:
	pushl %eax
	pushl $0
	movl $SYS_exit, %eax
	int $0x80
	hlt

# sys_read(eax=fd, edx=buf, ecx=len) -> eax=bytes | -errno
	.globl sys_read
sys_read:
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

# sys_write(eax=fd, edx=buf, ecx=len) -> eax=bytes | -errno
	.globl sys_write
sys_write:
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

# sys_open(eax=path, edx=flags, ecx=mode) -> eax=fd | -errno
	.globl sys_open
sys_open:
	pushl %ecx
	pushl %edx
	pushl %eax
	pushl $0
	movl $SYS_open, %eax
	int $0x80
	jnc 1f
	negl %eax
1:	addl $16, %esp
	ret

# sys_close(eax=fd)
	.globl sys_close
sys_close:
	pushl %eax
	pushl $0
	movl $SYS_close, %eax
	int $0x80
	addl $8, %esp
	ret

# sys_lseek(eax=fd, edx=offset (32-bit, sign-extended), ecx=whence)
#   -> eax=low 32 bits of new offset | -errno
	.globl sys_lseek
sys_lseek:
	pushl %ecx		# whence
	pushl %edx
	sarl $31, (%esp)	# offset high = sign of low
	pushl %edx		# offset low
	pushl %eax		# fd
	pushl $0
	movl $SYS_lseek, %eax
	int $0x80
	jnc 1f
	negl %eax
1:	addl $20, %esp
	ret

# sys_mmap(eax=len, edx=prot, ecx=flags, [esp+4]=fd) -> eax=addr | -errno
# offset is always 0.  Caller pushes fd and pops it afterwards.
	.globl sys_mmap
sys_mmap:
	pushl $0		# off high
	pushl $0		# off low
	pushl 12(%esp)		# fd
	pushl %ecx
	pushl %edx
	pushl %eax
	pushl $0		# addr
	pushl $0		# dummy return address
	movl $SYS_mmap, %eax
	int $0x80
	jnc 1f
	negl %eax
1:	addl $32, %esp
	ret

# map_anon(eax=len, edx=prot) -> eax=addr | -errno
	.globl map_anon
map_anon:
	pushl $-1
	movl $MAP_PRIVATE|MAP_ANON, %ecx
	call sys_mmap
	addl $4, %esp
	ret

# sys_clock_ns() -> edx:eax = CLOCK_MONOTONIC in nanoseconds
	.globl sys_clock_ns
sys_clock_ns:
	subl $8, %esp		# struct timespec { time_t sec (32 on i386); long nsec; }
	movl %esp, %eax
	pushl %eax		# &ts
	pushl $4		# CLOCK_MONOTONIC
	pushl $0
	movl $SYS_clock_gettime, %eax
	int $0x80
	addl $12, %esp
	movl (%esp), %eax	# sec
	movl $1000000000, %ecx
	mull %ecx
	addl 4(%esp), %eax
	adcl $0, %edx
	addl $8, %esp
	ret
