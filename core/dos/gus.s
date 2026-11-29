# core/dos/gus.s -- Gravis UltraSound (GF1): two 16-bit voices, panned hard
# left and right, play two rings in the card's DRAM; the core uploads each
# buffer by DMA (8237 single transfers, polled, never waited for unless a new
# buffer overwrites one in flight).
#
# DRAM: left ring at 00000h, right ring at 10000h, RING 16-bit samples each
# (32 KiB) plus one guard sample (a copy of sample 0: the GF1 interpolates
# with the next sample at the loop point).  The host side of the 64 KiB DMA
# buffer mirrors them: left at +0, right at +8000h.
#
# Rate: the GF1 mixes at 617400 / voices Hz (14..32 active voices); the
# voice count is the largest that still mixes at least at the AI rate, and
# the voices' frequency control (1/512 steps) brings them to the AI rate.
#
# The voices stop at the end of the uploaded data (end address = data end,
# no loop): a card that runs dry stops (silence, no stale audio) and the play
# position (snd.s P) stays at the end of the data; the next buffer restarts
# the voices there.  When the data wraps around the ring, the voices loop
# only if the data ahead outlasts two recent poll gaps (a poll will move the
# end before they get there), else they stop at the ring's end and the next
# poll restarts them at 0 (a machine slower than real time polls less often
# than the ring lasts).  When looping, the stale DRAM past the data is also
# zeroed, as far as two poll gaps (hiccups).
#
# Settings: ULTRASND=base,playDMA,... else (or if nothing is there) DRAM
# probes at 210h..260h, DMA 1.

	.include "defs.inc"
	.include "dos.inc"

	.set RING, 16384
	.set RMASK, RING - 1
	.set SH_DRV, 4
	.set SH_BASE, 8
	.set SH_DMA, 12
	.set SH_UNDER, 40
	.set SH_EXTRA, 92
	.set RBASE, 0x8000		# right ring, voice (word) address
	.set HOSTR, 0x8000		# right ring in the host buffer
	.set V_PLAY, 0x04		# voice control: 16-bit, running, no loop
	.set V_LOOP, 0x0C		# 16-bit, running, loop
	.set V_STOP, 0x07		# 16-bit, stopped

	.section .rodata
	.balign 4
gus_tab:	.long gus_name, gus_start, gus_pos, gus_write, gus_played, gus_commit, gus_stop, 1
gus_name:	.asciz "gus"
s_ultrasnd:	.asciz "ULTRASND="
gus_ports:	.word 0x220, 0x240, 0x260, 0x210, 0x230, 0x250, 0
# GF1 mixing rate for 14..32 active voices
gus_rates:	.long 44100, 41160, 38587, 36317, 34300, 32494, 30870, 29400, 28063, 26843
		.long 25725, 24696, 23746, 22866, 22050, 21289, 20580, 19916, 19293
# DMA latch code by channel
gus_dmacode:	.byte 0, 1, 0, 2, 0, 3, 4, 5

	.bss
	.globl gus_base, gus_dma, gw8
gus_base:	.space 4
gus_dma:	.space 4
gus_U:		.space 4		# frames uploaded (absolute)
gus_T:		.space 4		# upload target (W + zeroed tail)
gus_Wl:		.space 4		# W at the last commit
gus_end:	.space 4		# end position set (ring frames, 0..RING)
gus_xch:	.space 4		# transfer in flight: 0 none, 1 left, 2 right
gus_xa:		.space 4		# its range, ring frames [xa, xb)
gus_xb:		.space 4
gus_gap:	.space 4		# recent poll gap, frames (decaying max)
gus_mode:	.space 4		# voice control set: V_PLAY / V_LOOP, 0 stopped
	.ifdef DEBUG
gus_tmp:	.space 4 * 256
	.endif

	.text

# --- GF1 registers (base + 103h select, 104h data low/word, 105h high)

# gw16(ecx=reg, eax=value)
gw16:
	pushl %eax
	movl gus_base, %edx
	addl $0x103, %edx
	movb %cl, %al
	outb %al, %dx
	incl %edx
	popl %eax
	outw %ax, %dx
	ret

# gw8(ecx=reg, eax=value)
gw8:
	pushl %eax
	movl gus_base, %edx
	addl $0x103, %edx
	movb %cl, %al
	outb %al, %dx
	addl $2, %edx
	popl %eax
	outb %al, %dx
	ret

# gr16(ecx=reg) -> eax
gr16:
	movl gus_base, %edx
	addl $0x103, %edx
	movb %cl, %al
	outb %al, %dx
	incl %edx
	xorl %eax, %eax
	inw %dx, %ax
	ret

# gr8(ecx=reg) -> eax
gr8:
	movl gus_base, %edx
	addl $0x103, %edx
	movb %cl, %al
	outb %al, %dx
	addl $2, %edx
	xorl %eax, %eax
	inb %dx, %al
	ret

# gvoice(eax=voice)
gvoice:
	movl gus_base, %edx
	addl $0x102, %edx
	outb %al, %dx
	ret

# gaddr(ecx=reg high, eax=voice address) -- an address register pair
# (high: bits 19..7 in 12..0; low = high + 1: bits 6..0 in 15..9)
gaddr:
	pushl %ebx
	pushl %esi
	movl %eax, %esi
	movl %ecx, %ebx
	shrl $7, %eax
	andl $0x1FFF, %eax
	call gw16
	leal 1(%ebx), %ecx
	movl %esi, %eax
	andl $0x7F, %eax
	shll $9, %eax
	call gw16
	popl %esi
	popl %ebx
	ret

# poke(eax=DRAM address, edx=byte) / peek(eax=address) -> eax
poke:
	pushl %edx
	call dram_at
	popl %eax
	movl gus_base, %edx
	addl $0x107, %edx
	outb %al, %dx
	ret
	.ifdef DEBUG
peek:
	call dram_at
	movl gus_base, %edx
	addl $0x107, %edx
	xorl %eax, %eax
	inb %dx, %al
	ret
	.endif
dram_at:
	pushl %eax
	movl $0x43, %ecx
	andl $0xFFFF, %eax
	call gw16
	popl %eax
	shrl $16, %eax
	movl $0x44, %ecx
	jmp gw8

# --- detection

# gus_detect() -> eax = driver table, or 0
	.globl gus_detect
gus_detect:
	pushl %ebx
	pushl %esi
	movl $1, gus_dma
	movl $s_ultrasnd, %eax		# ULTRASND=240,1,1,7,7
	call env_get
	testl %eax, %eax
	jz 5f
	movl %eax, %esi
	movl $16, %ecx
	call parse_num
	movl %eax, gus_base
	cmpb $',', (%esi)
	jne 1f
	incl %esi
	movl $10, %ecx
	call parse_num
	cmpl $7, %eax
	ja 1f
	cmpb $0, gus_dmacode(%eax)
	je 1f
	movl %eax, gus_dma
1:	call gus_probe
	jnc 7f
5:	movl $gus_ports, %ebx
6:	movzwl (%ebx), %eax
	testl %eax, %eax
	jz 8f
	movl %eax, gus_base
	call gus_probe
	jnc 7f
	addl $2, %ebx
	jmp 6b
7:	movl gus_base, %eax
	movl %eax, snd_hdr+SH_BASE
	movl gus_dma, %eax
	movl %eax, snd_hdr+SH_DMA
	movl $2, snd_hdr+SH_DRV
	movl $gus_tab, %eax
	jmp 9f
8:	xorl %eax, %eax
9:	popl %esi
	popl %ebx
	ret

# gus_probe -- a GF1 at gus_base: DRAM bytes written read back; CF if not
gus_probe:
	movl $0x4C, %ecx		# out of reset
	movl $1, %eax
	call gw8
	movl $0, %eax
	movl $0xAA, %edx
	call poke
	movl $1, %eax
	movl $0x55, %edx
	call poke
	.ifdef DEBUG
	movl $0, %eax
	call peek
	cmpb $0xAA, %al
	jne 8f
	movl $1, %eax
	call peek
	cmpb $0x55, %al
	jne 8f
	.else
	xorl %eax, %eax
	call dram_at
	movl gus_base, %edx
	addl $0x107, %edx
	inb %dx, %al
	cmpb $0xAA, %al
	jne 8f
	movl $1, %eax
	call dram_at
	movl gus_base, %edx
	addl $0x107, %edx
	inb %dx, %al
	cmpb $0x55, %al
	jne 8f
	.endif
	clc
	ret
8:	stc
	ret

# --- the driver

# gus_latch -- the board's latches: DMA (GF1 and codec/record share
# gus_dma), no IRQ; line out on
	.globl gus_latch
gus_latch:
	movl gus_base, %edx		# latches: DMA (play = record channel), no IRQ
	addl $0x0F, %edx
	xorl %eax, %eax
	outb %al, %dx
	movl gus_base, %edx
	movb $0x09, %al			# line in off, line out on, latches on
	outb %al, %dx
	addl $0x0B, %edx
	movl gus_dma, %eax
	movzbl gus_dmacode(%eax), %eax
	orb $0x40, %al
	outb %al, %dx
	movl gus_base, %edx
	movb $0x49, %al			# (IRQ latch)
	outb %al, %dx
	addl $0x0B, %edx
	xorl %eax, %eax
	outb %al, %dx
	movl gus_base, %edx
	movb $0x09, %al
	outb %al, %dx
	ret

# gus_start(eax=rate) -> eax = rate the voices play
gus_start:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %ebx
	movl $0x4C, %ecx		# reset the GF1
	xorl %eax, %eax
	call gw8
	movl $100, %eax
	call udelay
	movl $0x4C, %ecx
	movl $1, %eax
	call gw8
	movl $100, %eax
	call udelay
	call gus_latch
	movl $0x41, %ecx		# no DMA running
	xorl %eax, %eax
	call gw8
	movl $617400, %eax		# voices = 617400 / rate, 14..32
	xorl %edx, %edx
	divl %ebx
	cmpl $14, %eax
	jae 1f
	movl $14, %eax
1:	cmpl $32, %eax
	jbe 2f
	movl $32, %eax
2:	movl %eax, %esi
	movl %eax, snd_hdr+SH_EXTRA
	leal -1(%esi), %eax
	orl $0xC0, %eax
	movl $0x0E, %ecx
	call gw8
	movl gus_rates-14*4(,%esi,4), %edi	# GF1 rate
	movl %ebx, %eax			# fc = round(rate * 512 / gf1) * 2
	shll $10, %eax
	addl %edi, %eax
	xorl %edx, %edx
	divl %edi
	shrl $1, %eax
	movl %eax, %ebx			# (fc / 2)
	leal (%eax,%eax), %eax
	movl %eax, snd_hdr+SH_EXTRA+4
	movl $31, %esi			# every voice silent and stopped
3:	movl %esi, %eax
	call gvoice
	movl $0x00, %ecx
	movl $V_STOP, %eax
	call gw8
	movl $0x0D, %ecx
	movl $3, %eax
	call gw8
	movl $0x09, %ecx
	xorl %eax, %eax
	call gw16
	movl $0x01, %ecx
	leal (%ebx,%ebx), %eax
	call gw16
	movl $0x0C, %ecx
	movl $7, %eax
	call gw8
	xorl %eax, %eax			# addresses: the ring's start
	cmpl $1, %esi
	jne 4f
	movl $RBASE, %eax
4:	pushl %eax
	movl $0x02, %ecx
	call gaddr
	movl (%esp), %eax
	movl $0x04, %ecx
	call gaddr
	popl %eax
	movl $0x0A, %ecx
	call gaddr
	decl %esi
	jns 3b
	xorl %eax, %eax			# left: pan 0, right: pan 15; full volume
	call gvoice
	movl $0x0C, %ecx
	xorl %eax, %eax
	call gw8
	movl $0x09, %ecx
	movl $0xFFF0, %eax
	call gw16
	movl $1, %eax
	call gvoice
	movl $0x0C, %ecx
	movl $15, %eax
	call gw8
	movl $0x09, %ecx
	movl $0xFFF0, %eax
	call gw16
	movl $0x4C, %ecx		# run, DAC on
	movl $3, %eax
	call gw8
	xorl %eax, %eax
	movl %eax, gus_U
	movl %eax, gus_T
	movl %eax, gus_Wl
	movl %eax, gus_end
	movl %eax, gus_xch
	movl %eax, gus_mode
	movl %eax, gus_gap
	movl %ebx, %eax			# rate = fc/2 * gf1 / 512
	mull %edi
	shrdl $9, %edx, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret

# gus_pos() -> eax = left voice position, ring frames (its stop point once
# stopped); moves the uploads along and the voices' end with them
gus_pos:
	pushl %ebx
	call gus_pump
	xorl %eax, %eax
	call gvoice
	movl $0x80, %ecx
	call gr8
	movl %eax, %ebx
	andl $1, %ebx			# stopped
	jz 1f
	movl gus_end, %eax
	andl $RMASK, %eax
	jmp 3f
1:	movl $0x8A, %ecx		# current address: high, low, high again
	call gr16
	pushl %eax
	movl $0x8B, %ecx
	call gr16
	pushl %eax
	movl $0x8A, %ecx
	call gr16
	popl %ecx
	popl %edx
	cmpl %eax, %edx
	je 2f
	pushl %eax			# (it moved on: low again)
	movl $0x8B, %ecx
	call gr16
	movl %eax, %ecx
	popl %eax
2:	shll $7, %eax
	shrl $9, %ecx
	orl %ecx, %eax
	andl $RMASK, %eax
3:	pushl %eax
	subl snd_pmod, %eax		# absolute: P + the move since the last poll
	andl $RMASK, %eax
	addl snd_P, %eax
	movl %ebx, %edx
	call gus_voices
	popl %eax
	popl %ebx
	ret

# gus_write(eax=ring pos, edx=src, ecx=frames) -- into the host mirror, split
# into the left and right rings
gus_write:
	pushl %esi
	pushl %edi
	pushl %ebx
	movl %edx, %esi
	movl snd_buf, %edi
	leal (%edi,%eax,2), %edi
	shrl $1, %ecx
	jnc 1f
	lodsl				# odd count: one frame first
	movw %ax, (%edi)
	shrl $16, %eax
	movw %ax, HOSTR(%edi)
	addl $2, %edi
1:	jecxz 3f
2:	movl (%esi), %eax		# R0:L0
	movl 4(%esi), %edx		# R1:L1
	movl %edx, %ebx
	shll $16, %ebx
	movw %ax, %bx			# L1:L0
	movl %ebx, (%edi)
	shrl $16, %eax
	andl $0xFFFF0000, %edx
	orl %eax, %edx			# R1:R0
	movl %edx, HOSTR(%edi)
	addl $8, %esi
	addl $4, %edi
	decl %ecx
	jnz 2b
3:	popl %ebx
	popl %edi
	popl %esi
	ret

# gus_played(eax=ring pos, ecx=frames) -- debug cores record what the DRAM
# holds there (both rings, read back by PIO): what the voices played
gus_played:
	.ifdef DEBUG
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi			# ring pos
	movl %ecx, %edi			# frames left
1:	testl %edi, %edi
	jz 9f
	xorl %ebx, %ebx
2:	leal (%esi,%ebx), %eax
	andl $RMASK, %eax
	leal (%eax,%eax), %eax		# byte offset in a ring
	pushl %eax
	addl $0x10000 + 1, %eax		# R high, R low, L high, L low
	call peek
	shll $8, %eax
	pushl %eax
	movl 4(%esp), %eax
	addl $0x10000, %eax
	call peek
	orl %eax, (%esp)
	movl 4(%esp), %eax
	incl %eax
	call peek
	shll $8, %eax
	pushl %eax
	movl 8(%esp), %eax
	call peek
	popl %ecx
	orl %ecx, %eax			# L
	popl %ecx			# R
	shll $16, %ecx
	orl %ecx, %eax
	addl $4, %esp
	movl %eax, gus_tmp(,%ebx,4)
	incl %ebx
	cmpl $256, %ebx
	je 3f
	cmpl %edi, %ebx
	jb 2b
3:	movl $gus_tmp, %edx
	movl %ebx, %ecx
	call snd_cap
	addl %ebx, %esi
	subl %ebx, %edi
	jmp 1b
9:	popl %edi
	popl %esi
	popl %ebx
	.endif
	ret

# gus_commit -- a buffer was written up to W: upload it (and, when [P, W)
# wraps the ring, zeroes past it: two recent poll gaps, at most what is not
# live), then move the voices' end
gus_commit:
	pushl %ebx
	pushl %esi
	cmpl $0, gus_xch		# a transfer in flight may hold old bytes
	je 1f
2:	call gus_pump
	cmpl $0, gus_xch
	jne 2b
1:	movl gus_Wl, %eax		# (re)upload from the old W at the latest
	cmpl %eax, gus_U
	jbe 3f
	movl %eax, gus_U
3:	movl snd_W, %ebx
	movl %ebx, gus_Wl
	movl %ebx, gus_T
	movl gus_gap, %eax		# gap: decaying max of snd_gap
	shrl $3, %eax
	subl %eax, gus_gap
	movl snd_gap, %eax
	cmpl gus_gap, %eax
	jbe 4f
	movl %eax, gus_gap
4:	movl snd_P, %ecx		# does [P, W) wrap?
	movl %ecx, %eax
	andl $~RMASK, %eax
	leal -1(%ebx), %edx
	andl $~RMASK, %edx
	cmpl %eax, %edx
	je 6f
	movl gus_gap, %eax		# tail = min(2 gaps, RING - 64 - (W - P))
	addl %eax, %eax
	movl $RING - 64, %edx
	subl %ebx, %edx
	addl %ecx, %edx
	jle 6f
	cmpl %edx, %eax
	jbe 5f
	movl %edx, %eax
5:	testl %eax, %eax
	jz 6f
	addl %eax, gus_T
	movl %eax, %esi
	movl snd_buf, %edx
7:	movl %ebx, %eax			# zero [W, W + tail) in the mirror
	andl $RMASK, %eax
	movw $0, (%edx,%eax,2)
	movw $0, HOSTR(%edx,%eax,2)
	incl %ebx
	decl %esi
	jnz 7b
6:	call gus_pos
	popl %esi
	popl %ebx
	ret

# gus_pump -- move the uploads along: [U, T) to DRAM, left then right ring,
# one transfer at a time, split at the ring's end, each from a 16-frame
# (32-byte) boundary; U moves once both halves of a range are there.  Goes on
# while transfers finish at once (emulators), else returns.
gus_pump:
	pushl %ebx
1:	cmpl $0, gus_xch
	je 5f
	movl gus_dma, %eax		# in flight: done?
	call dma_tc
	testl %eax, %eax
	jz 9f
	cmpl $1, gus_xch
	jne 2f
	movl $2, gus_xch		# left done: right
	movl $1, %ebx
	call gus_xfer
	jmp 1b
2:	movl $0, gus_xch		# both done
	movl gus_U, %eax
	andl $~RMASK, %eax
	addl gus_xb, %eax
	movl %eax, gus_U
5:	movl gus_T, %eax		# the next range
	cmpl gus_U, %eax
	je 9f
	movl gus_U, %eax
	andl $RMASK, %eax
	movl gus_T, %ecx		# up to T, or the ring's end
	subl gus_U, %ecx
	addl %eax, %ecx
	cmpl $RING, %ecx
	jbe 6f
	movl $RING, %ecx
6:	movl %ecx, gus_xb
	andl $~15, %eax
	movl %eax, gus_xa
	movl $1, gus_xch
	xorl %ebx, %ebx
	call gus_xfer
	jmp 1b
9:	popl %ebx
	ret

# gus_xfer(ebx=0 left / 1 right) -- DMA ring frames [gus_xa, gus_xb)
gus_xfer:
	pushl %esi
	movl $0x41, %ecx		# (the last one off)
	xorl %eax, %eax
	call gw8
	movl gus_xa, %esi
	addl %esi, %esi			# byte offset in the ring
	movl %ebx, %edx
	shll $15, %edx			# host: + 8000h for the right ring
	addl %esi, %edx
	addl snd_buf, %edx
	movl gus_xb, %ecx
	subl gus_xa, %ecx
	addl %ecx, %ecx
	movl gus_dma, %eax
	pushl %ebx
	movl $0x48, %ebx		# single, memory -> card
	call dma_start
	popl %ebx
	movl %ebx, %eax			# DRAM: + 10000h for the right ring
	shll $16, %eax
	addl %esi, %eax
	cmpl $4, gus_dma
	jb 1f
	shrl $1, %eax			# 16-bit channel: word address (bank 0)
1:	shrl $4, %eax
	movl $0x42, %ecx
	call gw16
	movl $0x01, %eax		# go: to DRAM, fastest rate
	cmpl $4, gus_dma
	jb 2f
	orl $0x04, %eax
2:	movl $0x41, %ecx
	call gw8
	cmpl $0, gus_xa			# sample 0 also goes past the end (guard)
	jne 3f
	movl %ebx, %ecx
	shll $15, %ecx
	addl snd_buf, %ecx
	movzwl (%ecx), %esi
	movl %ebx, %eax
	shll $16, %eax
	addl $2 * RING, %eax
	pushl %eax
	movl %esi, %edx
	call poke
	popl %eax
	incl %eax
	movl %esi, %edx
	shrl $8, %edx
	call poke
3:	popl %esi
	ret

# gus_voices(eax=play position, absolute; edx=1 if the voices stopped) --
# end = the uploaded data's end, no loop, while [P, U) stays in one pass of
# the ring, else end = the ring's end, loop.  Stopped voices (ran dry)
# restart where they stopped.
gus_voices:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %edi			# P
	movl %edx, %ebx			# stopped
	movl gus_U, %esi		# U, never the zero tail
	cmpl snd_W, %esi
	jbe 1f
	movl snd_W, %esi
1:	movl %esi, %eax
	subl %edi, %eax
	jle 9f				# nothing to play (or played past U)
	movl %eax, %ecx			# U - P: frames of data ahead
	movl %edi, %eax
	andl $~RMASK, %eax
	leal -1(%esi), %edx
	andl $~RMASK, %edx
	cmpl %eax, %edx
	je 10f
	movl gus_gap, %eax		# wraps: loop only if a poll comes first
	addl %eax, %eax			# (U - P > 2 poll gaps), else stop at the
	movl $V_LOOP, %esi		# ring's end and go on from 0 next poll
	cmpl %eax, %ecx
	movl $RING, %ecx
	ja 2f
	movl $V_PLAY, %esi
	jmp 2f
10:	movl gus_U, %ecx		# (U again)
	cmpl snd_W, %ecx
	jbe 3f
	movl snd_W, %ecx
3:	decl %ecx
	andl $RMASK, %ecx
	incl %ecx			# end: 1..RING
	movl $V_PLAY, %esi
2:	testl %ebx, %ebx
	jnz 5f
	cmpl gus_end, %ecx		# running: anything to change?
	jne 4f
	cmpl gus_mode, %esi
	je 9f
4:	pushl gus_end			# end first, then the mode
	movl %ecx, gus_end
	call gus_set_end
	xorl %eax, %eax			# stopped meanwhile?
	call gvoice
	movl $0x80, %ecx
	call gr8
	popl %ecx
	testb $1, %al
	jz 6f
	movl %ecx, %eax			# restart at the old end
	andl $RMASK, %eax
	jmp 7f
6:	cmpl gus_mode, %esi
	je 9f
	jmp 8f
5:	pushl %ecx			# ran dry: restart where they stopped
	movl gus_end, %eax
	andl $RMASK, %eax
	popl %ecx
	movl %ecx, gus_end
	pushl %eax
	call gus_set_end
	popl %eax
7:	incl snd_hdr+SH_UNDER
	call gus_set_cur
8:	movl %esi, gus_mode
	xorl %eax, %eax
	call gvoice
	movl $0x00, %ecx
	movl %esi, %eax
	call gw8
	movl $1, %eax
	call gvoice
	movl $0x00, %ecx
	movl %esi, %eax
	call gw8
9:	popl %edi
	popl %esi
	popl %ebx
	ret

# gus_set_end -- both voices' end address = gus_end
gus_set_end:
	pushl %esi
	xorl %esi, %esi
1:	movl %esi, %eax
	call gvoice
	movl gus_end, %eax
	testl %esi, %esi
	jz 2f
	addl $RBASE, %eax
2:	movl $0x04, %ecx
	call gaddr
	incl %esi
	cmpl $2, %esi
	jb 1b
	popl %esi
	ret

# gus_set_cur(eax=ring pos) -- both voices' current address
gus_set_cur:
	pushl %esi
	pushl %edi
	movl %eax, %edi
	xorl %esi, %esi
1:	movl %esi, %eax
	call gvoice
	movl %edi, %eax
	testl %esi, %esi
	jz 2f
	addl $RBASE, %eax
2:	movl $0x0A, %ecx
	call gaddr
	incl %esi
	cmpl $2, %esi
	jb 1b
	popl %edi
	popl %esi
	ret

# gus_stop -- voices off, no DMA, GF1 in reset
gus_stop:
	pushl %esi
	movl $1, %esi
1:	movl %esi, %eax
	call gvoice
	movl $0x00, %ecx
	movl $V_STOP, %eax
	call gw8
	decl %esi
	jns 1b
	movl $0x41, %ecx
	xorl %eax, %eax
	call gw8
	movl gus_dma, %eax
	call dma_stop
	movl $0x4C, %ecx
	xorl %eax, %eax
	call gw8
	movl $0, gus_xch
	popl %esi
	ret
