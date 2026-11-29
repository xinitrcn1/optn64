# optn64 core: entry, shim link, frame publishing.

	.include "defs.inc"

	.bss
	.balign 4
	.globl shm_base
shm_base:	.space 4
fb_back:	.space 4		# index of the buffer being drawn (0/1)
ack_owed:	.space 4		# 1 while the shim holds a published frame
msgbuf:		.space 4
frame_no:	.space 4

	.text

	.globl _start
_start:
	cld
	movl (%esp), %ecx		# argc
	cmpl $2, %ecx
	jne .Lusage
	movl 8(%esp), %ebx		# argv[1]

	call shm_attach
	movl %ebx, %eax
	call rom_load

	movl shm_base, %eax
	movl $50, H_VI_HZ(%eax)
	call test_pattern		# M0: no emulation yet

.Lusage:
	movl $2, %eax
	jmp core_exit

# shm_attach -- map the shim's region on fd SHM_FD and check it
shm_attach:
	pushl $SHM_FD
	movl $SHM_SIZE, %eax
	movl $PROT_READ|PROT_WRITE, %edx
	movl $MAP_SHARED, %ecx
	call sys_mmap
	addl $4, %esp
	cmpl $-4096, %eax
	ja 1f
	cmpl $SHM_MAGIC, H_MAGIC(%eax)
	jne 1f
	cmpl $SHM_VERSION, H_VERSION(%eax)
	jne 1f
	movl %eax, shm_base
	ret
1:	movl $4, %eax			# not started by the shim: just exit
	jmp sys_exit

# core_exit(eax=code) -- tell the shim, then exit
	.globl core_exit
core_exit:
	movl %eax, %ebx
	movb $MSG_QUIT, msgbuf
	movb %bl, msgbuf+1
	movl $SOCK_FD, %eax
	movl $msgbuf, %edx
	movl $2, %ecx
	call sys_write
	movl %ebx, %eax
	jmp sys_exit

# fb_draw_ptr() -> eax = host address of the back buffer
	.globl fb_draw_ptr
fb_draw_ptr:
	movl shm_base, %eax
	cmpl $0, fb_back
	jne 1f
	addl $FB_OFF0, %eax
	ret
1:	addl $FB_OFF1, %eax
	ret

# wait_ack -- block until the shim has shown the previous frame
wait_ack:
	cmpl $0, ack_owed
	je 2f
1:	movl $SOCK_FD, %eax
	movl $msgbuf, %edx
	movl $1, %ecx
	call sys_read
	cmpl $1, %eax
	jne .Lgone
	cmpb $MSG_EXIT, msgbuf
	je .Lgone
	cmpb $MSG_ACK, msgbuf
	jne 1b
	movl $0, ack_owed
2:	ret
.Lgone:
	xorl %eax, %eax
	jmp sys_exit

# fb_publish(eax=width, edx=height) -- hand the back buffer to the shim and
# flip.  Waits for the previous frame's ack first, so the shim paces us.
	.globl fb_publish
fb_publish:
	pushl %ebx
	movl %eax, %ebx
	pushl %edx
	call wait_ack
	popl %edx
	movl shm_base, %ecx
	movl %ebx, H_FB_W(%ecx)
	movl %edx, H_FB_H(%ecx)
	movl frame_no, %eax
	movl %eax, H_FRAME(%ecx)	# index of the frame being handed over
	incl frame_no
	movb $MSG_FRAME, msgbuf
	movb fb_back, %al
	movb %al, msgbuf+1
	movl $SOCK_FD, %eax
	movl $msgbuf, %edx
	movl $2, %ecx
	call sys_write
	movl $1, ack_owed
	xorl $1, fb_back
	popl %ebx
	ret

# test_pattern -- moving XOR pattern at 320x240, forever
test_pattern:
	xorl %esi, %esi			# frame number
1:	call fb_draw_ptr
	movl %eax, %edi
	xorl %edx, %edx			# y
2:	xorl %ecx, %ecx			# x
3:	movl %ecx, %eax
	addl %esi, %eax
	xorl %edx, %eax
	movl %eax, %ebx
	shll $8, %ebx
	orl %edx, %ebx
	shll $8, %ebx
	movb %al, %bl
	addb %cl, %bl
	movl %ebx, (%edi)
	addl $4, %edi
	incl %ecx
	cmpl $320, %ecx
	jb 3b
	incl %edx
	cmpl $240, %edx
	jb 2b
	movl $320, %eax
	movl $240, %edx
	call fb_publish
	incl %esi
	jmp 1b
