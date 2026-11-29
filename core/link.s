# optn64 core: message link to the shim (docs/ipc.md).
#
# Everything goes through plat_read/plat_write on LINK_FD.  Messages are an
# 8-byte header { u8 tag; u8 pad[3]; u32 len } and len payload bytes.

	.include "defs.inc"

	.bss
	.balign 16
	.globl fb_pixels, input_word
hdr:		.space 8
input_word:	.space 4		# last controller word from the shim
scratch:	.space 4096
fb_msg:		.space MSG_HDR + 4	# 'F' header + u16 w, u16 h
fb_pixels:	.space FB_MAX_W * FB_MAX_H * 4	# must follow fb_msg

	.text

# read_full(edx=buf, ecx=len) -- exits quietly if the shim is gone
read_full:
	pushl %ebx
	pushl %esi
	movl %edx, %ebx
	movl %ecx, %esi
1:	testl %esi, %esi
	jz 2f
	movl $LINK_FD, %eax
	movl %ebx, %edx
	movl %esi, %ecx
	call plat_read
	testl %eax, %eax
	jle gone
	addl %eax, %ebx
	subl %eax, %esi
	jmp 1b
2:	popl %esi
	popl %ebx
	ret

# write_full(edx=buf, ecx=len)
	.globl write_full
write_full:
	pushl %ebx
	pushl %esi
	movl %edx, %ebx
	movl %ecx, %esi
1:	testl %esi, %esi
	jz 2f
	movl $LINK_FD, %eax
	movl %ebx, %edx
	movl %esi, %ecx
	call plat_write
	testl %eax, %eax
	jle gone
	addl %eax, %ebx
	subl %eax, %esi
	jmp 1b
2:	popl %esi
	popl %ebx
	ret

gone:	movl $EXIT_LINK, %eax
	jmp plat_exit

# link_recv() -> eax = tag, edx = payload length (payload not yet read)
	.globl link_recv
link_recv:
	movl $hdr, %edx
	movl $MSG_HDR, %ecx
	call read_full
	movzbl hdr, %eax
	movl hdr+4, %edx
	ret

# link_payload(edx=buf, ecx=len) -- read a payload
	.globl link_payload
link_payload:
	jmp read_full

# link_skip(eax=len) -- discard a payload
	.globl link_skip
link_skip:
	pushl %ebx
	movl %eax, %ebx
1:	testl %ebx, %ebx
	jz 2f
	movl %ebx, %ecx
	cmpl $4096, %ecx
	jbe 3f
	movl $4096, %ecx
3:	subl %ecx, %ebx
	movl $scratch, %edx
	call read_full
	jmp 1b
2:	popl %ebx
	ret

# link_send(eax=tag, edx=payload, ecx=len) -- small messages only (len<=4088)
	.globl link_send
link_send:
	pushl %esi
	pushl %edi
	movb %al, scratch
	movl %ecx, scratch+4
	movl %edx, %esi
	leal scratch+8, %edi
	pushl %ecx
	rep movsb
	popl %ecx
	addl $MSG_HDR, %ecx
	movl $scratch, %edx
	call write_full
	popl %edi
	popl %esi
	ret

# core_exit(eax=code) -- tell the shim, then exit
	.globl core_exit
core_exit:
	pushl %eax
	movl %esp, %edx
	movl $4, %ecx
	movl $MSG_QUIT, %eax
	call link_send
	popl %eax
	jmp plat_exit

# fb_publish(eax=width, edx=height) -- send fb_pixels, then block until the
# shim's input message (the frame ack, sent after pacing) arrives.
	.globl fb_publish
fb_publish:
	movb $MSG_FRAME, fb_msg
	movw %ax, fb_msg+MSG_HDR
	movw %dx, fb_msg+MSG_HDR+2
	imull %edx, %eax
	leal 4(,%eax,4), %ecx
	movl %ecx, fb_msg+4
	addl $MSG_HDR, %ecx
	movl $fb_msg, %edx
	call write_full
	# fall through

# wait_input -- consume messages until an input word arrives
	.globl wait_input
wait_input:
1:	call link_recv
	cmpl $MSG_INPUT, %eax
	je 2f
	cmpl $MSG_EXIT, %eax
	je 3f
	movl %edx, %eax
	call link_skip
	jmp 1b
2:	cmpl $4, %edx
	jne gone
	movl $input_word, %edx
	movl $4, %ecx
	jmp read_full
3:	movl $EXIT_OK, %eax
	jmp plat_exit
