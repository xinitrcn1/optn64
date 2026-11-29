# core/dos/snd.s -- DOS sound: the AI stream written by the core itself into
# the sound card's DMA ring (Sound Blaster 16, Gravis UltraSound).
#
# audio_out (core/common/ai.s) hands every AI buffer, as host-order s16 L,R
# frames, to snd_play.  The ring holds RING frames; P counts the frames the
# card has played (from its DMA / voice position, polled: interrupts are off),
# W the frames written.  W - P is the lead: how far the newest sample is ahead
# of the speaker.  Pacing: before a buffer of n frames is written, snd_play
# waits until W + n - P <= LEAD_CAP (2n, at least MINLEAD): one buffer playing,
# one queued, like the AI's own two-entry FIFO.  A machine that emulates slower
# than real time never waits; the card then runs dry between buffers and plays
# silence: what it has played is zeroed behind it (or, GUS, the voices stop at
# the end of the data), so a ring that runs dry never replays stale audio.
#
# Drivers fill a table (D_*).  Card choice: O64SND=off|gusmax|gus|sb16 in
# the DOS environment, else the first card found (GUS MAX codec, GUS GF1,
# SB16; ULTRASND and BLASTER give their settings, else the usual ports are
# probed).
# O64RATE=hz (tests) makes the card play at that rate instead of the AI's;
# O64LEAD=frames sets the lead cap to n + that (default n: one buffer queued).
#
# The run's numbers go to DUMP.BIN (O64_DUMP): a 128-byte header (snd_hdr,
# SH_*), then (debug cores) the frames the card actually played, for
# comparison with the shim's audio stream.

	.include "defs.inc"
	.include "dos.inc"

	.set RING, 16384		# frames (s16 stereo): the 64 KiB DMA buffer
	.set RMASK, RING - 1
	.set RSHIFT, 14
	.set GUARD, 32			# frames ahead of the play position on a resync
	.set MINLEAD, 256		# lead cap floor, frames

	.set D_NAME, 0			# driver table
	.set D_START, 4			# (eax=rate) -> eax = rate the card plays
	.set D_POS, 8			# () -> eax = play position, frames mod RING
	.set D_WRITE, 12		# (eax=ring pos, edx=src, ecx=frames), no wrap
	.set D_PLAYED, 16		# (eax=ring pos, ecx=frames) played, no wrap
	.set D_COMMIT, 20		# () after the writes of a buffer
	.set D_STOP, 24			# ()
	.set D_FLAGS, 28
	.set DF_STOPS, 1		# play position stops at the end of the data

	.set SH_MAGIC, 0		# DUMP.BIN header (u32 each)
	.set SH_DRV, 4			# 1 sb16, 2 gus, 3 gusmax (codec)
	.set SH_BASE, 8			# I/O base
	.set SH_DMA, 12			# DMA channel
	.set SH_AIRATE, 16		# AI rate, Hz
	.set SH_RATE, 20		# card rate, Hz
	.set SH_NBUF, 24		# buffers
	.set SH_NWAIT, 28		# buffers that waited for room
	.set SH_WAITLO, 32		# TSC ticks spent waiting
	.set SH_WAITHI, 36
	.set SH_UNDER, 40		# underruns (the card ran dry)
	.set SH_LMIN, 44		# lead before a write, frames: min, max, sum
	.set SH_LMAX, 48
	.set SH_LSUMLO, 52
	.set SH_LSUMHI, 56
	.set SH_P, 60
	.set SH_W, 64
	.set SH_CAP, 68			# captured bytes after the header
	.set SH_TSCHZ, 72
	.set SH_POLLS, 76
	.set SH_CAPLOST, 80		# frames not captured (buffer full)
	.set SH_CAPMAX, 84		# capture buffer size, bytes
	.set SH_LAPS, 88		# polls that found the card a whole ring further
	.set SH_EXTRA, 92		# driver-specific (GUS: voices, FC)
	.set SH_T0, 108			# rdtsc at the (last) start of the ring, u64
	.set SH_T1, 116			# rdtsc at the end (O64_ATEXIT), u64
	.set SH_SIZE, 128

	.ifdef DEBUG
	.set CAPMAX, 8 << 20		# played-audio capture (debug cores)
	.else
	.set CAPMAX, 0
	.endif

	.bss
	.balign 16
	.globl snd_hdr
snd_dump:
snd_hdr:	.space SH_SIZE
	.if CAPMAX
snd_capbuf:	.space CAPMAX
	.else
snd_capbuf:
	.endif
snd_dumplen:	.space 4
	.globl snd_drv, snd_buf, snd_P, snd_W, snd_pmod
snd_drv:	.space 4		# driver table, 0 = no sound
snd_buf:	.space 4		# the 64 KiB DMA buffer (physical = virtual)
snd_env:	.space 4		# DOS environment block
snd_rate:	.space 4		# AI rate the ring was started for
snd_P:		.space 4		# frames played
snd_W:		.space 4		# frames written
snd_pmod:	.space 4		# last position read (mod RING)
snd_tsc:	.space 8		# rdtsc of that read
snd_k:		.space 4		# card frames per TSC tick, 0.32 fixed point
	.globl snd_gap
snd_gap:	.space 4		# card frames between the last two polls (TSC)
	.globl snd_tschz
snd_tschz:	.space 4
snd_run:	.space 4		# the card is playing
snd_force:	.space 4		# O64RATE: card rate forced (tests pacing)
snd_lead:	.space 4		# O64LEAD + 1: queued frames allowed (0: n)
snd_dry:	.space 4		# the card ran dry since the last write
snd_tnext:	.space 4		# rdtsc (low) of the next snd_tick poll
snd_tivl:	.space 4		# TSC ticks between them

	.section .rodata
s_o64snd:	.asciz "O64SND="
s_off:		.asciz "off"
s_gus:		.asciz "gus"
s_gusmax:	.asciz "gusmax"
s_sb16:		.asciz "sb16"
s_o64rate:	.asciz "O64RATE="
s_o64lead:	.asciz "O64LEAD="

	.text

# snd_init -- pick and detect a card (from dos_init)
	.globl snd_init
snd_init:
	pushl %ebx
	pushl %esi
	movl $0x31444E53, snd_hdr+SH_MAGIC	# "SND1"
	movl $CAPMAX, snd_hdr+SH_CAPMAX
	movl $-1, snd_hdr+SH_LMIN
	movl $SH_SIZE, snd_dumplen
	movl $O64_DUMP, %eax
	movl $snd_dump, %edx
	movl $snd_dumplen, %ecx
	call o64_call
	movl dos_clock_hz, %eax		# (TSC, or the PIT on a 486)
	movl %eax, snd_tschz
	movl %eax, snd_hdr+SH_TSCHZ
	xorl %edx, %edx
	movl $TICK_DIV, %ecx
	divl %ecx
	movl %eax, snd_tivl
	movl $O64_ENV, %eax
	call o64_call
	movl %eax, snd_env
	movl $O64_DMABUF, %eax
	call o64_call
	movl %eax, snd_buf
	testl %eax, %eax
	jz 9f
	movl $s_o64rate, %eax		# O64RATE=hz: the card plays at that rate
	call env_get
	testl %eax, %eax
	jz 1f
	movl %eax, %esi
	movl $10, %ecx
	call parse_num
	movl %eax, snd_force
1:	movl $s_o64lead, %eax		# O64LEAD=frames: lead cap n + that
	call env_get
	testl %eax, %eax
	jz 1f
	movl %eax, %esi
	movl $10, %ecx
	call parse_num
	incl %eax
	movl %eax, snd_lead
1:	movl $s_o64snd, %eax		# O64SND=...
	call env_get
	movl %eax, %esi
	testl %esi, %esi
	jz 5f
	movl $s_off, %edx
	call str_is
	jnc 9f
	movl $s_gusmax, %edx
	call str_is
	jnc 2f
	movl $s_gus, %edx
	call str_is
	jnc 3f
	movl $s_sb16, %edx
	call str_is
	jnc 4f
5:	call gm_detect			# default: the first card found
	testl %eax, %eax
	jnz 8f
	call gus_detect
	testl %eax, %eax
	jnz 8f
4:	call sb_detect
	jmp 7f
2:	call gm_detect
	jmp 7f
3:	call gus_detect
7:	testl %eax, %eax
	jz 9f
8:	movl %eax, snd_drv
	DMSG "snd: "
	movl snd_drv, %eax
	movl D_NAME(%eax), %eax
	call dbg_puts_dos
	DMSG " base "
	DHEX snd_hdr+SH_BASE
	DMSG " dma "
	DHEX snd_hdr+SH_DMA
	DNL
	movl $O64_ATEXIT, %eax
	movl $snd_exit, %edx
	call o64_call
9:	popl %esi
	popl %ebx
	ret

# dbg_puts_dos(eax=string) -- dbg_puts in debug cores, nothing otherwise
dbg_puts_dos:
	.ifdef DEBUG
	jmp dbg_puts
	.else
	ret
	.endif

# snd_exit -- O64_ATEXIT: stop the card, final numbers
snd_exit:
	movl snd_drv, %eax
	testl %eax, %eax
	jz 1f
	cmpl $0, snd_run
	je 1f
	call snd_poll			# (the position at the end)
	movl $0, snd_run
	movl snd_drv, %eax
	call *D_STOP(%eax)
1:	call dos_clock
	movl %eax, snd_hdr+SH_T1
	movl %edx, snd_hdr+SH_T1+4
	movl snd_P, %eax
	movl %eax, snd_hdr+SH_P
	movl snd_W, %eax
	movl %eax, snd_hdr+SH_W
	ret

# snd_play(eax=frames, edx=bytes, ecx=AI rate) -- one AI buffer, host-order
# s16 L,R, to the card (from audio_out)
	.globl snd_play
snd_play:
	cmpl $0, snd_drv
	jne 1f
	ret
1:	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %eax, %esi
	movl %edx, %ebx
	shrl $2, %ebx			# n frames
	jz 9f
	cmpl $RING / 2, %ebx
	jbe 2f
	movl $RING / 2, %ebx
2:	cmpl snd_rate, %ecx
	je 3f
	movl %ecx, %eax
	call snd_restart
3:	incl snd_hdr+SH_NBUF
	call snd_poll
	leal (%ebx,%ebx), %ebp		# lead cap: 2n, at least MINLEAD
	cmpl $MINLEAD, %ebp
	jae 4f
	movl $MINLEAD, %ebp
4:	movl snd_lead, %eax		# or n + O64LEAD
	testl %eax, %eax
	jz 12f
	leal -1(%ebx,%eax), %ebp
12:	cmpl $RING - 64, %ebp
	jbe 13f
	movl $RING - 64, %ebp
13:	movl snd_W, %eax		# room?
	addl %ebx, %eax
	subl snd_P, %eax
	cmpl %ebp, %eax
	jbe 6f
	incl snd_hdr+SH_NWAIT
	call dos_clock
	pushl %edx
	pushl %eax
5:	call snd_poll
	movl snd_W, %eax
	addl %ebx, %eax
	subl snd_P, %eax
	cmpl %ebp, %eax
	ja 5b
	call dos_clock
	subl (%esp), %eax
	sbbl 4(%esp), %edx
	addl $8, %esp
	addl %eax, snd_hdr+SH_WAITLO
	adcl %edx, snd_hdr+SH_WAITHI
6:	movl snd_W, %eax		# lead before this buffer
	subl snd_P, %eax
	cmpl snd_hdr+SH_LMIN, %eax
	jae 7f
	movl %eax, snd_hdr+SH_LMIN
7:	cmpl snd_hdr+SH_LMAX, %eax
	jbe 8f
	movl %eax, snd_hdr+SH_LMAX
8:	addl %eax, snd_hdr+SH_LSUMLO
	adcl $0, snd_hdr+SH_LSUMHI
	movl snd_W, %eax		# [W, W + n), split at the ring's end
	andl $RMASK, %eax
	movl $RING, %ecx
	subl %eax, %ecx
	cmpl %ebx, %ecx
	jbe 10f
	movl %ebx, %ecx
10:	movl %ecx, %edi
	movl %esi, %edx
	movl snd_drv, %ebp
	call *D_WRITE(%ebp)
	leal (%esi,%edi,4), %edx
	movl %ebx, %ecx
	subl %edi, %ecx
	jz 11f
	xorl %eax, %eax
	call *D_WRITE(%ebp)
11:	addl %ebx, snd_W
	movl $0, snd_dry
	call *D_COMMIT(%ebp)
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# snd_restart(eax=AI rate) -- (re)start the card's ring for a rate
snd_restart:
	pushl %ebx
	pushl %edi
	movl %eax, %ebx
	movl %eax, snd_rate
	movl %eax, snd_hdr+SH_AIRATE
	movl snd_drv, %eax
	cmpl $0, snd_run
	je 1f
	call *D_STOP(%eax)
1:	movl snd_buf, %edi		# silence
	movl $65536 / 4, %ecx
	xorl %eax, %eax
	rep stosl
	movl $0, snd_P
	movl $GUARD, snd_W
	movl %ebx, %eax
	cmpl $0, snd_force
	je 3f
	movl snd_force, %eax
3:	movl snd_drv, %ecx
	call *D_START(%ecx)
	movl %eax, snd_hdr+SH_RATE
	movl %eax, %edx			# k = rate * 2^32 / TSC Hz
	xorl %eax, %eax
	divl snd_tschz
	movl %eax, snd_k
	movl $1, snd_run
	movl snd_drv, %eax
	call *D_POS(%eax)
	movl %eax, snd_pmod
	movl snd_drv, %eax		# a voice that stops: no guard to skip
	testl $DF_STOPS, D_FLAGS(%eax)
	jz 2f
	movl snd_pmod, %eax
	movl %eax, snd_P
	movl %eax, snd_W
2:	call dos_clock
	movl %eax, snd_tsc
	movl %edx, snd_tsc+4
	movl %eax, snd_hdr+SH_T0
	movl %edx, snd_hdr+SH_T0+4
	addl snd_tivl, %eax
	movl %eax, snd_tnext
	DMSG "snd: rate "
	DHEX snd_rate
	DMSG " card "
	DHEX snd_hdr+SH_RATE
	DNL
	popl %edi
	popl %ebx
	ret

# snd_tick -- from the core's busy loops (display lists, slice ends): poll
# every TICK_DIV-th of a second by the TSC, so a ring never laps between two
# polls however long a frame takes (the zeroing behind the card and the GUS
# voices' end need a poll before the card gets around again)
	.set TICK_DIV, 50
	.globl snd_tick
snd_tick:
	cmpl $0, snd_run
	je 9f
	call dos_clock
	subl snd_tnext, %eax
	js 9f
	call snd_poll			# (which sets the next one)
9:	ret

# snd_poll -- read the play position: advance P over what was played (the
# driver zeroes / records it), resync W after an underrun
	.globl snd_poll
snd_poll:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	incl snd_hdr+SH_POLLS
	movl snd_drv, %ebp
	call *D_POS(%ebp)
	movl %eax, %ebx
	subl snd_pmod, %ebx
	andl $RMASK, %ebx		# delta (mod RING)
	movl %eax, snd_pmod
	call dos_clock
	movl %eax, %ecx
	movl %edx, %esi
	subl snd_tsc, %eax
	sbbl snd_tsc+4, %edx
	movl %ecx, snd_tsc
	movl %esi, snd_tsc+4
	addl snd_tivl, %ecx		# the next snd_tick poll
	movl %ecx, snd_tnext
	testl %edx, %edx		# frames by the TSC since the last poll
	jnz 1f
	mull snd_k
	jmp 2f
1:	movl $0x7FFFFFFF, %edx
2:	movl %edx, snd_gap
	testl $DF_STOPS, D_FLAGS(%ebp)	# (a stopped voice does not move)
	jnz 4f
	cmpl $RING / 2, %edx		# whole rings missed?
	jb 4f
	subl %ebx, %edx			# wraps = (est - delta + RING/2) / RING
	addl $RING / 2, %edx
	shrl $RSHIFT, %edx
	shll $RSHIFT, %edx
	addl %edx, %ebx
4:	testl %ebx, %ebx
	jz 8f
	movl snd_P, %esi		# [P, P + delta) played
	addl %ebx, snd_P
	xorl %edi, %edi
	cmpl $RING, %ebx		# more than a ring: recorded as silence
	jb 5f
	leal -RING(%ebx), %edi
	movl $RING, %ebx
	incl snd_hdr+SH_LAPS
	DMSG "snd: lapped, frames "
	DHEX %edi
	DNL
5:	movl %esi, %eax
	andl $RMASK, %eax
	movl $RING, %ecx
	subl %eax, %ecx
	cmpl %ebx, %ecx
	jbe 6f
	movl %ebx, %ecx
6:	subl %ecx, %ebx
	call *D_PLAYED(%ebp)
	testl %ebx, %ebx
	jz 7f
	xorl %eax, %eax
	movl %ebx, %ecx
	call *D_PLAYED(%ebp)
7:	movl %edi, %ecx
	jecxz 10f
	call snd_capz
10:	movl snd_W, %eax		# ran dry: write ahead of the card again
	subl snd_P, %eax
	testl %eax, %eax
	js 9f
	testl $DF_STOPS, D_FLAGS(%ebp)	# (a voice that stops at W needs no guard)
	jnz 8f
	cmpl $GUARD, %eax
	jge 8f
	jmp 11f
9:	cmpl $0, snd_dry		# (counted once per dry spell)
	jne 11f
	movl $1, snd_dry
	incl snd_hdr+SH_UNDER
11:	movl snd_P, %eax
	addl $GUARD, %eax
	movl %eax, snd_W
8:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# ring_write(eax=ring pos, edx=src, ecx=frames) / ring_played(eax=ring
# pos, ecx=frames): drivers whose card plays the host ring itself (SB16,
# CS4231): copy in; record (debug) and zero behind the card
	.globl ring_write, ring_played
ring_write:
	pushl %esi
	pushl %edi
	movl snd_buf, %edi
	leal (%edi,%eax,4), %edi
	movl %edx, %esi
	rep movsl
	popl %edi
	popl %esi
	ret
ring_played:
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

# snd_cap(edx=frames, ecx=count) / snd_capz(ecx=count) -- record played
# frames / silence (debug cores; the header counts what does not fit)
	.globl snd_cap, snd_capz
snd_cap:
	.ifdef DEBUG
	pushl %esi
	pushl %edi
	movl %edx, %esi
	call cap_room
	movl %eax, %edi
	rep movsl
	popl %edi
	popl %esi
	.endif
	ret
snd_capz:
	.ifdef DEBUG
	pushl %edi
	call cap_room
	movl %eax, %edi
	xorl %eax, %eax
	rep stosl
	popl %edi
	.endif
	ret

	.ifdef DEBUG
# cap_room(ecx=frames) -> eax = destination, ecx = frames that fit
cap_room:
	movl $CAPMAX, %eax
	subl snd_hdr+SH_CAP, %eax
	shrl $2, %eax
	cmpl %eax, %ecx
	jbe 1f
	subl %eax, %ecx
	addl %ecx, snd_hdr+SH_CAPLOST
	movl %eax, %ecx
1:	movl snd_hdr+SH_CAP, %eax
	leal (,%ecx,4), %edx
	addl %edx, snd_hdr+SH_CAP
	addl %edx, snd_dumplen
	addl $snd_capbuf, %eax
	ret
	.endif

# udelay(eax=microseconds) -- spin on the TSC
	.globl udelay
udelay:
	pushl %ebx
	pushl %esi
	movl %eax, %ecx
	movl snd_tschz, %eax		# ticks = us * Hz / 10^6
	mull %ecx
	movl $1000000, %ecx
	divl %ecx
	movl %eax, %ebx
	call dos_clock
	movl %eax, %esi
1:	call dos_clock
	subl %esi, %eax
	cmpl %ebx, %eax
	jb 1b
	popl %esi
	popl %ebx
	ret

# env_get(eax="NAME=") -> eax = its value in the DOS environment, or 0
	.globl env_get
env_get:
	pushl %esi
	pushl %edi
	movl snd_env, %esi
	testl %esi, %esi
	jz 8f
1:	cmpb $0, (%esi)			# the empty string ends the block
	je 8f
	movl %eax, %edi
	movl %esi, %edx
2:	movb (%edi), %cl
	testb %cl, %cl
	jz 7f				# matched the whole name
	cmpb %cl, (%edx)
	jne 3f
	incl %edi
	incl %edx
	jmp 2b
3:	cmpb $0, (%esi)			# next string
	je 4f
	incl %esi
	jmp 3b
4:	incl %esi
	jmp 1b
7:	movl %edx, %eax
	jmp 9f
8:	xorl %eax, %eax
9:	popl %edi
	popl %esi
	ret

# str_is(esi=value, edx=word) -> CF clear if value starts with word followed
# by the end, ',' or ' ' (case-insensitive)
str_is:
	pushl %esi
1:	movb (%edx), %cl
	testb %cl, %cl
	jz 2f
	movb (%esi), %al
	orb $0x20, %al
	cmpb %cl, %al
	jne 8f
	incl %esi
	incl %edx
	jmp 1b
2:	movb (%esi), %al
	testb %al, %al
	jz 9f
	cmpb $',', %al
	je 9f
	cmpb $' ', %al
	je 9f
8:	stc
	popl %esi
	ret
9:	clc
	popl %esi
	ret

# parse_num(esi=text, ecx=base 10/16) -> eax value, esi past the digits
	.globl parse_num
parse_num:
	xorl %eax, %eax
1:	movzbl (%esi), %edx
	cmpb $'0', %dl
	jb 9f
	cmpb $'9', %dl
	ja 3f
	subl $'0', %edx
	jmp 2f
3:	orb $0x20, %dl
	cmpb $'a', %dl
	jb 9f
	cmpb $'f', %dl
	ja 9f
	subl $'a' - 10, %edx
2:	cmpl %ecx, %edx
	jae 9f
	imull %ecx, %eax
	addl %edx, %eax
	incl %esi
	jmp 1b
9:	ret
