# core/dos/vesa.s -- the CPU kernel's display under DOS: VESA 640x480 at
# 16 bpp (565) or 15 bpp (555), through a VBE 2.0 linear framebuffer, or a
# VBE 1.2 64 KiB window (the S3 / Cirrus BIOSes in 86Box have no LFB).
#
# The loader sets the mode (O64_VBESET: real-mode int 10h); an LFB is
# mapped uncached (O64_MAPPHYS); a window is at 0xA0000 (mapped 1:1) and
# its bank set by O64_VBEBANK (a real-mode round trip, about ten a frame).  vesa_present replaces vi_present as the
# raster kernel's presenter (rk_present): the VI's current image is
# converted from RDRAM straight to the LFB, each row once into a line
# buffer in RAM and then copied (doubled when the image is half size:
# 320x240 -> 640x480), so the LFB is only written, never read.  The frame
# still goes to the loader as an 'F' message for its timing, without
# pixels (0 x 0): docs/platforms.md.

	.include "defs.inc"
	.include "dos.inc"

	.set SCR_W, 640
	.set SCR_H, 480
	.set RDRAM_MASK, 0x007FFFFF

	.bss
	.balign 4
	.globl vesa_on
vesa_on:	.space 4		# the VBE mode is set
vs_lfb:		.space 4		# LFB, virtual (0: banked)
vs_win:		.space 4		# window, virtual (= physical)
vs_gshift:	.space 4		# log2 granularity
vs_wsize:	.space 4		# window bytes
vs_bank:	.space 4		# current bank (-1: unknown)
vs_pitch:	.space 4		# bytes per screen row
vs_555:		.space 4		# 15 bpp mode
vs_lastw:	.space 4		# last image size (clear on a change)
vs_lasth:	.space 4
vs_sx:		.space 4		# 1 or 2
vs_sy:		.space 4
vs_dst:		.space 4		# screen byte offset of the image's top left
vs_src:		.space 4		# guest address of the current row
vs_row:		.space 4		# output row
vs_bytes:	.space 4		# bytes per output row
	.balign 32
vs_line:	.space SCR_W * 2	# one output row, screen format
vs_valid:	.space 4		# vs_shadow holds what the screen shows
vs_shp:		.space 4		# shadow row pointer
vs_i0:		.space 4		# changed words of the row: first, count
vs_n:		.space 4
vs_mhi:		.space 4		# vs_conv2's masks
vs_mlo:		.space 4
	.balign 32
vs_shadow:	.space SCR_W * SCR_H * 2	# the RDRAM rows last shown (16 bpp)
	.text

# vesa_init -> eax = 1 if the display is up (rk_present set), else 0
	.globl vesa_init
vesa_init:
	pushl %ebx
	movl $O64_VBESET, %eax
	movl $SCR_W, %edx
	movl $SCR_H, %ecx
	call o64_call
	testl %eax, %eax
	jz 9f
	movl %eax, %ebx			# {phys, pitch, w, h, bpp, mode}
	movl 4(%ebx), %eax
	movl %eax, vs_pitch
	xorl %eax, %eax
	cmpl $15, 16(%ebx)
	sete %al
	movl %eax, vs_555
	movl $-1, vs_bank
	movl 24(%ebx), %eax		# window: physical = virtual below 4 MiB
	movl %eax, vs_win
	movl 32(%ebx), %eax
	movl %eax, vs_wsize
	bsfl 28(%ebx), %eax		# granularity (a power of two)
	movl %eax, vs_gshift
	movl (%ebx), %edx
	testl %edx, %edx
	jz 1f				# banked
	movl vs_pitch, %ecx		# map pitch * 480
	imull $SCR_H, %ecx
	movl $O64_MAPPHYS, %eax
	call o64_call
	testl %eax, %eax
	jz 9f
	movl %eax, vs_lfb
1:	call vesa_clear
	movl $1, vesa_on
	movl $vesa_present, rk_present
	movl $1, %eax
	popl %ebx
	ret
9:	xorl %eax, %eax
	popl %ebx
	ret

# vesa_clear -- the whole screen black
vesa_clear:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $vs_line, %edi		# a black row
	movl $SCR_W / 2, %ecx
	xorl %eax, %eax
	rep stosl
	xorl %ebx, %ebx
1:	movl %ebx, %edx
	imull vs_pitch, %edx
	movl $vs_line, %esi
	movl $SCR_W * 2, %ecx
	call vs_put
	incl %ebx
	cmpl $SCR_H, %ebx
	jb 1b
	popl %edi
	popl %esi
	popl %ebx
	movl $0, vs_lastw
	movl $0, vs_lasth
	movl $0, vs_valid
	ret

# vs_put(edx=screen byte offset, esi=source, ecx=bytes, a multiple of 4)
# -- to the LFB, or through the window bank by bank
vs_put:
	pushl %edi
	cmpl $0, vs_lfb
	je 2f
	movl vs_lfb, %edi
	addl %edx, %edi
	shrl $2, %ecx
	rep movsl
	popl %edi
	ret
2:	pushl %ebx
3:	testl %ecx, %ecx
	jz 9f
	movl %edx, %eax			# bank = offset >> gshift
	pushl %ecx
	movl vs_gshift, %ecx
	shrl %cl, %eax
	movl %eax, %ebx
	shll %cl, %eax			# offset in the window
	negl %eax
	addl %edx, %eax
	popl %ecx
	cmpl vs_bank, %ebx
	je 4f
	pushl %eax
	pushl %ecx
	pushl %edx
	movl %ebx, vs_bank
	movl %ebx, %edx
	movl $O64_VBEBANK, %eax
	call o64_call
	popl %edx
	popl %ecx
	popl %eax
4:	movl vs_wsize, %ebx		# room left in the window
	subl %eax, %ebx
	cmpl %ecx, %ebx
	jbe 5f
	movl %ecx, %ebx
5:	movl vs_win, %edi
	addl %eax, %edi
	subl %ebx, %ecx
	addl %ebx, %edx
	pushl %ecx
	movl %ebx, %ecx
	shrl $2, %ecx
	rep movsl
	popl %ecx
	jmp 3b
9:	popl %ebx
	popl %edi
	ret

# vesa_present -- rk_present: the VI image to the screen, then the 'F'
	.globl vesa_present
vesa_present:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	call vi_geom			# vp_w, vp_h, eax = bytes per pixel
	testl %eax, %eax
	jz 8f
	cmpl $0, ras_skip_n		# frame skipping: an image a dropped task
	je 1f				# drew stays off the screen
	call vs_dropped
	jc .Lpub
1:
	movl vp_w, %eax
	cmpl $SCR_W, %eax
	jbe 1f
	movl $SCR_W, vp_w
1:	movl vp_h, %eax
	cmpl $SCR_H, %eax
	jbe 1f
	movl $SCR_H, vp_h
1:	movl vp_w, %eax			# a new size: clear the borders
	cmpl vs_lastw, %eax
	jne 2f
	movl vp_h, %eax
	cmpl vs_lasth, %eax
	je 3f
2:	call vesa_clear
	movl vp_w, %eax
	movl %eax, vs_lastw
	movl vp_h, %eax
	movl %eax, vs_lasth
3:	movl $1, %ecx			# scale: 2 when it fits twice
	movl vp_w, %eax
	addl %eax, %eax
	cmpl $SCR_W, %eax
	ja 4f
	incl %ecx
4:	movl %ecx, vs_sx
	movl $1, %ecx
	movl vp_h, %eax
	addl %eax, %eax
	cmpl $SCR_H, %eax
	ja 4f
	incl %ecx
4:	movl %ecx, vs_sy
	movl vp_w, %eax			# centred: dst = lfb + y0*pitch + x0*2
	imull vs_sx, %eax
	movl %eax, %ecx
	addl %ecx, %ecx
	addl $3, %ecx			# (whole dwords)
	andl $~3, %ecx
	movl %ecx, vs_bytes
	negl %eax
	addl $SCR_W, %eax
	shrl $1, %eax
	addl %eax, %eax
	movl %eax, %ebx
	movl vp_h, %eax
	imull vs_sy, %eax
	negl %eax
	addl $SCR_H, %eax
	shrl $1, %eax
	imull vs_pitch, %eax
	addl %ebx, %eax
	movl %eax, vs_dst
	movl vi_regs+1*4, %eax		# ORIGIN
	movl %eax, vs_src
	movl $0, vs_row
	cmpl $2, vp_bpp			# 16 bpp, whole words: changed spans only
	jne .Lrow
	testl $3, %eax
	jnz .Lrow
	testl $1, vp_w
	jnz .Lrow
	movl vi_regs+2*4, %eax		# (WIDTH even: every row word-aligned)
	testl $1, %eax
	jnz .Lrow
	movl $vs_shadow, vs_shp
	jmp .Ldrow
.Lrow:
	movl vs_row, %eax
	cmpl vp_h, %eax
	jae 8f
	call vs_convert			# -> vs_line
	movl vs_sy, %ebp
5:	movl $vs_line, %esi		# copy (twice when doubled)
	movl vs_dst, %edx
	movl vs_bytes, %ecx
	call vs_put
	movl vs_pitch, %eax
	addl %eax, vs_dst
	decl %ebp
	jnz 5b
	movl vi_regs+2*4, %eax		# next source row: WIDTH pixels on
	imull vp_bpp, %eax
	addl %eax, vs_src
	incl vs_row
	jmp .Lrow
8:	movl $0, vs_valid
	jmp 8f

# 16 bpp rows: compared, as words, with the shadow of what the screen
# shows; only the span from the first to the last changed word is
# converted and written (the screen is the same as a full present).
.Ldrow:
	movl vs_row, %eax
	cmpl vp_h, %eax
	jae 7f
	movl vs_src, %esi
	andl $RDRAM_MASK, %esi
	movl vp_w, %ecx
	leal (%esi,%ecx,2), %eax
	cmpl $RDRAM_MASK + 1, %eax	# (a row across the end of RDRAM: all
	ja .Lrow			# rows the plain way, shadow invalid)
	addl $rdram, %esi
	shrl $1, %ecx			# words
	movl vs_shp, %edi
	cmpl $0, vs_valid
	je 1f
	movl %ecx, %edx
	xorl %ecx, %ecx			# first changed word (four per step)
	leal -4(%edx), %ebx
2:	cmpl %ebx, %ecx
	jg 3f
	.rept 4
	movl (%esi,%ecx,4), %eax
	cmpl (%edi,%ecx,4), %eax
	jne 5f
	incl %ecx
	.endr
	jmp 2b
3:	cmpl %edx, %ecx
	jae .Ldnext			# the same row
	movl (%esi,%ecx,4), %eax
	cmpl (%edi,%ecx,4), %eax
	jne 5f
	incl %ecx
	jmp 3b
5:	movl %ecx, vs_i0
	leal -1(%edx), %eax		# last changed word, from the end
2:	movl (%esi,%eax,4), %ebx
	cmpl (%edi,%eax,4), %ebx
	jne 3f
	decl %eax
	jmp 2b
3:	subl %ecx, %eax
	incl %eax
	movl %eax, vs_n
	jmp 4f
1:	movl $0, vs_i0
	movl %ecx, vs_n
4:	movl vs_i0, %eax		# the span into the shadow
	leal (%esi,%eax,4), %esi
	leal (%edi,%eax,4), %edi
	movl vs_n, %ecx
	pushl %esi
	rep movsl
	popl %esi
	movl vs_n, %ecx			# converted into vs_line
	movl $vs_line, %edi
	call vs_conv2
	movl vs_sy, %ebp
5:	movl $vs_line, %esi
	movl vs_i0, %edx		# screen: word i0 is pixel 2 * i0
	shll $2, %edx
	imull vs_sx, %edx
	addl vs_dst, %edx
	movl vs_n, %ecx
	shll $2, %ecx
	imull vs_sx, %ecx
	call vs_put
	movl vs_pitch, %eax
	addl %eax, vs_dst
	decl %ebp
	jnz 5b
	jmp 6f
.Ldnext:
	movl vs_pitch, %eax
	imull vs_sy, %eax
	addl %eax, vs_dst
6:	movl vp_w, %eax
	addl %eax, %eax
	addl %eax, vs_shp
	movl vi_regs+2*4, %eax		# next source row: WIDTH pixels on
	addl %eax, %eax
	addl %eax, vs_src
	incl vs_row
	jmp .Ldrow
7:	movl $1, vs_valid
8:
.Lpub:	xorl %eax, %eax			# 'F' without pixels: timing only
	xorl %edx, %edx
	call fb_publish
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# vs_dropped -> CF set when the VI's ORIGIN is in an image last drawn to by
# a dropped graphics task (raster.s, frame skipping)
vs_dropped:
	pushl %ebx
	movl vi_regs+2*4, %ebx		# image bytes: WIDTH * bpp * height
	imull vp_bpp, %ebx
	imull vp_h, %ebx
	xorl %ecx, %ecx
1:	cmpl $0, sk_flag(,%ecx,4)
	je 2f
	movl vi_regs+1*4, %eax
	subl sk_addr(,%ecx,4), %eax
	cmpl %ebx, %eax
	jb 8f
2:	incl %ecx
	cmpl $4, %ecx
	jb 1b
	popl %ebx
	clc
	ret
8:	popl %ebx
	stc
	ret

# vs_conv2(esi=RDRAM words, ecx=count, edi=out) -- RGBA5551 pixel pairs (a
# word: the first pixel in the high half) to the screen format, doubled
# when vs_sx = 2; two pixels per step.  565: R and G kept (G's low bit 0),
# B from >> 1; 555: all from >> 1.
vs_conv2:
	movl $0xFFC0FFC0, %eax
	movl $0x001F001F, %edx
	cmpl $0, vs_555
	je 1f
	xorl %eax, %eax
	movl $0x7FFF7FFF, %edx
1:	movl %eax, vs_mhi
	movl %edx, vs_mlo
	cmpl $2, vs_sx
	je 3f
2:	movl (%esi), %eax		# 1:1
	movl %eax, %ebx
	andl vs_mhi, %eax
	shrl $1, %ebx
	andl vs_mlo, %ebx
	orl %ebx, %eax
	roll $16, %eax			# first pixel at the lower address
	movl %eax, (%edi)
	addl $4, %esi
	addl $4, %edi
	decl %ecx
	jnz 2b
	ret
3:	movl (%esi), %eax		# doubled
	movl %eax, %ebx
	andl vs_mhi, %eax
	shrl $1, %ebx
	andl vs_mlo, %ebx
	orl %ebx, %eax			# p0 << 16 | p1
	movl %eax, %ebx
	shrl $16, %ebx
	movl %ebx, %edx
	shll $16, %edx
	orl %edx, %ebx			# p0 p0
	movl %ebx, (%edi)
	andl $0xFFFF, %eax
	movl %eax, %edx
	shll $16, %edx
	orl %edx, %eax			# p1 p1
	movl %eax, 4(%edi)
	addl $4, %esi
	addl $8, %edi
	decl %ecx
	jnz 3b
	ret

# vs_convert -- the row at vs_src (vp_w pixels) to vs_line in the screen
# format, each pixel twice when vs_sx = 2
vs_convert:
	movl vs_src, %esi
	movl $vs_line, %edi
	movl vp_w, %ecx
	cmpl $4, vp_bpp
	je .Lc32
	cmpl $0, vs_555
	jne .Lc555
	cmpl $2, vs_sx
	jne 2f
1:	movl %esi, %eax			# RGBA5551 -> 565 (green's low bit 0), x2
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax
	movl %eax, %edx
	shrl $1, %edx
	andl $0xFFC0, %eax
	andl $0x1F, %edx
	orl %edx, %eax
	movl %eax, %edx
	shll $16, %edx
	orl %edx, %eax
	movl %eax, (%edi)
	addl $4, %edi
	addl $2, %esi
	decl %ecx
	jnz 1b
	ret
2:	movl %esi, %eax			# 1:1
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax
	movl %eax, %edx
	shrl $1, %edx
	andl $0xFFC0, %eax
	andl $0x1F, %edx
	orl %edx, %eax
	movw %ax, (%edi)
	addl $2, %edi
	addl $2, %esi
	decl %ecx
	jnz 2b
	ret
.Lc555:
	movl %esi, %eax			# RGBA5551 -> 555
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax
	shrl $1, %eax
	movw %ax, (%edi)
	addl $2, %edi
	cmpl $2, vs_sx
	jne 3f
	movw %ax, (%edi)
	addl $2, %edi
3:	addl $2, %esi
	decl %ecx
	jnz .Lc555
	ret
.Lc32:	movl %esi, %eax			# RGBA8888 -> 565 / 555
	andl $RDRAM_MASK & ~3, %eax
	movl rdram(%eax), %eax		# R<<24 | G<<16 | B<<8 | A
	movl %eax, %edx
	shrl $27, %edx			# r5
	cmpl $0, vs_555
	jne 5f
	shll $11, %edx
	movl %eax, %ebx
	shrl $18, %ebx
	andl $0x3F, %ebx		# g6
	shll $5, %ebx
	jmp 6f
5:	shll $10, %edx
	movl %eax, %ebx
	shrl $19, %ebx
	andl $0x1F, %ebx		# g5
	shll $5, %ebx
6:	orl %ebx, %edx
	shrl $11, %eax
	andl $0x1F, %eax		# b5
	orl %edx, %eax
	movw %ax, (%edi)
	addl $2, %edi
	cmpl $2, vs_sx
	jne 7f
	movw %ax, (%edi)
	addl $2, %edi
7:	addl $4, %esi
	decl %ecx
	jnz .Lc32
	ret
