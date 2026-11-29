# core/dos/sb16.s -- Sound Blaster 16: 16-bit signed stereo, auto-init DMA
# over the whole 64 KiB ring (snd.s), the rate set directly (DSP 41h).  The
# play position is the 8237's current address; IRQs stay off (the DSP's
# interrupt is acknowledged on every poll so it never waits for one).
#
# Settings: BLASTER (A = base, H = 16-bit DMA, D = 8-bit DMA), else a DSP
# reset at 220h/240h/260h/280h and the DMA channels from mixer register 81h.
# Without a 16-bit channel the 16-bit data goes over the 8-bit one.

	.include "defs.inc"
	.include "dos.inc"

	.set SH_DRV, 4
	.set SH_BASE, 8
	.set SH_DMA, 12

	.section .rodata
	.balign 4
sb_tab:	.long sb_name, sb_start, sb_pos, sb_write, sb_played, sb_commit, sb_stop, 0
sb_name:	.asciz "sb16"
s_blaster:	.asciz "BLASTER="
sb_ports:	.word 0x220, 0x240, 0x260, 0x280, 0

	.bss
sb_base:	.space 4
sb_dma:		.space 4
sb_h:		.space 4		# from BLASTER: 16-bit / 8-bit DMA (+1, 0 = none)
sb_d:		.space 4

	.text

# sb_detect() -> eax = driver table, or 0
	.globl sb_detect
sb_detect:
	pushl %ebx
	pushl %esi
	movl $s_blaster, %eax
	call env_get
	testl %eax, %eax
	jz 5f
	movl %eax, %esi			# BLASTER=A220 I5 D1 H5 T6
1:	movzbl (%esi), %eax
	testl %eax, %eax
	jz 4f
	incl %esi
	orb $0x20, %al
	cmpb $'a', %al
	jne 2f
	movl $16, %ecx
	call parse_num
	movl %eax, sb_base
	jmp 1b
2:	cmpb $'h', %al
	jne 3f
	movl $10, %ecx
	call parse_num
	incl %eax
	movl %eax, sb_h
	jmp 1b
3:	cmpb $'d', %al
	jne 1b
	movl $10, %ecx
	call parse_num
	incl %eax
	movl %eax, sb_d
	jmp 1b
4:	movl sb_base, %edx
	testl %edx, %edx
	jz 5f
	call sb_probe
	jnc 7f
	jmp 8f
5:	movl $sb_ports, %ebx		# probe
6:	movzwl (%ebx), %edx
	testl %edx, %edx
	jz 8f
	movl %edx, sb_base
	call sb_probe
	jnc 7f
	addl $2, %ebx
	jmp 6b
7:	movl sb_h, %eax			# DMA: BLASTER H, mixer 81h, BLASTER D
	decl %eax
	jns 10f
	movl sb_base, %edx
	addl $4, %edx
	movb $0x81, %al
	outb %al, %dx
	incl %edx
	inb %dx, %al
	movl $5, %ecx
	testb $0x20, %al
	jnz 9f
	incl %ecx
	testb $0x40, %al
	jnz 9f
	incl %ecx
	testb $0x80, %al
	jnz 9f
	movl sb_d, %ecx
	decl %ecx
	jns 9f
	xorl %ecx, %ecx
	testb $0x01, %al
	jnz 9f
	incl %ecx
	testb $0x02, %al
	jnz 9f
	movl $3, %ecx
	testb $0x08, %al
	jz 8f
9:	movl %ecx, %eax
10:	movl %eax, sb_dma
	movl %eax, snd_hdr+SH_DMA
	movl sb_base, %eax
	movl %eax, snd_hdr+SH_BASE
	movl $1, snd_hdr+SH_DRV
	movl $sb_tab, %eax
	jmp 11f
8:	xorl %eax, %eax
11:	popl %esi
	popl %ebx
	ret

# sb_probe -- a DSP at sb_base, version 4 or later?  CF set if not
sb_probe:
	call sb_reset
	jc 9f
	movb $0xE1, %al
	call dsp_write
	jc 9f
	call dsp_read
	jc 9f
	pushl %eax
	call dsp_read			# (minor)
	popl %eax
	cmpb $4, %al
	jb 8f
	clc
	ret
8:	stc
9:	ret

# sb_reset -- reset the DSP at sb_base; CF set if none answers 0AAh
sb_reset:
	movl sb_base, %edx
	addl $6, %edx
	movb $1, %al
	outb %al, %dx
	movl $10, %eax
	call udelay
	movl sb_base, %edx
	addl $6, %edx
	xorl %eax, %eax
	outb %al, %dx
	movl $1000, %ecx		# 0AAh within ~1 ms (~1 us per read)
1:	call dsp_read1
	jnc 2f
	loop 1b
	stc
	ret
2:	cmpb $0xAA, %al
	je 3f
	loop 1b
	stc
	ret
3:	clc
	ret

# dsp_read1 -> al, CF set if nothing is waiting
dsp_read1:
	movl sb_base, %edx
	addl $0x0E, %edx
	inb %dx, %al
	testb $0x80, %al
	jz 8f
	subl $4, %edx
	inb %dx, %al
	clc
	ret
8:	stc
	ret

# dsp_read -> al (timeout: CF)
dsp_read:
	pushl %ecx
	movl $100000, %ecx
1:	call dsp_read1
	jnc 9f
	loop 1b
	stc
9:	popl %ecx
	ret

# dsp_write(al) (timeout: CF)
dsp_write:
	pushl %ecx
	movb %al, %ah
	movl sb_base, %edx
	addl $0x0C, %edx
	movl $100000, %ecx
1:	inb %dx, %al
	testb $0x80, %al
	jz 2f
	loop 1b
	stc
	popl %ecx
	ret
2:	movb %ah, %al
	outb %al, %dx
	clc
	popl %ecx
	ret

# sb_start(eax=rate) -> eax = rate played (1000..44100; real cards: 5000 and
# up, AI rates are well above that)
sb_start:
	pushl %ebx
	cmpl $44100, %eax
	jbe 1f
	movl $44100, %eax
1:	cmpl $1000, %eax
	jae 2f
	movl $1000, %eax
2:	movl %eax, %ebx
	call sb_reset
	movl sb_dma, %eax		# the ring, auto-init
	movl snd_buf, %edx
	movl $65536, %ecx
	pushl %ebx
	movl $0x58, %ebx
	call dma_start
	popl %ebx
	movb $0x41, %al			# output rate
	call dsp_write
	movb %bh, %al
	call dsp_write
	movb %bl, %al
	call dsp_write
	movb $0xB6, %al			# 16-bit, D/A, auto-init, FIFO
	call dsp_write
	movb $0x30, %al			# stereo, signed
	call dsp_write
	movb $0xFF, %al			# 32768 samples a block
	call dsp_write
	movb $0x7F, %al
	call dsp_write
	movb $0xD1, %al			# speaker on
	call dsp_write
	movl %ebx, %eax
	popl %ebx
	ret

# sb_pos() -> eax = play position, frames mod 16384
sb_pos:
	movl sb_base, %edx		# acknowledge the 16-bit IRQ
	addl $0x0F, %edx
	inb %dx, %al
	movl sb_dma, %eax
	call dma_addr
	subl snd_buf, %eax
	andl $0xFFFF, %eax
	shrl $2, %eax
	ret

# sb_write(eax=ring pos, edx=src, ecx=frames)
sb_write:
	pushl %esi
	pushl %edi
	movl snd_buf, %edi
	leal (%edi,%eax,4), %edi
	movl %edx, %esi
	rep movsl
	popl %edi
	popl %esi
	ret

# sb_played(eax=ring pos, ecx=frames) -- record (debug) and zero
sb_played:
	pushl %edi
	pushl %ecx
	movl snd_buf, %edi
	leal (%edi,%eax,4), %edi
	movl %edi, %edx
	call snd_cap
	popl %ecx
	xorl %eax, %eax
	rep stosl
	popl %edi
	ret

sb_commit:
	ret

# sb_stop -- end the auto-init transfer, mask the channel, reset the DSP
sb_stop:
	movb $0xD5, %al			# pause 16-bit DMA
	call dsp_write
	movb $0xD9, %al			# exit 16-bit auto-init
	call dsp_write
	movb $0xD3, %al			# speaker off
	call dsp_write
	movl sb_dma, %eax
	call dma_stop
	jmp sb_reset
