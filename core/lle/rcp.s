# optn64 LLE core (seeded from the common RCP code; reworked for accuracy): RCP interfaces -- MI, VI, AI, PI, SI/PIF, SP, DP, RI.
#
# io_r32(eax=phys) -> eax and io_w32(eax=phys, edx=value) cover every
# physical address that is not plain memory (see mem.s phys_ptr).

	.include "defs.inc"

	.set RDRAM_SIZE,	0x00800000

	.set MI_SP, 0x01
	.set MI_SI, 0x02
	.set MI_AI, 0x04
	.set MI_VI, 0x08
	.set MI_PI, 0x10
	.set MI_DP, 0x20

	# 93.75 MHz CPU clock / 50 or 60 fields.  The clock counts instructions.
	.set CPU_HZ,		93750000
	.set VI_CLOCK_PAL,	49656530
	# Cartridge DMA time: with the usual domain 1 timings (LAT 0x40, PWD
	# 0x12, RLS 3, PGS 7) the PI moves about 5 MB/s, ~18 CPU cycles a byte
	# (PI_CYC_* are in ticks of CPI cycles).
	# Games rely on it: OoT's pause reloads gameplay_keep over memory the
	# previous frame's display list still reads, which is safe only because
	# the RSP runs that list long before the 350 KB transfer lands.
	.set PI_CYC_BYTE,	18 / CPI
	.set PI_CYC_SETUP,	2000 / CPI

	.set EV_VI, 0
	.set EV_AI, 2
	.set EV_SP, 3
	.set EV_PI, 4

	.bss
	.balign 4
	.globl mi_regs, vi_regs, ai_regs, pi_regs, si_regs, sp_regs, dp_regs
mi_regs:	.space 4*4
vi_regs:	.space 16*4
ai_regs:	.space 8*4
pi_regs:	.space 16*4
si_regs:	.space 8*4
sp_regs:	.space 8*4
sp_pc:		.space 4
dp_regs:	.space 8*4
ri_regs:	.space 8*4
rdram_regs:	.space 16*4
field_start:	.space 4
field_cyc:	.space 4		# clock ticks per VI field
pi_busy:	.space 4		# a cartridge DMA is in flight
pd_len:		.space 4		# DMA block walk
pd_dram:	.space 4
pd_cart:	.space 4
pd_first:	.space 4
pd_stale:	.space 4
pd_lm:		.space 4
pd_lw:		.space 4
pi_len:		.space 4		# its length in bytes
field_no:	.space 4
ai_busy:	.space 4		# buffers in the AI FIFO (0..2)
ai_next_len:	.space 4
ai_next_addr:	.space 4

	.text

# ------------------------------------------------------------------ dispatch

	.globl io_r32
io_r32:
	movl %eax, %edx
	shrl $20, %edx
	subl $0x03F, %edx
	cmpl $9, %edx
	ja io_r_cart
	jmp *io_rtab(,%edx,4)

	.globl io_w32
io_w32:
	movl %eax, %ecx
	shrl $20, %ecx
	subl $0x03F, %ecx
	cmpl $9, %ecx
	ja io_w_cart
	jmp *io_wtab(,%ecx,4)

	.section .rodata
	.balign 4
io_rtab: .long rdreg_r, sp_r, dp_r, io_r_none, mi_r, vi_r, ai_r, pi_r, ri_r, si_r
io_wtab: .long rdreg_w, sp_w, dp_w, io_w_none, mi_w, vi_w, ai_w, pi_w, ri_w, si_w
	.text

io_r_none:
	xorl %eax, %eax
	ret
io_w_none:
	ret

# cartridge domains other than ROM: FlashRAM lives at 0x08000000
io_r_cart:
	cmpl $0x08000000, %eax
	jb io_r_none
	cmpl $0x08020000, %eax
	jb flash_r32
	jmp io_r_none
io_w_cart:
	cmpl $0x08000000, %eax
	jb io_w_none
	cmpl $0x08020000, %eax
	jb flash_w32
	ret

# reg_index(eax=phys) -> eax = word index within the block (bits 7:2)
	.macro REGIX
	andl $0xFC, %eax
	shrl $2, %eax
	.endm

# RDRAM registers as IPL3 leaves them (read back on hardware, with or
# without the expansion pack; n64-systemtest tests/rdram_regs), repeating
# every 0x40 bytes
rdreg_r:
	andl $0x3C, %eax
	movl rdreg_vals(%eax), %eax
	ret
	.section .rodata
	.balign 4
rdreg_vals:
	.long 0xB4190010, 0, 0x2B3B1A0B, 0, 0, 0, 0x101C0A04, 0
	.long 0, 0, 0, 0, 0, 0, 0, 0
	.text
rdreg_w:
	andl $0x3C, %eax
	movl %edx, rdram_regs(%eax)
	ret
ri_r:
	andl $0x1C, %eax
	movl ri_regs(%eax), %eax
	ret
ri_w:
	andl $0x1C, %eax
	movl %edx, ri_regs(%eax)
	ret

# ------------------------------------------------------------------ MI

# mi_raise(eax=bits) / mi_clear(eax=bits)
	.globl mi_raise, mi_clear
mi_raise:
	orl %eax, mi_regs+8
	jmp mi_update
mi_clear:
	notl %eax
	andl %eax, mi_regs+8
mi_update:
	movl mi_regs+8, %eax
	andl mi_regs+12, %eax
	jz 1f
	orl $0x400, cop0+13*4		# Cause.IP2
	movl $1, irq_check
	jmp slice_cut			# chained code yields at its next edge
1:	andl $~0x400, cop0+13*4
	ret

mi_r:
	REGIX
	cmpl $4, %eax
	jae io_r_none
	movl mi_regs(,%eax,4), %eax
	ret

mi_w:
	REGIX
	cmpl $0, %eax
	je 1f
	cmpl $3, %eax
	je 2f
	ret
1:	movl %edx, %eax			# MI_MODE
	andl $0x7F, %eax
	movl mi_regs, %ecx
	andl $~0x7F, %ecx
	orl %eax, %ecx
	testl $0x80, %edx		# clear/set init, ebus, rdram-reg modes
	jz 3f
	andl $~0x080, %ecx
3:	testl $0x100, %edx
	jz 4f
	orl $0x080, %ecx
4:	testl $0x200, %edx
	jz 5f
	andl $~0x100, %ecx
5:	testl $0x400, %edx
	jz 6f
	orl $0x100, %ecx
6:	testl $0x1000, %edx
	jz 7f
	andl $~0x200, %ecx
7:	testl $0x2000, %edx
	jz 8f
	orl $0x200, %ecx
8:	movl %ecx, mi_regs
	testl $0x800, %edx		# clear DP interrupt
	jz 9f
	movl $MI_DP, %eax
	jmp mi_clear
9:	ret
2:	movl mi_regs+12, %eax		# MI_MASK: clear/set bit pairs
	xorl %ecx, %ecx
10:	btl %ecx, %edx			# even bit: clear
	jnc 11f
	pushl %ecx
	shrl $1, %ecx
	btrl %ecx, %eax
	popl %ecx
11:	incl %ecx
	btl %ecx, %edx			# odd bit: set
	jnc 12f
	pushl %ecx
	shrl $1, %ecx
	btsl %ecx, %eax
	popl %ecx
12:	incl %ecx
	cmpl $12, %ecx
	jb 10b
	movl %eax, mi_regs+12
	jmp mi_update

# ------------------------------------------------------------------ VI

vi_r:
	REGIX
	cmpl $4, %eax
	je 1f
	cmpl $14, %eax
	jae io_r_none
	movl vi_regs(,%eax,4), %eax
	ret
1:	call time_now			# V_CURRENT from the position in the field
	subl field_start, %eax
	movl vi_regs+6*4, %ecx		# V_SYNC
	andl $0x3FF, %ecx
	jnz 2f
	movl $625, %ecx
2:	mull %ecx
	movl field_cyc, %ecx
	cmpl %ecx, %edx
	jae 3f
	divl %ecx
	andl $~1, %eax
	movl field_no, %edx
	andl $1, %edx
	orl %edx, %eax			# interlace field bit
	ret
3:	xorl %eax, %eax
	ret

vi_w:
	REGIX
	cmpl $4, %eax			# V_CURRENT write: acknowledge
	je 1f
	cmpl $14, %eax
	jae 2f
	movl %edx, vi_regs(,%eax,4)
2:	ret
1:	movl $MI_VI, %eax
	jmp mi_clear

# vi_field -- event: start of a new field
	.globl vi_field
vi_field:
	call time_now
	movl %eax, field_start
	incl field_no
	movl $MI_VI, %eax
	call mi_raise
	.ifdef DEBUG
	call stats_field
	.endif
	call vi_present
	movl $EV_VI, %eax
	movl field_cyc, %edx
	jmp ev_schedule

# vi_present -- scale the current RDRAM image to fb_pixels and publish it
	.bss
vp_w:	.space 4
vp_h:	.space 4
vp_xs:	.space 4			# source x step, 2.10 fixed
vp_ys:	.space 4
vp_bpp:	.space 4
	.text
vi_present:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	# output width from H_VIDEO * X_SCALE, height from V_VIDEO * Y_SCALE
	movl vi_regs+9*4, %eax		# H_VIDEO: start << 16 | end
	movl %eax, %edx
	shrl $16, %edx
	andl $0x3FF, %edx
	andl $0x3FF, %eax
	subl %edx, %eax
	jg 1f
	movl $640, %eax
1:	movl vi_regs+12*4, %ecx		# X_SCALE
	andl $0xFFF, %ecx
	jnz 2f
	movl $0x200, %ecx
2:	imull %ecx, %eax		# framebuffer pixels shown per line
	shrl $10, %eax
	call clamp_w
	movl %eax, vp_w
	movl vi_regs+10*4, %eax		# V_VIDEO
	movl %eax, %edx
	shrl $16, %edx
	andl $0x3FF, %edx
	andl $0x3FF, %eax
	subl %edx, %eax
	jg 3f
	movl $576, %eax
3:	shrl $1, %eax
	movl vi_regs+13*4, %ecx		# Y_SCALE
	andl $0xFFF, %ecx
	jnz 4f
	movl $0x400, %ecx
4:	imull %ecx, %eax
	shrl $10, %eax
	cmpl $1, %eax
	jge 5f
	movl $1, %eax
5:	cmpl $FB_MAX_H, %eax
	jbe 6f
	movl $FB_MAX_H, %eax
6:	movl %eax, vp_h
	movl $1024, vp_xs		# the size is in framebuffer pixels: 1:1
	movl $1024, vp_ys

	movl vi_regs, %eax		# STATUS type: 2 = 16 bpp, 3 = 32 bpp
	andl $3, %eax
	cmpl $2, %eax
	jb .Lblank
	movl $2, %ecx
	je 7f
	movl $4, %ecx
7:	movl %ecx, vp_bpp

	movl $fb_pixels, %edi
	xorl %ebp, %ebp			# output y
.Lrow:
	movl %ebp, %eax			# source line = y * yscale >> 10
	imull vp_ys, %eax
	shrl $10, %eax
	imull vi_regs+2*4, %eax		# * WIDTH (pixels per line)
	movl %eax, %esi			# esi = line start in pixels
	xorl %ebx, %ebx			# output x, 2.10 source position in edx
	xorl %edx, %edx
.Lpix:
	movl %edx, %eax
	shrl $10, %eax
	addl %esi, %eax
	imull vp_bpp, %eax
	addl vi_regs+1*4, %eax		# + ORIGIN
	andl $0x00FFFFFF, %eax
	cmpl $RDRAM_SIZE-4, %eax
	jae .Lblackpix
	cmpl $2, vp_bpp
	jne .Lpix32
	xorl $2, %eax			# RGBA5551
	movzwl rdram(%eax), %eax
	pushl %edx
	movl %eax, %ecx			# r = bits 15:11
	shrl $11, %ecx
	andl $31, %ecx
	movl %ecx, %edx
	shll $3, %ecx
	shrl $2, %edx
	orl %edx, %ecx
	shll $16, %ecx
	movl %eax, %edx			# g = bits 10:6
	shrl $6, %edx
	andl $31, %edx
	pushl %edx
	shll $3, %edx
	shll $8, %edx
	orl %edx, %ecx
	popl %edx
	shrl $2, %edx
	shll $8, %edx
	orl %edx, %ecx
	shrl $1, %eax			# b = bits 5:1
	andl $31, %eax
	movl %eax, %edx
	shll $3, %eax
	shrl $2, %edx
	orl %edx, %eax
	orl %ecx, %eax
	popl %edx
	jmp .Lstore
.Lpix32:
	movl rdram(%eax), %eax		# RGBA8888 -> XRGB8888
	shrl $8, %eax
	jmp .Lstore
.Lblackpix:
	xorl %eax, %eax
.Lstore:
	movl %eax, (%edi)
	addl $4, %edi
	addl vp_xs, %edx
	incl %ebx
	cmpl vp_w, %ebx
	jb .Lpix
	incl %ebp
	cmpl vp_h, %ebp
	jb .Lrow
	jmp .Lsend

.Lblank:
	movl $320, vp_w
	movl $240, vp_h
	movl $fb_pixels, %edi
	movl $320*240, %ecx
	xorl %eax, %eax
	rep stosl
.Lsend:
	movl vp_w, %eax
	movl vp_h, %edx
	call fb_publish
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

clamp_w:
	cmpl $1, %eax
	jge 1f
	movl $1, %eax
1:	cmpl $FB_MAX_W, %eax
	jbe 2f
	movl $FB_MAX_W, %eax
2:	ret

# ------------------------------------------------------------------ AI

ai_r:
	REGIX
	cmpl $1, %eax
	je 1f
	cmpl $3, %eax
	je 2f
	cmpl $6, %eax
	jae io_r_none
	movl ai_regs(,%eax,4), %eax
	ret
1:	cmpl $0, ai_busy		# AI_LEN: remaining bytes (approximate)
	je io_r_none
	movl ai_regs+4, %eax
	shrl $1, %eax
	ret
2:	xorl %eax, %eax			# AI_STATUS
	cmpl $0, ai_busy
	je 3f
	orl $0x40000000, %eax		# busy
	cmpl $2, ai_busy
	jb 3f
	orl $0x80000001, %eax		# full
3:	orl $0x00100000, %eax
	ret

ai_w:
	REGIX
	cmpl $1, %eax
	je 1f
	cmpl $3, %eax
	je 2f
	cmpl $6, %eax
	jae 3f
	movl %edx, ai_regs(,%eax,4)
3:	ret
2:	movl $MI_AI, %eax		# AI_STATUS write: acknowledge
	jmp mi_clear
1:	andl $0x3FFF8, %edx		# AI_LEN: queue a buffer
	jz 3b
	movl %edx, ai_regs+4
	cmpl $2, ai_busy
	jae 3b
	cmpl $1, ai_busy
	je 4f
	movl $1, ai_busy
	movl ai_regs, %eax
	jmp ai_start			# edx = len
4:	movl %edx, ai_next_len
	movl ai_regs, %eax
	movl %eax, ai_next_addr
	movl $2, ai_busy
	ret

# ai_start(eax=dram addr, edx=len) -- play a buffer: schedule its end
ai_start:
	pushl %edx
	call audio_out			# hands samples to the shim (audio.s)
	popl %eax
	shrl $2, %eax			# stereo s16 frames
	movl ai_regs+4*4, %ecx		# DACRATE
	andl $0x3FFF, %ecx
	incl %ecx			# frames * TICK_HZ * (dacrate+1) / VI_CLOCK
	imull %ecx, %eax
	movl $TICK_HZ/1000, %ecx
	mull %ecx
	movl $VI_CLOCK_PAL/1000, %ecx
	cmpl %ecx, %edx
	jae 1f
	divl %ecx
	jmp 2f
1:	movl field_cyc, %eax
2:	movl %eax, %edx
	movl $EV_AI, %eax
	jmp ev_schedule

	.globl ai_done
ai_done:
	movl $MI_AI, %eax
	call mi_raise
	decl ai_busy
	jz 1f
	movl ai_next_addr, %eax
	movl ai_next_len, %edx
	jmp ai_start
1:	ret

# ------------------------------------------------------------------ PI

pi_r:
	REGIX
	cmpl $4, %eax
	je 1f
	cmpl $13, %eax
	jae io_r_none
	movl pi_regs(,%eax,4), %eax
	ret
1:	xorl %eax, %eax			# DMA busy | IO busy while in flight
	cmpl $0, pi_busy
	je 3f
	movl $3, %eax
3:	pushl %eax
	call cart_latch_live		# a cartridge write still pending: IO busy
	popl %eax
	jz 4f
	orl $2, %eax
4:	testl $MI_PI, mi_regs+8
	jz 2f
	orl $8, %eax			# interrupt pending
2:	ret

pi_w:
	REGIX
	cmpl $2, %eax
	je pi_dma_to_cart
	cmpl $3, %eax
	je pi_dma_to_ram
	cmpl $4, %eax
	je 1f
	cmpl $13, %eax
	jae 2f
	cmpl $0, %eax			# DRAM / cart address: bit 0 always clear
	jne 3f
	andl $0x00FFFFFE, %edx
3:	cmpl $1, %eax
	jne 4f
	andl $~1, %edx
4:	movl %edx, pi_regs(,%eax,4)
2:	ret
1:	testl $2, %edx			# clear interrupt
	jz 2b
	movl $MI_PI, %eax
	jmp mi_clear

# pi_dma_to_ram(edx=len-1): cartridge -> RDRAM.  The transfer takes
# PI_CYC_BYTE a byte; the copy happens when it completes (pi_done).
pi_dma_to_ram:
	andl $0x00FFFFFF, %edx
	incl %edx
	cmpl $0, pi_busy		# one still in flight: land it first
	je 1f
	pushl %edx
	call pi_done
	popl %edx
1:	movl %edx, pi_len
	movl $1, pi_busy
	call pi_dma_time
	movl %eax, %edx
	movl $EV_PI, %eax
	jmp ev_schedule

# pi_dma_time(edx = length) -> eax = ticks.  Each 128-byte block costs the
# domain's latency (LAT + 1) and each halfword (PWD + 1) + (RLS + 1) RCP
# cycles; a tick is 4/3 of an RCP cycle (fitted to the golden timings of
# n64_pi_dma_test, n64brew "Peripheral Interface").
pi_dma_time:
	pushl %ebx
	pushl %esi
	movl $5*4, %ebx			# domain 1 timing registers, or domain 2
	movl pi_regs+4, %eax		# for 0x05000000..0x0FFFFFFF
	andl $0x1FFFFFFF, %eax
	cmpl $0x05000000, %eax
	jb 1f
	cmpl $0x10000000, %eax
	jae 1f
	movl $9*4, %ebx
1:	movl pi_regs(%ebx), %ecx	# LAT
	andl $0xFF, %ecx
	incl %ecx
	movl %edx, %eax			# blocks = (len + mis + 127) / 128
	movl pi_regs, %esi
	andl $7, %esi
	addl %esi, %eax
	addl $127, %eax
	shrl $7, %eax
	imull %eax, %ecx		# ecx = latency total
	movl pi_regs+4(%ebx), %eax	# PWD + 1 + RLS + 1 per halfword
	andl $0xFF, %eax
	movl pi_regs+12(%ebx), %esi
	andl $3, %esi
	leal 2(%eax,%esi), %eax
	incl %edx
	shrl $1, %edx
	imull %edx, %eax
	addl %ecx, %eax
	leal (%eax,%eax,2), %eax	# * 3 / 4
	shrl $2, %eax
	addl $22, %eax			# and a fixed setup
	popl %esi
	popl %ebx
	ret

# pi_done -- event: the cartridge DMA completes
	.globl pi_done
pi_done:
	cmpl $0, pi_busy
	jne 1f
	ret
1:	movl $0, pi_busy
	movl $0, ev_on+EV_PI*4
	pushl %ebx
	pushl %esi
	pushl %edi
	.ifdef DEBUG
	incl st_pi
	.endif
	# The PI moves blocks of up to 128 bytes, less the RDRAM misalignment,
	# never across a 2 KiB RDRAM page.  The first block loses its first
	# `misalignment` bytes at the end (a hole), rounds a length one short
	# of the block up, and when it is cut to under 8 bytes by the page end
	# the next block is shortened by the misalignment too.  Odd lengths
	# round up after the first block.  (n64-systemtest tests/cart_memory/
	# dma.rs; model checked in work/pidma/model.py.)
	movl pi_len, %eax
	movl %eax, pd_len
	movl pi_regs, %eax
	andl $0x00FFFFFE, %eax
	movl %eax, pd_dram
	movl pi_regs+4, %eax
	andl $0x1FFFFFFE, %eax
	movl %eax, pd_cart
	movl $1, pd_first
	movl $-1, pd_stale
1:	cmpl $0, pd_len
	jle 9f
	movl pd_dram, %edi
	andl $7, %edi			# edi = misalignment
	movl $128, %ecx			# ecx = nominal block
	movl pd_stale, %eax
	testl %eax, %eax
	js 2f
	subl %eax, %ecx
	movl $-1, pd_stale
	jmp 3f
2:	subl %edi, %ecx
3:	movl pd_len, %ebx		# ebx = cur = min(len, nominal)
	cmpl %ecx, %ebx
	jbe 4f
	movl %ecx, %ebx
4:	cmpl $0, pd_first
	je 5f
	decl %ecx
	cmpl %ecx, %ebx
	jne 5f
	incl %ebx
5:	movl pd_dram, %esi		# page end cut
	andl $0x7FF, %esi
	negl %esi
	addl $0x800, %esi		# esi = bytes left in the page
	xorl %edx, %edx			# edx = cut
	cmpl %esi, %ebx
	jbe 6f
	movl %esi, %ebx
	movl $1, %edx
6:	subl %ebx, pd_len
	testl $1, pd_len
	jz 7f
	incl pd_len
7:	cmpl $0, pd_first		# first: cut to under 8 -> stale misalign
	je 8f
	testl %edx, %edx
	jz 8f
	cmpl $8, %esi
	jae 8f
	movl %edi, pd_stale
8:	leal 1(%ebx), %eax		# cartridge bytes read
	andl $~1, %eax
	pushl %eax
	cmpl $0, pd_first		# bytes written
	je 10f
	subl %edi, %ebx
	jns 10f
	xorl %ebx, %ebx
10:	movl $0, pd_first
	movl pd_dram, %eax		# (the last block, for WR_LEN)
	andl $7, %eax
	movl %eax, pd_lm
	movl %ebx, pd_lw
	movl pd_cart, %esi
	movl pd_dram, %edi
	pushl %ebx
	pushl %edi
	call dma_from_cart
	popl %eax
	popl %ecx
	pushl %ecx
	call code_range_written
	popl %ebx
	popl %eax
	addl %eax, pd_cart
	movl pd_dram, %eax
	leal 7(%eax,%ebx), %eax
	andl $~7, %eax
	movl %eax, pd_dram
	jmp 1b
9:	movl $0x7F, %eax		# WR_LEN reads 0x7F, less the last block's
	movl pd_lm, %ecx		# misalignment when it stayed within its
	movl %ecx, %edx			# first doubleword (golden files of
	addl pd_lw, %edx		# n64_pi_dma_test; work/pidma)
	cmpl $8, %edx
	ja 11f
	subl %ecx, %eax
11:	movl %eax, pi_regs+3*4
	movl pd_dram, %eax		# registers advance past the transfer
	movl %eax, pi_regs
	movl pd_cart, %eax
	movl %eax, pi_regs+4
	movl $MI_PI, %eax
	call mi_raise
	popl %edi
	popl %esi
	popl %ebx
	ret

# dma_from_cart(esi=cart phys, edi=dram, ebx=len)
dma_from_cart:
	pushl %ebx
	pushl %esi
	pushl %edi
	leal -0x08000000(%esi), %eax	# FlashRAM
	cmpl $0x00020000, %eax
	jb .Lflash
	subl $0x10000000, %esi		# ROM offset
	cmpl $0x0FC00000, %esi
	jae .Lzero_all
	movl %esi, %eax			# word copy when everything is aligned
	orl %edi, %eax
	orl %ebx, %eax
	testl $3, %eax
	jnz .Lbytes
1:	testl %ebx, %ebx
	jz .Ldma_done
	cmpl $RDRAM_SIZE, %edi
	jae .Ldma_done
	xorl %eax, %eax
	cmpl rom_size, %esi
	jae 2f
	movl rom(%esi), %eax
2:	movl %eax, rdram(%edi)
	addl $4, %esi
	addl $4, %edi
	subl $4, %ebx
	jmp 1b
.Lbytes:
	testl %ebx, %ebx
	jz .Ldma_done
	cmpl $RDRAM_SIZE, %edi
	jae .Ldma_done
	xorl %eax, %eax
	cmpl rom_size, %esi
	jae 3f
	movl %esi, %ecx
	xorl $3, %ecx
	movb rom(%ecx), %al
3:	movl %edi, %ecx
	xorl $3, %ecx
	movb %al, rdram(%ecx)
	incl %esi
	incl %edi
	decl %ebx
	jmp .Lbytes
.Lflash:
	movl %eax, %esi
	call flash_dma_read		# esi=flash offset edi=dram ebx=len
	jmp .Ldma_done
.Lzero_all:
	testl %ebx, %ebx
	jz .Ldma_done
	cmpl $RDRAM_SIZE, %edi
	jae .Ldma_done
	movl %edi, %ecx
	xorl $3, %ecx
	movb $0, rdram(%ecx)
	incl %edi
	decl %ebx
	jmp .Lzero_all
.Ldma_done:
	popl %edi
	popl %esi
	popl %ebx
	ret

# pi_dma_to_cart(edx=len-1): RDRAM -> cartridge (FlashRAM page buffer)
pi_dma_to_cart:
	pushl %ebx
	pushl %esi
	pushl %edi
	andl $0x00FFFFFF, %edx
	incl %edx
	movl %edx, %ebx
	movl pi_regs, %esi
	andl $0x00FFFFFE, %esi
	movl pi_regs+4, %edi
	andl $0x1FFFFFFE, %edi
	leal -0x08000000(%edi), %eax
	cmpl $0x00020000, %eax
	jae 1f
	pushl %edi
	movl %eax, %edi			# cart offset in the domain
	call flash_dma_write		# esi=dram ebx=len edi=offset
	popl %edi
1:	movl pi_regs, %eax
	addl %ebx, %eax
	movl %eax, pi_regs
	addl %ebx, pi_regs+4
	movl $MI_PI, %eax
	call mi_raise
	popl %edi
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ SI / PIF

si_r:
	REGIX
	cmpl $6, %eax
	je 1f
	cmpl $8, %eax
	jae io_r_none
	movl si_regs(,%eax,4), %eax
	ret
1:	xorl %eax, %eax			# SI_STATUS: never busy
	testl $MI_SI, mi_regs+8
	jz 2f
	orl $0x1000, %eax
2:	ret

si_w:
	REGIX
	cmpl $1, %eax
	je si_pif_to_ram
	cmpl $4, %eax
	je si_ram_to_pif
	cmpl $6, %eax
	je 1f
	cmpl $8, %eax
	jae 2f
	movl %edx, si_regs(,%eax,4)
2:	ret
1:	movl $MI_SI, %eax
	jmp mi_clear

si_ram_to_pif:
	.ifdef DEBUG
	incl st_si
	.endif
	pushl %esi
	pushl %edi
	movl si_regs, %esi
	andl $0x007FFFF8, %esi
	addl $rdram, %esi
	movl $pifram, %edi
	movl $16, %ecx
	rep movsl
	call pif_process
	movl $MI_SI, %eax
	call mi_raise
	popl %edi
	popl %esi
	ret

si_pif_to_ram:
	pushl %esi
	pushl %edi
	call pif_joybus			# a read makes the PIF run the commands
					# left in its RAM (libultra relies on it)
	movl si_regs, %edi
	andl $0x007FFFF8, %edi
	pushl %edi
	addl $rdram, %edi
	movl $pifram, %esi
	movl $16, %ecx
	rep movsl
	popl %eax
	movl $64, %ecx
	call code_range_written
	movl $MI_SI, %eax
	call mi_raise
	popl %edi
	popl %esi
	ret

# pif byte access: guest byte i lives at pifram + (i ^ 3)
	.macro PB reg, idx
	movl \idx, %eax
	xorl $3, %eax
	movzbl pifram(%eax), \reg
	.endm

# pif_process -- run the joybus command list in PIF RAM
pif_process:
	PB %eax, $63
	testl $1, %eax
	jnz pif_joybus
	ret

# pif_joybus -- execute the command list unconditionally
pif_joybus:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	xorl %esi, %esi			# esi = byte index
	xorl %edi, %edi			# edi = channel
.Lpif_next:
	cmpl $62, %esi
	jae .Lpif_end
	PB %ebx, %esi			# tx
	cmpl $0xFE, %ebx
	je .Lpif_end
	cmpl $0xFD, %ebx		# channel reset / padding
	jae .Lpif_skip1
	testl %ebx, %ebx
	jz .Lpif_nochan
	leal 1(%esi), %eax
	PB %ebp, %eax			# rx
	cmpl $0xFE, %ebp
	je .Lpif_end
	andl $0x3F, %ebx
	andl $0x3F, %ebp
	leal 2(%esi), %eax		# command byte
	PB %ecx, %eax
	leal 2(%esi,%ebx), %edx		# edx = index of the first rx byte
	cmpl $4, %edi			# channel 4: cartridge EEPROM
	je .Lpif_eeprom
	testl %edi, %edi
	jnz .Lpif_absent
	cmpl $0x01, %ecx
	je .Lpif_read
	cmpl $0x00, %ecx
	je .Lpif_status
	cmpl $0xFF, %ecx
	je .Lpif_status
	jmp .Lpif_absent		# controller pak commands: no pak
.Lpif_status:
	movl $0x05, %eax
	call pif_put
	movl $0x00, %eax
	call pif_put
	movl $0x02, %eax		# no pak inserted
	call pif_put
	jmp .Lpif_adv
.Lpif_read:
	.ifdef DEBUG
	incl st_joy
	.endif
	movl input_word, %eax
	shrl $24, %eax
	call pif_put
	movl input_word, %eax
	shrl $16, %eax
	call pif_put
	movl input_word, %eax
	shrl $8, %eax
	call pif_put
	movl input_word, %eax
	call pif_put
	jmp .Lpif_adv
.Lpif_eeprom:				# ecx = command, edx = first rx byte
	pushl %ebx
	pushl %esi
	leal 3(%esi), %eax		# first tx byte after the command
	call eeprom_cmd			# eax = tx data index, ecx = cmd, edx = rx index
	popl %esi
	popl %ebx
	jmp .Lpif_adv
.Lpif_absent:
	leal 1(%esi), %eax		# rx byte |= 0x80: no response
	xorl $3, %eax
	orb $0x80, pifram(%eax)
.Lpif_adv:
	leal 2(%esi,%ebx), %esi
	addl %ebp, %esi
	incl %edi
	jmp .Lpif_next
.Lpif_nochan:
	incl %edi
.Lpif_skip1:
	incl %esi
	jmp .Lpif_next
.Lpif_end:
	movl $63^3, %eax		# clear the "process" flag
	andb $~1, pifram(%eax)
.Lpif_out:
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# pif_put(al=byte) at index edx, edx++
pif_put:
	movl %edx, %ecx
	xorl $3, %ecx
	movb %al, pifram(%ecx)
	incl %edx
	ret

# ------------------------------------------------------------------ SP

sp_r:
	movl %eax, %edx
	andl $0x000FFFFF, %edx
	cmpl $0x80000, %edx
	je 1f
	cmpl $0x40020, %edx
	jae io_r_none
	cmpl $0x40000, %edx
	jb io_r_none
	REGIX
	cmpl $7, %eax
	je 2f
	cmpl $5, %eax			# DMA_FULL / DMA_BUSY: never
	je io_r_none
	cmpl $6, %eax
	je io_r_none
	movl sp_regs(,%eax,4), %eax
	ret
1:	movl sp_pc, %eax
	ret
2:	movl sp_regs+7*4, %eax		# SEMAPHORE: read returns old, sets 1
	movl $1, sp_regs+7*4
	ret

sp_w:
	movl %eax, %ecx
	andl $0x000FFFFF, %ecx
	cmpl $0x80000, %ecx
	je 1f
	cmpl $0x40020, %ecx
	jae 2f
	cmpl $0x40000, %ecx
	jb 2f
	REGIX
	cmpl $2, %eax
	je sp_dma_read
	cmpl $3, %eax
	je sp_dma_write
	cmpl $4, %eax
	je sp_status_w
	cmpl $7, %eax
	je 3f
	movl %edx, sp_regs(,%eax,4)
2:	ret
1:	andl $0xFFC, %edx
	movl %edx, sp_pc
	ret
3:	movl $0, sp_regs+7*4		# SEMAPHORE write: release
	ret

# sp_dma_read(edx=RD_LEN): RDRAM -> DMEM/IMEM
sp_dma_read:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %edx, sp_regs+2*4
	call sp_dma_params		# ebx=len ecx=count ebp=skip esi=mem edi=dram
1:	pushl %ecx
	xorl %ecx, %ecx
2:	movl %edi, %eax
	addl %ecx, %eax
	andl $0x007FFFFC, %eax
	movl rdram(%eax), %eax
	movl %esi, %edx
	addl %ecx, %edx
	andl $0x0FFC, %edx		# wrap within the selected 4 KiB
	pushl %esi
	andl $0x1000, %esi
	orl %esi, %edx
	popl %esi
	movl %eax, spmem(%edx)
	addl $4, %ecx
	cmpl %ebx, %ecx
	jb 2b
	addl %ebx, %esi
	addl %ebx, %edi
	addl %ebp, %edi
	popl %ecx
	decl %ecx
	jnz 1b
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# sp_dma_write(edx=WR_LEN): DMEM/IMEM -> RDRAM
sp_dma_write:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %edx, sp_regs+3*4
	call sp_dma_params
	pushl %edi
	pushl %ecx
	pushl %ebx
1:	pushl %ecx
	xorl %ecx, %ecx
2:	movl %esi, %edx
	addl %ecx, %edx
	andl $0x0FFC, %edx
	pushl %esi
	andl $0x1000, %esi
	orl %esi, %edx
	popl %esi
	movl spmem(%edx), %eax
	movl %edi, %edx
	addl %ecx, %edx
	andl $0x007FFFFC, %edx
	movl %eax, rdram(%edx)
	addl $4, %ecx
	cmpl %ebx, %ecx
	jb 2b
	addl %ebx, %esi
	addl %ebx, %edi
	addl %ebp, %edi
	popl %ecx
	decl %ecx
	jnz 1b
	popl %ebx			# invalidate the whole span
	popl %ecx
	leal (%ebx,%ebp), %eax
	imull %eax, %ecx
	popl %eax
	call code_range_written
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# sp_dma_params(edx=len reg) -> ebx=row bytes ecx=rows ebp=skip esi=mem edi=dram
sp_dma_params:
	movl %edx, %ebx
	andl $0xFFF, %ebx
	addl $8, %ebx
	andl $~7, %ebx			# (len | 7) + 1
	movl %edx, %ecx
	shrl $12, %ecx
	andl $0xFF, %ecx
	incl %ecx
	movl %edx, %ebp
	shrl $20, %ebp
	andl $0xFFF, %ebp
	movl sp_regs, %esi
	andl $0x1FF8, %esi
	movl sp_regs+4, %edi
	andl $0x00FFFFF8, %edi
	ret

# sp_status_w(edx=value): bit pairs clear/set (docs: n64brew SP_STATUS)
sp_status_w:
	movl sp_regs+4*4, %eax
	testl $0x01, %edx
	jz 1f
	andl $~0x01, %eax		# clear halt
1:	testl $0x02, %edx
	jz 2f
	orl $0x01, %eax			# set halt
2:	testl $0x04, %edx
	jz 3f
	andl $~0x02, %eax		# clear broke
3:	pushl %eax
	testl $0x08, %edx
	jz 4f
	pushl %edx
	movl $MI_SP, %eax
	call mi_clear
	popl %edx
4:	testl $0x10, %edx
	jz 5f
	pushl %edx
	movl $MI_SP, %eax
	call mi_raise
	popl %edx
5:	popl %eax
	testl $0x80, %edx		# intr on break
	jz 6f
	andl $~0x40, %eax
6:	testl $0x100, %edx
	jz 7f
	orl $0x40, %eax
7:	movl $9, %ecx			# signals 0-7: clear bit 9+2i, set bit 10+2i
	pushl %ebx
	movl $7, %ebx			# status bit for signal i
8:	btl %ecx, %edx
	jnc 9f
	btrl %ebx, %eax
9:	incl %ecx
	btl %ecx, %edx
	jnc 10f
	btsl %ebx, %eax
10:	incl %ecx
	incl %ebx
	cmpl $15, %ebx
	jb 8b
	popl %ebx
	movl sp_regs+4*4, %ecx		# was halted, now running: a task starts
	movl %eax, sp_regs+4*4
	testl $1, %ecx
	jz 11f
	testl $1, %eax
	jnz 11f
	jmp rsp_start
11:	ret

# ------------------------------------------------------------------ DP

dp_r:
	REGIX
	cmpl $8, %eax
	jae io_r_none
	cmpl $3, %eax
	je 1f
	movl dp_regs(,%eax,4), %eax
	ret
1:	movl dp_regs+3*4, %eax		# STATUS: idle, buffers ready
	andl $0x7, %eax
	orl $0x80, %eax			# cbuf ready
	ret

dp_w:
	REGIX
	cmpl $0, %eax
	je 1f
	cmpl $1, %eax
	je 2f
	cmpl $3, %eax
	je 3f
	ret
1:	movl %edx, dp_regs		# START (also CURRENT)
	movl %edx, dp_regs+2*4
	ret
2:	movl %edx, dp_regs+4		# END: run the command list
	call rdp_run_dp
	movl dp_regs+4, %eax
	movl %eax, dp_regs+2*4
	ret
3:	movl dp_regs+3*4, %eax		# STATUS: clear/set xbus, freeze, flush
	testl $1, %edx
	jz 4f
	andl $~1, %eax
4:	testl $2, %edx
	jz 5f
	orl $1, %eax
5:	testl $4, %edx
	jz 6f
	andl $~2, %eax
6:	testl $8, %edx
	jz 7f
	orl $2, %eax
7:	testl $16, %edx
	jz 8f
	andl $~4, %eax
8:	testl $32, %edx
	jz 9f
	orl $4, %eax
9:	movl %eax, dp_regs+3*4
	ret

# rcp_init -- power-on register values (after the IPL3 HLE)
	.globl rcp_init
rcp_init:
	movl $0x02020102, mi_regs+4	# MI_VERSION
	movl $0x01, sp_regs+4*4		# SP halted
	movl $0x14, ri_regs+3*4		# RI_SELECT
	movl $0x0E, ri_regs		# RI_MODE
	movl $0x40, ri_regs+4		# RI_CONFIG
	movl $0x00063634, ri_regs+4*4	# RI_REFRESH
	movl $0x80, dp_regs+3*4
	movl $TICK_HZ, %eax
	xorl %edx, %edx
	divl vi_hz
	movl %eax, field_cyc
	movl %eax, %edx
	movl $EV_VI, %eax
	jmp ev_schedule

	.ifdef DEBUG
# stats_field -- once a second: fields, tasks and DMAs so far
	.bss
	.globl st_gfx, st_aud
st_gfx:	.space 4
st_aud:	.space 4
st_pi:	.space 4
st_si:	.space 4
st_joy:	.space 4
	.text
stats_field:				# once a second (LLE: a short line)
	movl field_no, %eax
	xorl %edx, %edx
	divl vi_hz
	testl %edx, %edx
	jnz 1f
	DMSG "vi: field "
	DHEX field_no
	DMSG " pi "
	DHEX st_pi
	DMSG " mi "
	DHEX mi_regs+8
	DMSG "/"
	DHEX mi_regs+12
	DMSG " si "
	DHEX st_si
	DMSG " pc "
	DHEX pc
	DMSG " cyc "
	DHEX cyc_lo
	DNL
1:	ret
	.endif
