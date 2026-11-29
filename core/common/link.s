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

# link_send_big(eax=tag, edx=payload, ecx=len) -- header, then the payload
	.globl link_send_big
link_send_big:
	pushl %edx
	pushl %ecx
	movb %al, scratch
	movl %ecx, scratch+4
	movl $scratch, %edx
	movl $MSG_HDR, %ecx
	call write_full
	popl %ecx
	popl %edx
	jmp write_full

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
	cmpl $MSG_FLASH, %eax
	jne 7f
	movl %edx, %ecx
	call flash_receive
	jmp 1b
7:	cmpl $MSG_EEPROM, %eax
	jne 9f
	movl %edx, %ecx
	call eeprom_receive
	jmp 1b
9:
	.ifdef DEBUG
	cmpl $MSG_DBGREQ, %eax
	jne 5f
	cmpl $12, %edx			# {4, guest address, byte}: poke RDRAM
	jne 10f
	movl $dbg_what, %edx
	movl $12, %ecx
	call read_full
	movl dbg_what+4, %eax
	xorl $3, %eax
	andl $0x007FFFFF, %eax
	movb dbg_what+8, %cl
	movb %cl, rdram(%eax)
	jmp 1b
10:	cmpl $4, %edx
	jne 5f
	movl $dbg_what, %edx
	movl $4, %ecx
	call read_full
	cmpl $2, dbg_what
	jne 6f
	movl $2, gfx_trace		# next two graphics tasks log their commands
	jmp 1b
6:	cmpl $3, dbg_what
	jne 8f
	movl $2, gfx_capture		# next two graphics tasks dump their inputs
	jmp 1b
8:	movl $1, dbg_req
	jmp 1b
5:
	.endif
	movl %edx, %eax
	call link_skip
	jmp 1b
2:	cmpl $4, %edx
	jne gone
	movl $input_word, %edx
	movl $4, %ecx
	call read_full
	.ifdef DEBUG
	cmpl $0, dbg_req
	je 4f
	movl $0, dbg_req
	call dbg_dump_state
4:
	.endif
	ret
3:	movl $EXIT_OK, %eax
	jmp plat_exit

	.ifdef DEBUG
	.bss
	.globl gfx_trace, gfx_capture
gfx_trace:	.space 4		# graphics tasks still to trace / capture
gfx_capture:	.space 4
dbg_req:	.space 4
dbg_what:	.space 12
dbg_hdr:	.space MSG_HDR + 16
	.text
# dbg_blob(eax=name zstr, edx=data, ecx=len) -- MSG_DBGDUMP to the shim
	.globl dbg_blob
dbg_blob:
	pushl %esi
	pushl %edi
	pushl %ebx
	movl %edx, %ebx
	pushl %ecx
	movb $MSG_DBGDUMP, dbg_hdr
	leal 16(%ecx), %edx
	movl %edx, dbg_hdr+4
	movl %eax, %esi
	movl $dbg_hdr+MSG_HDR, %edi
	movl $16, %ecx
1:	lodsb
	stosb
	testb %al, %al
	jz 2f
	decl %ecx
	jnz 1b
2:	movl $dbg_hdr, %edx
	movl $MSG_HDR+16, %ecx
	call write_full
	popl %ecx
	movl %ebx, %edx
	call write_full
	popl %ebx
	popl %edi
	popl %esi
	ret

# dbg_dump_state -- RDRAM, CPU and RCP registers
dbg_dump_state:
	movl $n_rdram, %eax
	movl $rdram, %edx
	movl $0x00800000, %ecx
	call dbg_blob
	movl $n_cpu, %eax
	movl $gpr, %edx
	movl $32*8+16+32*8+32*4+4, %ecx	# gpr hi lo fpr cop0 pc
	call dbg_blob
	movl $n_spmem, %eax
	movl $spmem, %edx
	movl $0x2000, %ecx
	call dbg_blob
	movl $n_trace, %eax		# block trace ring and its position
	movl $trace_ring, %edx
	movl $65536*4+4, %ecx
	call dbg_blob
	.ifdef PROFILE
	.ifdef HLE			# (the profile tables are the HLE recompiler's)
	movb $'r', n_chunk+1		# profNN.bin / plogNN.bin, 4 MiB each
	movb $'o', n_chunk+2
	movb $'f', n_chunk+3
	movl $prof_tab, %edx
	movl prof_n, %ecx
	shll $5, %ecx
	call dbg_chunks
	movb $'l', n_chunk+1
	movb $'g', n_chunk+3
	movb $'o', n_chunk+2
	movl $plog, %edx
	movl plog_n, %ecx
	shll $2, %ecx
	call dbg_chunks
	.endif
	.endif
	ret

	.ifdef PROFILE
# dbg_chunks(edx=data, ecx=len) -- blobs n_chunk with NN = 00, 01, ...
dbg_chunks:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %edx, %esi
	movl %ecx, %edi
	xorl %ebx, %ebx
1:	movl %ebx, %eax			# NN
	movb $10, %cl
	divb %cl
	addb $'0', %al
	addb $'0', %ah
	movb %al, n_chunk+4
	movb %ah, n_chunk+5
	movl %edi, %ecx
	cmpl $0x400000, %ecx
	jbe 2f
	movl $0x400000, %ecx
2:	pushl %ecx
	movl $n_chunk, %eax
	movl %esi, %edx
	call dbg_blob
	popl %ecx
	addl %ecx, %esi
	subl %ecx, %edi
	incl %ebx
	testl %edi, %edi
	jnz 1b
	popl %edi
	popl %esi
	popl %ebx
	ret
	.data
n_chunk: .asciz "prof00.bin"
	.text
	.endif
	.section .rodata
n_rdram: .asciz "rdram.bin"
n_cpu:	.asciz "cpu.bin"
n_spmem: .asciz "spmem.bin"
n_trace: .asciz "trace.bin"
	.text
	.endif
