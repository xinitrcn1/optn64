# core/dos/gusmax.s -- Gravis UltraSound MAX: its CS4231 codec (base + 10Ch)
# plays the host ring itself, like the SB16: 16-bit signed stereo, auto-init
# DMA over the 64 KiB ring on the board's DMA channel (the GUS latch, play and
# record combined), single-DMA mode, no IRQ.  Its rates come from two
# crystals; the nearest to the AI rate is used (32000, 22050, 44100, 48000
# exactly; 31995 plays 0.02% sharp).  The GF1 stays out of reset, DAC off.

	.include "defs.inc"
	.include "dos.inc"

	.set SH_DRV, 4

	.section .rodata
	.balign 4
gm_tab:	.long gm_name, gm_start, gm_pos, ring_write, ring_played, sb_commit, gm_stop, 0
gm_name:	.asciz "gusmax"
# codec rates: Hz, I8 clock bits (CFS << 1 | CSS)
gm_rates:
	.long 5512, 0x01,  6615, 0x0F,  8000, 0x00,  9600, 0x0E,  11025, 0x03
	.long 16000, 0x02,  18900, 0x05,  22050, 0x07,  27429, 0x04,  32000, 0x06
	.long 33075, 0x0D,  37800, 0x09,  44100, 0x0B,  48000, 0x0C,  0, 0

	.bss
gm_base:	.space 4		# codec: index, data, status

	.text

# gm_detect() -> eax = driver table, or 0: a GF1 with a codec at +10Ch
	.globl gm_detect
gm_detect:
	call gus_detect
	testl %eax, %eax
	jz 9f
	movl gus_base, %edx
	addl $0x10C, %edx
	movl %edx, gm_base
	movb $0x0C, %al			# index I12, read back
	outb %al, %dx
	inb %dx, %al
	andb $0x9F, %al
	cmpb $0x0C, %al
	jne 8f
	incl %edx			# I12 (MODE/ID): not an open bus
	inb %dx, %al
	cmpb $0xFF, %al
	je 8f
	movl $3, snd_hdr+SH_DRV
	movl $gm_tab, %eax
	ret
8:	xorl %eax, %eax
9:	ret

# cw(ecx=index | 40h for MCE, eax=value) -- a codec register
cw:
	pushl %eax
	call cwait
	movl gm_base, %edx
	movb %cl, %al
	outb %al, %dx
	incl %edx
	popl %eax
	outb %al, %dx
	ret

# cwait -- until the codec is out of initialisation (index bit 7)
cwait:
	pushl %ecx
	movl gm_base, %edx
	movl $100000, %ecx
1:	inb %dx, %al
	testb $0x80, %al
	jz 2f
	loop 1b
2:	popl %ecx
	ret

# gm_start(eax=rate) -> eax = codec rate
gm_start:
	pushl %ebx
	pushl %esi
	movl %eax, %ebx			# nearest codec rate
	movl $gm_rates, %esi
	movl $-1, %ecx			# best distance
	xorl %edx, %edx
1:	movl (%esi), %eax
	testl %eax, %eax
	jz 3f
	subl %ebx, %eax
	jns 2f
	negl %eax
2:	cmpl %ecx, %eax
	jae 4f
	movl %eax, %ecx
	movl %esi, %edx
4:	addl $8, %esi
	jmp 1b
3:	movl %edx, %esi			# esi -> rate, bits
	movl $0x4C, %ecx		# GF1 running, DAC off
	movl $1, %eax
	call gw8
	call gus_latch
	movl $0x49, %ecx		# MCE: I9 off (playback off, single DMA)
	movl $0x04, %eax
	call cw
	movl $0x48, %ecx		# I8: 16-bit signed, stereo, rate
	movl 4(%esi), %eax
	orl $0x50, %eax
	call cw
	movl $0x49, %ecx		# I9: single DMA, autocalibrate
	movl $0x0C, %eax
	call cw
	call cwait
	movl gm_base, %edx		# MCE off: autocalibration runs
	xorl %eax, %eax
	outb %al, %dx
	call cwait
	movl $10000, %ebx		# until I11 ACI (bit 5) clears
5:	movl gm_base, %edx
	movb $0x0B, %al
	outb %al, %dx
	incl %edx
	inb %dx, %al
	testb $0x20, %al
	jz 6f
	decl %ebx
	jnz 5b
6:	movl $0x0A, %ecx		# I10: no interrupts
	xorl %eax, %eax
	call cw
	movl $0x06, %ecx		# I6/I7: DAC unmuted, 0 dB
	xorl %eax, %eax
	call cw
	movl $0x07, %ecx
	xorl %eax, %eax
	call cw
	movl $0x0F, %ecx		# I15, I14: count (interrupts only)
	movl $0xFF, %eax
	call cw
	movl $0x0E, %ecx
	movl $0xFF, %eax
	call cw
	movl gus_dma, %eax		# the ring, auto-init
	movl snd_buf, %edx
	movl $65536, %ecx
	movl $0x58, %ebx
	call dma_start
	movl $0x09, %ecx		# I9: playback on
	movl $0x05, %eax
	call cw
	movl gm_base, %edx		# (clear a pending interrupt)
	addl $2, %edx
	xorl %eax, %eax
	outb %al, %dx
	movl (%esi), %eax
	popl %esi
	popl %ebx
	ret

# gm_pos() -> eax = play position, frames mod 16384
gm_pos:
	movl gus_dma, %eax
	call dma_addr
	subl snd_buf, %eax
	andl $0xFFFF, %eax
	shrl $2, %eax
	ret

# gm_stop -- playback off, the channel masked
gm_stop:
	movl $0x09, %ecx
	movl $0x04, %eax
	call cw
	movl gus_dma, %eax
	jmp dma_stop
