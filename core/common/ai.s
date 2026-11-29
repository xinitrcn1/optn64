# optn64 core: AI output -- audio buffers the game hands to the AI go to the
# shim as host-order s16 stereo frames (shared by the HLE and LLE cores).

	.include "defs.inc"

	.set RDMASK,	0x007FFFFF
	.set VI_CLOCK_PAL, 49656530
	.set VI_CLOCK_NTSC, 48681812

	.bss
	.balign 16
au_out:		.space 0x40000		# AI buffer converted for the shim
au_lastrate:	.space 4
au_rate_msg:	.space 8

	.text
# ------------------------------------------------------------------ AI output

# audio_out(eax=dram addr, edx=bytes) -- hand an AI buffer to the shim as
# host-order s16 L,R frames; announce the rate when DACRATE changes.
	.globl audio_out
audio_out:
	pushl %esi
	pushl %edi
	pushl %ebx
	movl %eax, %esi
	andl $RDMASK & ~7, %esi
	movl %edx, %ebx
	andl $0x3FFF8, %ebx
	jz 9f
	movl ai_regs+4*4, %eax		# rate = VI clock / (DACRATE + 1)
	andl $0x3FFF, %eax
	cmpl au_lastrate, %eax
	je 1f
	movl %eax, au_lastrate
	leal 1(%eax), %ecx
	movl $VI_CLOCK_PAL, %eax
	cmpl $0, tv_type
	je 2f
	movl $VI_CLOCK_NTSC, %eax
2:	xorl %edx, %edx
	divl %ecx
	movl %eax, au_rate_msg
	movl vi_hz, %eax
	movl %eax, au_rate_msg+4
	movl $MSG_RATE, %eax
	movl $au_rate_msg, %edx
	movl $8, %ecx
	call link_send
1:	movl $au_out, %edi		# guest word L<<16|R -> host L,R
	movl %ebx, %ecx
	shrl $2, %ecx
3:	movl rdram(%esi), %eax
	roll $16, %eax
	movl %eax, (%edi)
	addl $4, %esi
	andl $RDMASK, %esi
	addl $4, %edi
	decl %ecx
	jnz 3b
	.ifdef DOS
	movl $au_out, %eax		# the DOS sound card (core/dos/snd.s)
	movl %ebx, %edx
	movl au_rate_msg, %ecx
	call snd_play
	.endif
	movl $MSG_AUDIO, %eax
	movl $au_out, %edx
	movl %ebx, %ecx
	call link_send_big
9:	popl %ebx
	popl %edi
	popl %esi
	ret
